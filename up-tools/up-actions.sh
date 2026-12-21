#!/usr/bin/env bash
# Exécutant des actions signées de la console up-console (SPEC.md §14 du dépôt up-agent).
#
# Lancé par cron (root) chaque minute :  * * * * * root /usr/local/sbin/up-actions >/dev/null 2>&1
#
# L'agent up-agent ne fait que transporter : il dépose les actions reçues de la console dans son volume
# (actions/<id>.json) et remonte ce que ce script y écrit (results/<id>.json, executor.json). C'est ce script, sur
# l'hôte, qui vérifie et agit. Il refuse toute action :
#   - dont la signature Ed25519 ne correspond pas à une clé de up-tools/actions-keys/ (motif « signature ») ;
#   - dont l'identifiant n'est pas un UUID égal à celui de la charge (« id ») ;
#   - destinée à un autre cluster Swarm (« installation ») ;
#   - expirée (« expired ») ou déjà traitée (« replay ») ;
#   - d'un type qu'il ne connaît pas (« unknown »).
#
# Action connue :
#   set_registry   remplace le compte du registre Adipsys dans Portainer (entrée registry.adipsys.com existante,
#                  jamais créée) par le compte propre à la plateforme. Le mot de passe arrive chiffré pour la clé
#                  de cet hôte (/root/.up-actions/host.key) ; il n'est écrit ni sur disque ni dans un journal.
#
# Configuration : /root/.up-update.conf (clé d'API Portainer, comme up-update.sh).
# Journal : /var/log/up-actions.log. Registre des actions traitées : /var/lib/up-actions/done (90 jours).
# Les outils se mettent à jour depuis GitHub au plus une fois par heure ; UP_ACTIONS_NO_SELF_UPDATE=1 désactive.
#
# Dépendances : docker, curl, jq, openssl (3.x), base64, git.

set -euo pipefail
umask 077

readonly VERSION="1.0.0"
SELF="$(readlink -f "$0")"; readonly SELF
readonly REPO_DIR="${UP_REPO_DIR:-$(cd "$(dirname "$SELF")/.." && pwd)}"
readonly KEYS_DIR="${UP_ACTIONS_KEYS_DIR:-${REPO_DIR}/up-tools/actions-keys}"
readonly CONF_FILE="${UP_UPDATE_CONF:-/root/.up-update.conf}"
readonly KEY_DIR="${UP_ACTIONS_HOST_KEY_DIR:-/root/.up-actions}"
readonly HOST_KEY="${KEY_DIR}/host.key"
readonly STATE_DIR="${UP_ACTIONS_STATE_DIR:-/var/lib/up-actions}"
readonly DONE_FILE="${STATE_DIR}/done"
readonly LOG_FILE="${UP_ACTIONS_LOG:-/var/log/up-actions.log}"
readonly LOCK_FILE="${UP_ACTIONS_LOCK:-/run/up-actions.lock}"
readonly AGENT_VOLUME="${UP_ACTIONS_VOLUME:-up-agent_up-agent-data}"
readonly REGISTRY_HOST="registry.adipsys.com"
readonly REGISTRY_URL="${UP_ACTIONS_REGISTRY_URL:-https://${REGISTRY_HOST}}"
readonly UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
readonly MAX_ACTION_BYTES=65536

# Proxy éventuel du client (up-bootstrap.sh --proxy) : utilisé pour joindre le registre, jamais pour Portainer.
UP_HTTP_PROXY=""; UP_NO_PROXY="localhost,127.0.0.1"
# shellcheck disable=SC1090
if [[ -f "${UP_NETWORK_CONF:-/etc/up/up.conf}" ]]; then source "${UP_NETWORK_CONF:-/etc/up/up.conf}"; fi
if [[ -n "$UP_HTTP_PROXY" ]]; then
    export https_proxy="$UP_HTTP_PROXY" HTTPS_PROXY="$UP_HTTP_PROXY" no_proxy="$UP_NO_PROXY" NO_PROXY="$UP_NO_PROXY"
fi

WORK=""
ACTION_ID=""

log()
{
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [up-actions${ACTION_ID:+ ${ACTION_ID}}] $*"
    echo "$line" >> "$LOG_FILE" 2>/dev/null || echo "$line" >&2
}

cleanup() { [[ -z "$WORK" ]] || rm -rf "$WORK"; }
trap cleanup EXIT

now_iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Écriture atomique : $1 fichier cible, $2 droits, contenu sur l'entrée standard.
write_atomic()
{
    local target="$1" mode="$2" tmp
    tmp="$(mktemp "${target}.XXXXXX")"
    cat > "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$target"
}

# ---------------------------------------------------------------- Mise à jour des outils

# git pull du dépôt Adipsys/public au plus une fois par heure (clés publiques et scripts), puis relance.
self_update()
{
    local stamp="${STATE_DIR}/last-pull" before after
    [[ -z "${UP_ACTIONS_UPDATED:-}" && -z "${UP_ACTIONS_NO_SELF_UPDATE:-}" ]] || return 0
    command -v git > /dev/null && [[ -d "${REPO_DIR}/.git" ]] || return 0
    if [[ -f "$stamp" && -z "$(find "$stamp" -mmin +60 2>/dev/null)" ]]; then
        return 0
    fi
    touch "$stamp"
    before="$(git -C "$REPO_DIR" rev-parse HEAD)"
    if ! git -C "$REPO_DIR" pull --ff-only --quiet 2>> "$LOG_FILE"; then
        log "Avertissement : mise à jour des outils impossible, version locale ${before:0:7} utilisée"
        return 0
    fi
    after="$(git -C "$REPO_DIR" rev-parse HEAD)"
    if [[ "$before" != "$after" ]]; then
        log "Outils mis à jour : ${before:0:7} → ${after:0:7}, relance"
        export UP_ACTIONS_UPDATED=1
        exec bash "$SELF" "$@"
    fi
}

# ---------------------------------------------------------------- Clé de l'hôte et signe de vie

ensure_host_key()
{
    if [[ ! -s "$HOST_KEY" ]]; then
        install -d -m 700 "$KEY_DIR"
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "${HOST_KEY}.tmp" 2>/dev/null
        chmod 600 "${HOST_KEY}.tmp"
        mv -f "${HOST_KEY}.tmp" "$HOST_KEY"
        log "Clé de l'hôte créée (${HOST_KEY})"
    fi
}

host_key_sha256() { openssl pkey -in "$HOST_KEY" -pubout -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1; }

write_executor()
{
    local pem
    pem="$(openssl pkey -in "$HOST_KEY" -pubout 2>/dev/null)"
    jq -n --arg version "$VERSION" --arg checked_at "$(now_iso)" --arg host_key "$pem" \
        --arg sha "$(host_key_sha256)" \
        '{version: $version, checked_at: $checked_at, host_key: ($host_key + "\n"), host_key_sha256: $sha}' \
        | write_atomic "${VOLUME_DIR}/executor.json" 644
}

# ---------------------------------------------------------------- Résultats

# $1 état (done|refused|failed), $2 motif (code court, jamais un secret), $3 type de l'action
write_result()
{
    local state="$1" reason="$2" type="${3:-}"
    install -d -m 700 "${VOLUME_DIR}/results"
    jq -n --arg id "$ACTION_ID" --arg type "$type" --arg state "$state" --arg reason "$reason" \
        --arg finished_at "$(now_iso)" --arg executor_version "$VERSION" \
        '{id: $id, type: $type, state: $state, finished_at: $finished_at, executor_version: $executor_version}
         + (if $reason == "" then {} else {reason: $reason} end)' \
        | write_atomic "${VOLUME_DIR}/results/${ACTION_ID}.json" 600
    if [[ "$ACTION_ID" =~ $UUID_RE ]]; then
        printf '%s %s\n' "$ACTION_ID" "$(date -u +%s)" >> "$DONE_FILE"
    fi
    log "${type:-?} : ${state}${reason:+ (${reason})}"
}

# Registre des actions traitées : 90 jours. Résultats : 7 jours (l'agent les a remontés depuis longtemps).
purge()
{
    local limit
    limit=$(( $(date -u +%s) - 90 * 86400 ))
    if [[ -s "$DONE_FILE" ]]; then
        awk -v limit="$limit" '$2 >= limit' "$DONE_FILE" | write_atomic "$DONE_FILE" 600
    fi
    find "${VOLUME_DIR}/results" -maxdepth 1 -name '*.json' -mtime +7 -delete 2>/dev/null || true
}

# ---------------------------------------------------------------- Portainer

load_portainer()
{
    [[ -f "$CONF_FILE" ]] || return 1
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    : "${PORTAINER_URL:=https://127.0.0.1:9443}"
    [[ -n "${PORTAINER_API_KEY:-}" ]]
}

# Appel de l'API Portainer ; corps éventuel sur l'entrée standard (jamais en argument : il peut contenir un secret).
portainer()
{
    local method="$1" path="$2"
    if [[ "$method" == "GET" ]]; then
        curl --fail --silent --insecure --noproxy '*' --max-time 30 \
            --header "X-API-Key: ${PORTAINER_API_KEY}" "${PORTAINER_URL%/}/api${path}"
    else
        curl --fail --silent --insecure --noproxy '*' --max-time 30 \
            --header "X-API-Key: ${PORTAINER_API_KEY}" --header 'Content-Type: application/json' \
            --request "$method" --data-binary @- "${PORTAINER_URL%/}/api${path}"
    fi
}

# ---------------------------------------------------------------- set_registry

# Code HTTP de GET /v2/ du registre avec le compte $1 (mot de passe dans REGISTRY_PASSWORD), sans le mettre en
# argument de curl (visible dans la liste des processus) : configuration curl lue sur l'entrée standard.
registry_status()
{
    local user="$1" escaped
    escaped="$(printf '%s:%s' "$user" "$REGISTRY_PASSWORD" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
    printf 'user = "%s"\n' "$escaped" \
        | curl --silent --max-time 20 --output /dev/null --write-out '%{http_code}' --config - \
            "${REGISTRY_URL%/}/v2/" || true
}

do_set_registry()
{
    local payload="$1" username password_enc expected registries matches count entry entry_id check
    username="$(jq -r '.username // empty' "$payload")"
    password_enc="$(jq -r '.password_enc // empty' "$payload")"
    expected="$(jq -r '.host_key_sha256 // empty' "$payload")"
    if [[ ! "$username" =~ ^robot-[A-Za-z0-9._-]{1,200}$ || -z "$password_enc" || "$(jq -r '.registry // empty' "$payload")" != "$REGISTRY_HOST" ]]; then
        write_result refused fields set_registry; return
    fi
    if [[ "$expected" != "$(host_key_sha256)" ]]; then
        write_result refused host_key set_registry; return
    fi
    REGISTRY_PASSWORD="$(printf '%s' "$password_enc" | base64 -d 2>/dev/null \
        | openssl pkeyutl -decrypt -inkey "$HOST_KEY" -pkeyopt rsa_padding_mode:oaep \
            -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 2>/dev/null)" || REGISTRY_PASSWORD=""
    if [[ -z "$REGISTRY_PASSWORD" ]]; then
        write_result failed decrypt set_registry; return
    fi
    if [[ "$(registry_status "$username")" != "200" ]]; then
        unset REGISTRY_PASSWORD
        write_result failed registry_auth set_registry; return
    fi
    if ! load_portainer; then
        unset REGISTRY_PASSWORD
        write_result failed portainer_conf set_registry; return
    fi
    if ! registries="$(portainer GET /registries)"; then
        unset REGISTRY_PASSWORD
        write_result failed portainer set_registry; return
    fi
    # Entrée du registre Adipsys, quelle que soit la forme de l'adresse (avec ou sans https://, / final).
    matches="$(jq -c --arg host "$REGISTRY_HOST" \
        '[.[] | select((.URL // "") | sub("^https?://"; "") | sub("/+$"; "") == $host)]' <<< "$registries")"
    count="$(jq 'length' <<< "$matches")"
    if [[ "$count" == "0" ]]; then
        unset REGISTRY_PASSWORD
        write_result refused no_entry set_registry; return
    fi
    if [[ "$count" != "1" ]]; then
        unset REGISTRY_PASSWORD
        write_result refused ambiguous set_registry; return
    fi
    entry="$(jq -c '.[0]' <<< "$matches")"
    entry_id="$(jq -r '.Id' <<< "$entry")"
    # Corps : nom et adresse repris de l'entrée ; mot de passe passé par l'environnement de jq, pas en argument.
    if ! REGISTRY_PASSWORD="$REGISTRY_PASSWORD" jq -c --arg user "$username" \
            '{Name: .Name, URL: .URL, BaseURL: (.BaseURL // ""), Authentication: true, Username: $user,
              Password: env.REGISTRY_PASSWORD}' <<< "$entry" \
            | portainer PUT "/registries/${entry_id}" > /dev/null; then
        unset REGISTRY_PASSWORD
        write_result failed portainer set_registry; return
    fi
    unset REGISTRY_PASSWORD
    check="$(portainer GET "/registries/${entry_id}" | jq -r '.Username // empty' || true)"
    if [[ "$check" != "$username" ]]; then
        write_result failed portainer_check set_registry; return
    fi
    log "Portainer : entrée ${REGISTRY_HOST} (n° ${entry_id}) passée au compte ${username}"
    write_result "done" "" set_registry
}

# ---------------------------------------------------------------- Traitement d'une action

already_done() { [[ -s "$DONE_FILE" ]] && grep -q "^$1 " "$DONE_FILE"; }

process()
{
    local file="$1" name kid payload sig type expires cluster
    name="$(basename "$file" .json)"
    ACTION_ID="$name"
    payload="${WORK}/payload"
    sig="${WORK}/sig"
    rm -f "$payload" "$sig"

    if [[ ! "$name" =~ $UUID_RE ]]; then
        log "Fichier d'action ignoré et supprimé : nom invalide"
        rm -f "$file"; return
    fi
    if [[ -f "${VOLUME_DIR}/results/${name}.json" ]] || already_done "$name"; then
        rm -f "$file"; return  # doublon : déjà traité
    fi
    if (( $(stat -c %s "$file") > MAX_ACTION_BYTES )); then
        write_result refused size; rm -f "$file"; return
    fi

    kid="$(jq -r '.kid // empty' "$file" 2>/dev/null || true)"
    if [[ ! "$kid" =~ ^[A-Za-z0-9._-]{1,64}$ || ! -f "${KEYS_DIR}/${kid}.pub" ]] \
        || ! jq -r '.payload' "$file" | base64 -d > "$payload" 2>/dev/null \
        || ! jq -r '.sig' "$file" | base64 -d > "$sig" 2>/dev/null \
        || ! openssl pkeyutl -verify -pubin -inkey "${KEYS_DIR}/${kid}.pub" -rawin -in "$payload" -sigfile "$sig" \
            > /dev/null 2>&1; then
        write_result refused signature; rm -f "$file"; return
    fi
    # La charge est authentique à partir d'ici.
    type="$(jq -r '.type // empty' "$payload")"
    if [[ "$(jq -r '.id // empty' "$payload")" != "$name" || "$(jq -r '.id // empty' "$file")" != "$name" ]]; then
        write_result refused id "$type"; rm -f "$file"; return
    fi
    cluster="$(docker info --format '{{.Swarm.Cluster.ID}}' 2>/dev/null || true)"
    if [[ -z "$cluster" || "$(jq -r '.swarm_cluster_id // empty' "$payload")" != "$cluster" ]]; then
        write_result refused installation "$type"; rm -f "$file"; return
    fi
    expires="$(date -u -d "$(jq -r '.expires_at // empty' "$payload")" +%s 2>/dev/null || echo 0)"
    if (( expires <= $(date -u +%s) )); then
        write_result refused expired "$type"; rm -f "$file"; return
    fi
    case "$type" in
        set_registry) do_set_registry "$payload" ;;
        *) write_result refused unknown "$type" ;;
    esac
    rm -f "$file"
}

# ---------------------------------------------------------------- Main

main()
{
    [[ "$(id -u)" -eq 0 ]] || { echo "À lancer en root." >&2; exit 1; }
    for cmd in docker curl jq openssl base64; do
        command -v "$cmd" > /dev/null || { log "Commande manquante : $cmd"; exit 1; }
    done
    exec 9> "$LOCK_FILE"
    flock -n 9 || exit 0  # passage précédent encore en cours
    install -d -m 700 "$STATE_DIR"
    self_update "$@"

    VOLUME_DIR="$(docker volume inspect --format '{{.Mountpoint}}' "$AGENT_VOLUME" 2>/dev/null || true)"
    [[ -n "$VOLUME_DIR" && -d "$VOLUME_DIR" ]] || exit 0  # pas d'agent sur ce serveur : rien à faire
    readonly VOLUME_DIR

    ensure_host_key
    write_executor
    WORK="$(mktemp -d)"
    shopt -s nullglob
    for file in "${VOLUME_DIR}"/actions/*.json; do
        process "$file"
        ACTION_ID=""
    done
    purge
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
