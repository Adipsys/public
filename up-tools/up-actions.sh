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
# Actions connues :
#   set_registry   remplace le compte du registre Adipsys dans Portainer (entrée registry.adipsys.com existante,
#                  jamais créée) par le compte propre à la plateforme. Le mot de passe arrive chiffré pour la clé
#                  de cet hôte (/root/.up-actions/host.key) ; il n'est écrit ni sur disque ni dans un journal.
#                  Refusée si le Portainer gère plusieurs environnements (« shared_portainer », 1.3.0) : son entrée
#                  du registre est commune à toutes les plateformes qu'il gère.
#   update_stack   met à jour un produit avec up-update.sh (sauvegarde, mise à jour par Portainer, contrôles), en
#                  arrière-plan, pas avant l'heure `not_before`. Refusée sur une stack haute disponibilité (« ha »)
#                  sauf pour la stack de l'agent (images up-agent seules, 1.2.0). Sur un cluster à plusieurs nœuds
#                  (1.4.0), permise seulement si toutes les tâches de la stack tournent sur ce nœud, et sur le nœud
#                  nommé par la console (`node`) s'il l'est ; sinon « other_node » (up-update sauvegarde la base
#                  par docker exec en local). Refusée aussi si la stack n'existe pas (« stack »).
#                  File d'attente (1.5.0) : si une mise à jour tourne déjà, l'action reste en place et démarre au
#                  passage qui suit sa fin (avant 1.5.0 : refus « busy ») ; les actions sont prises dans l'ordre de
#                  leur émission (issued_at). Après un échec (failed), celles qui attendaient déjà leur tour (émises
#                  et dues avant l'échec) sont refusées (« halted ») : la file s'arrête, le support relance. Résultat :
#                  done, done avec motif log_errors (erreurs dans les logs), failed motif precheck (rien n'a été
#                  modifié), update_failed (mise à jour engagée, non aboutie) ou interrupted (serveur redémarré).
#                  Traefik (1.6.0) : une stack dont toutes les images sont traefik est mise à jour depuis n'importe quel
#                  manager ; en cas d'échec up-update remet l'ancienne version (failed, motif rolled_back).
#
# Copie des fichiers de stack (1.7.0) : une fois par heure, et après chaque mise à jour, le fichier de chaque stack de ce
# serveur est lu dans Portainer et déposé tel quel dans le volume de l'agent (stacks.json), avec le nom de ses
# variables, jamais leur valeur (les mots de passe y sont). L'agent ne l'envoie que si la console le demande. UP_STACK_FILES=0 dans
# /root/.up-update.conf la désactive.
#
# Redémarrage du serveur (1.8.0, action signée `reboot`) : seulement un serveur seul (un nœud Swarm) dont Debian demande
# le redémarrage, après contrôles (do_reboot) ; le résultat n'est écrit qu'une fois le serveur et ses services revenus.
#
# Mises à jour Debian (1.9.0) : une fois par heure, liste des paquets en attente et état des mises à jour automatiques,
# déposés dans le volume de l'agent (updates.json). Lecture seule : apt n'est appelé qu'en simulation, rien n'est
# téléchargé ni installé ; les listes de paquets sont celles qu'apt-daily a rafraîchies.
#
# Configuration : /root/.up-update.conf (clé d'API Portainer, comme up-update.sh).
# Journal : /var/log/up-actions.log. Registre des actions traitées : /var/lib/up-actions/done (90 jours).
# Les outils se mettent à jour depuis GitHub au plus une fois par heure ; UP_ACTIONS_NO_SELF_UPDATE=1 désactive.
#
# Dépendances : docker, curl, jq, openssl (3.x), base64, git.

set -euo pipefail
umask 077

readonly VERSION="1.9.0"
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
readonly RUNNING_FILE="${STATE_DIR}/running.json"  # mise à jour en cours (update_stack)
readonly HALT_FILE="${STATE_DIR}/halted"  # dernier échec d'update_stack : « <epoch> <id> » (1.5.0)
readonly STACKS_STAMP="${STATE_DIR}/last-stacks"  # dernière copie des fichiers de stack (1.7.0)
readonly UPDATES_STAMP="${STATE_DIR}/last-updates"  # dernier relevé des mises à jour Debian (1.9.0)
readonly SINCE_FILE="${STATE_DIR}/security-since.json"  # correctifs de sécurité en attente : date du premier constat
readonly REBOOT_FILE="${STATE_DIR}/reboot.json"  # redémarrage demandé, retour pas encore constaté (1.8.0)
readonly SYSROOT="${UP_ACTIONS_SYSROOT:-}"  # racine des fichiers système lus par les contrôles (tests)
readonly REBOOT_START_MAX=600  # s : au-delà, le système n'a pas redémarré
readonly REBOOT_RETURN_MIN=120  # s après le démarrage : avant, Swarm peut encore donner l'état d'avant l'arrêt
readonly REBOOT_RETURN_MAX=900  # s après le démarrage : services toujours absents = échec
readonly TEMPLATES_DIR="${REPO_DIR}/stacks"
readonly UP_UPDATE="${UP_ACTIONS_UP_UPDATE:-${REPO_DIR}/up-tools/up-update.sh}"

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
    local payload="$1" username password_enc expected environments registries matches count entry entry_id check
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
    # L'entrée du registre d'un Portainer est commune à tous ses environnements : un Portainer qui en gère plusieurs
    # (Portainer séparé de la prod, d'Interway…) changerait le compte d'autres plateformes. Refus, sans rien modifier.
    if ! environments="$(portainer GET /endpoints | jq 'length')"; then
        unset REGISTRY_PASSWORD
        write_result failed portainer set_registry; return
    fi
    if (( environments != 1 )); then
        unset REGISTRY_PASSWORD
        log "set_registry refusé : ce Portainer gère ${environments} environnements (entrée du registre partagée)"
        write_result refused shared_portainer set_registry; return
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

# ---------------------------------------------------------------- update_stack

# Stack haute disponibilité (SPEC.md §12.2 du dépôt up-agent) : service hm-ha-master, plusieurs services ou réplicas
# hm-ha-web / hm-ha-db, ou hm-web en HA=1 / HM_ROLE=replica. Dans le doute : HA. Le nombre de nœuds du cluster n'en
# fait plus partie (1.4.0) : voir stack_on_this_node.
is_ha()
{
    local stack="$1" services name image replicas desired env
    docker node ls -q > /dev/null 2>&1 || return 0
    services="$(docker service ls --filter "label=com.docker.stack.namespace=${stack}" \
        --format '{{.Name}}|{{.Image}}|{{.Replicas}}' 2>/dev/null)" || return 0
    grep -q 'hm-ha-master' <<< "$services" && return 0
    (( $(grep -c '/hm-ha-web:' <<< "$services" || true) <= 1 )) || return 0
    (( $(grep -c '/hm-ha-db:' <<< "$services" || true) <= 1 )) || return 0
    while IFS='|' read -r name image replicas; do
        [[ -n "$name" ]] || continue
        if [[ "$image" == */hm-ha-web:* || "$image" == */hm-ha-db:* ]]; then
            desired="${replicas#*/}"; desired="${desired%% *}"
            [[ "$desired" =~ ^[0-9]+$ ]] || return 0
            (( desired <= 1 )) || return 0
        fi
        if [[ "$name" == *_hm-web ]]; then
            env="$(docker service inspect --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}' "$name" 2>/dev/null)" \
                || return 0
            jq -e 'any(.[]?; . == "HA=1" or . == "HM_ROLE=replica")' <<< "$env" > /dev/null && return 0
        fi
    done <<< "$services"
    return 1
}

# Vrai si le cluster Swarm a plus d'un nœud (dans le doute : oui).
multi_node()
{
    local nodes
    nodes="$(docker node ls -q 2>/dev/null | wc -l)" || return 0
    (( nodes != 1 ))
}

# Vrai si toutes les tâches en cours de la stack $1 tournent sur ce nœud, aucun service n'est global et, si la console
# a nommé un nœud ($2), c'est celui-ci (1.4.0). Dans le doute : faux.
stack_on_this_node()
{
    local stack="$1" wanted="$2" self placed
    self="$(docker node inspect self --format '{{.Description.Hostname}}' 2>/dev/null)" || return 1
    [[ -n "$self" ]] || return 1
    [[ -z "$wanted" || "$wanted" == "$self" ]] || return 1
    docker service ls --filter "label=com.docker.stack.namespace=${stack}" --format '{{.Mode}}' 2>/dev/null \
        | grep -qx global && return 1
    placed="$(docker stack ps "$stack" --filter desired-state=running --format '{{.Node}}' 2>/dev/null | sort -u)" \
        || return 1
    [[ "$placed" == "$self" ]]
}

# Vrai si toutes les images de la stack $1 sont up-agent : sa mise à jour ne coupe aucun service client et ne touche
# à aucune base, elle est donc permise aussi sur un cluster à plusieurs nœuds ou en haute disponibilité (1.2.0).
agent_stack()
{
    local images
    images="$(docker service ls --filter "label=com.docker.stack.namespace=$1" --format '{{.Image}}' 2>/dev/null)" \
        || return 1
    [[ -n "$images" ]] && ! grep -qvE '/up-agent:[^/]+$' <<< "$images"
}

# Vrai si toutes les images de la stack $1 sont Traefik (1.6.0) : une instance par manager, sans base. La mise à jour
# passe par n'importe quel manager ; up-update contrôle les sites publiés et remet l'ancienne version en cas d'échec.
traefik_stack()
{
    local images
    images="$(docker service ls --filter "label=com.docker.stack.namespace=$1" --format '{{.Image}}' 2>/dev/null)" \
        || return 1
    [[ -n "$images" ]] && ! grep -qvE '^([^[:space:]]*/)?traefik:[^/]+$' <<< "$images"
}

stack_exists()
{
    [[ -n "$(docker service ls -q --filter "label=com.docker.stack.namespace=$1" 2>/dev/null)" ]]
}

# Mise à jour lancée précédemment et dont le processus a disparu (redémarrage du serveur...) : résultat « interrupted ».
check_running()
{
    local pid id
    [[ -f "$RUNNING_FILE" ]] || return 0
    pid="$(jq -r '.pid // 0' "$RUNNING_FILE" 2>/dev/null || echo 0)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 0 )) && kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    id="$(jq -r '.id // empty' "$RUNNING_FILE" 2>/dev/null || true)"
    rm -f "$RUNNING_FILE"
    if [[ "$id" =~ $UUID_RE && ! -f "${VOLUME_DIR}/results/${id}.json" ]]; then
        ACTION_ID="$id"
        write_result failed interrupted update_stack
        halt_queue "$id"
        ACTION_ID=""
    fi
}

# Retourne 1 si l'action doit rester en attente (heure de début pas encore atteinte) : le fichier est conservé.
do_update_stack()
{
    local payload="$1" stack version not_before
    stack="$(jq -r '.stack // empty' "$payload")"
    version="$(jq -r '.version // empty' "$payload")"
    if [[ ! "$stack" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,119}$ || ! "$version" =~ ^[0-9][0-9A-Za-z.+-]{0,79}$ ]]; then
        write_result refused fields update_stack; return 0
    fi
    not_before="$(date -u -d "$(jq -r '.not_before // empty' "$payload")" +%s 2>/dev/null || echo 0)"
    if (( not_before > $(date -u +%s) )); then
        return 1
    fi
    if ! stack_exists "$stack"; then
        write_result refused stack update_stack; return 0
    fi
    # File d'attente : émise avant le dernier échec, la suite est abandonnée (sauf la stack de l'agent).
    if ! agent_stack "$stack" && issued_before_halt "$payload"; then
        write_result refused halted update_stack; return 0
    fi
    if [[ -f "$RUNNING_FILE" ]]; then
        return 1  # une mise à jour tourne : celle-ci attend son tour (expiration toujours vérifiée)
    fi
    if ! agent_stack "$stack" && is_ha "$stack"; then
        write_result refused ha update_stack; return 0
    fi
    if ! agent_stack "$stack" && ! traefik_stack "$stack" && multi_node && ! stack_on_this_node "$stack" "$(jq -r '.node // empty' "$payload")"; then
        write_result refused other_node update_stack; return 0
    fi
    if [[ ! -x "$UP_UPDATE" && ! -f "$UP_UPDATE" ]]; then
        write_result failed up_update update_stack; return 0
    fi
    # Registre « done » d'abord : l'action ne peut plus être rejouée, même si le serveur redémarre pendant la mise à jour.
    printf '%s %s\n' "$ACTION_ID" "$(date -u +%s)" >> "$DONE_FILE"
    # 9>&- : le processus détaché ne garde pas le verrou, les passages suivants continuent (signe de vie, autres actions).
    setsid bash "$SELF" --run-update "$ACTION_ID" "$stack" "$version" < /dev/null > /dev/null 2>&1 9>&- &
    jq -n --arg id "$ACTION_ID" --arg stack "$stack" --arg version "$version" --argjson pid "$!" \
        --arg started_at "$(now_iso)" '{id: $id, stack: $stack, version: $version, pid: $pid, started_at: $started_at}' \
        | write_atomic "$RUNNING_FILE" 600
    log "update_stack : ${stack} → ${version}, up-update lancé (processus $!)"
    return 0
}

# Processus détaché : lance up-update, puis écrit le résultat.
run_update()
{
    local id="$1" stack="$2" version="$3" code=0 state reason
    ACTION_ID="$id"
    VOLUME_DIR="$(docker volume inspect --format '{{.Mountpoint}}' "$AGENT_VOLUME" 2>/dev/null || true)"
    [[ -n "$VOLUME_DIR" ]] || exit 1
    log "update_stack : up-update -s ${stack} -v ${version} -y"
    UP_UPDATE_NO_SELF_UPDATE=1 bash "$UP_UPDATE" -s "$stack" -v "$version" -y > /dev/null 2>&1 || code=$?
    case "$code" in
        0) state="done"; reason="" ;;
        3) state="done"; reason="log_errors" ;;
        1) state="failed"; reason="precheck" ;;  # refus de up-update avant toute modification
        4) state="failed"; reason="rolled_back" ;;  # Traefik : ancienne version remise en service (1.6.0)
        *) state="failed"; reason="update_failed" ;;
    esac
    write_result "$state" "$reason" update_stack
    if [[ "$state" == "failed" ]]; then
        halt_queue "$id"
    fi
    rm -f "$RUNNING_FILE" "$STACKS_STAMP"  # fichiers de stack relus au passage suivant
}

# Vrai si l'action $1 (charge) attendait déjà son tour au dernier échec d'update_stack sur ce serveur : émise avant
# lui et dont l'heure de début était atteinte. Une action programmée pour plus tard ne fait pas partie de la file.
issued_before_halt()
{
    local halted issued start
    [[ -s "$HALT_FILE" ]] || return 1
    read -r halted _ < "$HALT_FILE" || return 1
    [[ "$halted" =~ ^[0-9]+$ ]] || return 1
    issued="$(date -u -d "$(jq -r '.issued_at // empty' "$1")" +%s 2>/dev/null || echo 0)"
    start="$(date -u -d "$(jq -r '.not_before // empty' "$1")" +%s 2>/dev/null || echo 0)"
    (( issued <= halted && start <= halted ))
}

# Échec d'update_stack ($1 identifiant) : arrête la file des actions émises avant maintenant.
halt_queue()
{
    printf '%s %s\n' "$(date -u +%s)" "$1" | write_atomic "$HALT_FILE" 600
    log "update_stack en échec : file arrêtée (actions émises avant maintenant refusées)"
}

# ---------------------------------------------------------------- reboot (1.8.0, SPEC.md §19)

boot_id() { cat "${SYSROOT}/proc/sys/kernel/random/boot_id" 2>/dev/null || true; }

# Services Swarm au complet (« nom ») ; ceux à 0 réplica ou déjà en défaut avant l'arrêt ne sont pas attendus après.
services_up()
{
    docker service ls --format '{{.Name}}|{{.Replicas}}' 2>/dev/null \
        | awk -F'|' '{split($2, r, /[\/ ]/); if (r[2] > 0 && r[1] >= r[2]) print $1}'
}

# Conteneurs lancés hors Swarm (Portainer…) : « nom|politique de redémarrage ».
plain_containers()
{
    local ids
    ids="$(docker ps -q 2>/dev/null)" || return 1
    [[ -n "$ids" ]] || return 0
    # shellcheck disable=SC2086
    docker inspect --format \
        '{{index .Config.Labels "com.docker.swarm.service.id"}}|{{.HostConfig.AutoRemove}}|{{.Name}}|{{.HostConfig.RestartPolicy.Name}}' \
        $ids 2>/dev/null | awk -F'|' '($1 == "" || $1 == "<no value>") && $2 != "true" {sub("^/", "", $3); print $3 "|" $4}'
}

# Motif qui empêche de redémarrer maintenant (code court), vide si tout est bon. Dans le doute : un motif.
reboot_blocker()
{
    local latest mount avail unit policies
    command -v pgrep > /dev/null && command -v systemctl > /dev/null && [[ -n "$(boot_id)" ]] || { echo check; return; }
    [[ -e "${SYSROOT}/run/reboot-required" ]] || { echo not_needed; return; }
    ! multi_node || { echo cluster; return; }
    # Rien en cours : mise à jour de stack, outils up-*, sauvegarde ou restauration, installation de paquets.
    if [[ -f "$RUNNING_FILE" ]] || pgrep -f '(up-update|up-setup|up-bootstrap|portainer-update)\.sh' > /dev/null; then
        echo busy; return
    fi
    if pgrep -f 'docker-(db|volume|engine)-backup\.sh|docker-hm-restore\.sh' > /dev/null \
        || pgrep -x 'mysqldump|mariadb-dump|mariabackup|mariadb-backup|xtrabackup' > /dev/null; then
        echo backup; return
    fi
    if pgrep -x 'apt|apt-get|aptitude|dpkg' > /dev/null || pgrep -f 'bin/unattended-upgrade( |$)' > /dev/null \
        || [[ -n "$(dpkg --audit 2>&1)" ]]; then
        echo packages; return
    fi
    # Le système doit pouvoir démarrer seul : noyau complet, place disque, aucun disque à déverrouiller à la main.
    latest="$(find "${SYSROOT}/boot" -maxdepth 1 -name 'vmlinuz-*' 2>/dev/null | sort -V | tail -n 1)"
    [[ -n "$latest" && -s "$latest" && -s "${latest/vmlinuz-/initrd.img-}" ]] || { echo kernel; return; }
    for mount in / /var/lib/docker; do
        avail="$(df -Pk "$mount" 2>/dev/null | awk 'NR == 2 {print $4}')"
        [[ "$avail" =~ ^[0-9]+$ ]] && (( avail >= 1048576 )) || { echo disk; return; }
    done
    if awk '!/^[[:space:]]*(#|$)/ && ($3 == "" || $3 == "none" || $3 == "-") {found = 1} END {exit !found}' \
            "${SYSROOT}/etc/crypttab" 2>/dev/null \
        || { command -v zfs > /dev/null && zfs get -H -o value keylocation 2>/dev/null | grep -x prompt > /dev/null; }; then
        echo crypt; return
    fi
    # Docker et cron (qui lance ce script) doivent revenir seuls, ainsi que les conteneurs hors Swarm.
    for unit in docker cron; do
        systemctl is-enabled --quiet "$unit" 2>/dev/null || { echo boot; return; }
    done
    policies="$(plain_containers)" || { echo check; return; }
    if grep -vE '^$|\|(always|unless-stopped)$' <<< "$policies" > /dev/null; then
        echo restart_policy; return
    fi
}

# Retourne 1 si l'action doit rester en attente (heure de début pas encore atteinte).
do_reboot()
{
    local payload="$1" not_before latest reason services containers
    not_before="$(date -u -d "$(jq -r '.not_before // empty' "$payload")" +%s 2>/dev/null || echo 0)"
    latest="$(date -u -d "$(jq -r '.latest // empty' "$payload")" +%s 2>/dev/null || echo 0)"
    # `date -d ""` donne minuit : les deux champs doivent être présents
    if [[ -z "$(jq -r '.not_before // empty' "$payload")" || -z "$(jq -r '.latest // empty' "$payload")" ]] \
        || (( not_before == 0 || latest < not_before )); then
        write_result refused fields reboot; return 0
    fi
    (( not_before <= $(date -u +%s) )) || return 1
    if (( latest < $(date -u +%s) )); then
        write_result refused late reboot; return 0  # hors du créneau choisi : ne jamais redémarrer plus tard
    fi
    reason="$(reboot_blocker)" || reason="check"
    if [[ -n "$reason" ]]; then
        write_result refused "$reason" reboot; return 0
    fi
    services="$(services_up | jq -R -s 'split("\n") | map(select(. != ""))')"
    containers="$(plain_containers | cut -d'|' -f1 | jq -R -s 'split("\n") | map(select(. != ""))')"
    # Registre « done » et état d'abord, forcés sur le disque : l'action ne peut pas être rejouée après le démarrage.
    printf '%s %s\n' "$ACTION_ID" "$(date -u +%s)" >> "$DONE_FILE"
    jq -n --arg id "$ACTION_ID" --arg boot_id "$(boot_id)" --argjson asked_at "$(date -u +%s)" \
        --argjson services "$services" --argjson containers "$containers" \
        '{id: $id, boot_id: $boot_id, asked_at: $asked_at, services: $services, containers: $containers}' \
        | write_atomic "$REBOOT_FILE" 600
    log "reboot : contrôles passés, redémarrage du serveur"
    sync
    if ! systemctl reboot; then
        rm -f "$REBOOT_FILE"
        write_result failed command reboot
    fi
    return 0
}

# Services et conteneurs notés avant l'arrêt et pas encore revenus.
reboot_missing()
{
    local up running name
    up="$(services_up)"
    running="$(docker ps --format '{{.Names}}' 2>/dev/null)" || { echo docker; return; }
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        # Le conteneur doit aussi exister ici : l'état de Swarm seul peut dater d'avant l'arrêt.
        grep -qxF -- "$name" <<< "$up" \
            && [[ -n "$(docker ps -q --filter "label=com.docker.swarm.service.name=${name}" 2>/dev/null)" ]] || echo "$name"
    done < <(jq -r '.services[]' "$REBOOT_FILE")
    while IFS= read -r name; do
        [[ -z "$name" ]] || grep -qxF -- "$name" <<< "$running" || echo "$name"
    done < <(jq -r '.containers[]' "$REBOOT_FILE")
}

# Suite d'un redémarrage demandé. Retourne 1 tant qu'il n'est pas terminé : aucune autre action n'est prise.
check_reboot()
{
    local asked uptime missing
    [[ -f "$REBOOT_FILE" ]] || return 0
    ACTION_ID="$(jq -r '.id // empty' "$REBOOT_FILE" 2>/dev/null || true)"
    asked="$(jq -r '.asked_at // 0' "$REBOOT_FILE" 2>/dev/null || echo 0)"
    if [[ ! "$ACTION_ID" =~ $UUID_RE || ! "$asked" =~ ^[0-9]+$ ]]; then
        rm -f "$REBOOT_FILE"; ACTION_ID=""; return 0
    fi
    if [[ "$(boot_id)" == "$(jq -r '.boot_id' "$REBOOT_FILE")" ]]; then
        (( $(date -u +%s) - asked >= REBOOT_START_MAX )) || return 1
        write_result failed not_rebooted reboot
    else
        uptime="$(awk '{print int($1)}' "${SYSROOT}/proc/uptime" 2>/dev/null || echo 0)"
        (( uptime >= REBOOT_RETURN_MIN )) || return 1
        missing="$(reboot_missing)"
        if [[ -z "$missing" ]]; then
            write_result "done" "" reboot
        elif (( uptime < REBOOT_RETURN_MAX )); then
            return 1
        else
            log "reboot : pas revenus après $((uptime / 60)) min : $(tr '\n' ' ' <<< "$missing")"
            write_result failed services reboot
        fi
    fi
    rm -f "$REBOOT_FILE"
    ACTION_ID=""
}

# ---------------------------------------------------------------- Copie des fichiers de stack (1.7.0, SPEC.md §18)

# Stacks Portainer (JSON de /stacks, $1) de ce serveur : même règle que local_stacks de up-update.sh.
local_stacks()
{
    local swarm engine id info ids='[]'
    swarm="$(docker info --format '{{.Swarm.Cluster.ID}}' 2>/dev/null || true)"
    engine="$(docker info --format '{{.ID}}' 2>/dev/null || true)"
    for id in $(jq -r '[.[] | select((.SwarmId // "") == "") | .EndpointId] | unique | .[]' <<< "$1"); do
        info="$(portainer GET "/endpoints/${id}/docker/info" 2>/dev/null)" || continue
        if jq -e --arg swarm "$swarm" --arg engine "$engine" \
            '($engine != "" and .ID == $engine) or ($swarm != "" and .Swarm.Cluster.ID == $swarm)' <<< "$info" > /dev/null 2>&1; then
            ids="$(jq -c --argjson id "$id" '. + [$id]' <<< "$ids")"
        fi
    done
    jq -c --arg swarm "$swarm" --argjson ids "$ids" \
        '[.[] | select(if (.SwarmId // "") == "" then (.EndpointId | IN($ids[])) else .SwarmId == $swarm end)]' <<< "$1"
}

# Modèle public dont vient un fichier de stack (entrée standard), d'après ses images ; vide si aucun.
template_of()
{
    local images
    images="$(grep -E '^[[:space:]]*image:' || true)"
    case "$images" in
        *hm-ha-master*) echo hotspotmanager-ha.yml ;;
        *hm-ha-web*) echo hotspotmanager.yml ;;
        *dnsp-ha-web*) echo dnsprotect.yml ;;
        *studio-ha-web*) echo studio.yml ;;
        *hm-rsyslog*) echo rsyslog.yml ;;
        */up-agent:*) echo up-agent.yml ;;
        *traefik:*) echo traefik.yml ;;
    esac
}

# Écrit stacks.json dans le volume de l'agent. Toute erreur laisse la copie précédente en place.
write_stacks()
(
    set -euo pipefail
    stacks="$(portainer GET /stacks)" && stacks="$(local_stacks "$stacks")" || { log "Fichiers de stack : Portainer illisible"; exit 1; }
    items=""
    while IFS= read -r stack; do
        [[ -n "$stack" ]] || continue
        name="$(jq -r '.Name' <<< "$stack")"
        content="$(portainer GET "/stacks/$(jq -r '.Id' <<< "$stack")/file" | jq -r '.StackFileContent // empty')" || content=""
        if [[ -z "$content" || "${#content}" -gt 100000 ]]; then
            log "Fichier de la stack ${name} absent ou trop long : non copié"; continue
        fi
        template="$(template_of <<< "$content")"
        [[ -n "$template" && -f "${TEMPLATES_DIR}/${template}" ]] || template=""
        item="$(jq -cnS --arg stack "$name" --arg content "$content" --arg template_name "$template" \
            --arg template "$([[ -z "$template" ]] || cat "${TEMPLATES_DIR}/${template}")" \
            --argjson variables "$(jq -c '[(.Env // [])[].name] | unique' <<< "$stack")" \
            '{stack: $stack, content: $content, variables: $variables}
             + (if $template_name == "" then {} else {template_name: $template_name, template: $template} end)')"
        items+="$(jq -c --arg sha "$(sha256sum <<< "$item" | cut -d' ' -f1)" '. + {sha256: $sha}' <<< "$item")"$'\n'
    done < <(jq -c 'group_by(.Name) | map(max_by(.Id)) | .[:50][]' <<< "$stacks")
    printf '%s' "$items" | jq -c -s --arg checked_at "$(now_iso)" '{checked_at: $checked_at, stacks: .}' \
        | write_atomic "${VOLUME_DIR}/stacks.json" 600
)

copy_stacks()
{
    [[ -z "$(find "$STACKS_STAMP" -mmin -60 2>/dev/null)" ]] || return 0
    [[ ! -f "$RUNNING_FILE" ]] || return 0
    touch "$STACKS_STAMP"
    load_portainer || return 0
    if [[ "${UP_STACK_FILES:-1}" == "0" ]]; then
        rm -f "${VOLUME_DIR}/stacks.json"
        return 0
    fi
    write_stacks || true  # ne doit jamais empêcher les actions
}

# ---------------------------------------------------------------- Mises à jour Debian (1.9.0, SPEC.md §20)

# Date (epoch) de l'index des mises à jour de sécurité, signée par Debian ; vide si aucun index.
# Debian le republie chaque jour : une date ancienne = listes plus rafraîchies, ou version plus maintenue.
security_index()
{
    local file line stamp newest=""
    for file in "${SYSROOT}"/var/lib/apt/lists/*security*Release; do
        [[ -f "$file" ]] || continue
        line="$(grep -m1 '^Date: ' "$file" || true)"
        stamp="$(date -u -d "${line#Date: }" +%s 2>/dev/null)" || continue
        [[ -n "$line" ]] && (( stamp > ${newest:-0} )) && newest="$stamp"
    done
    echo "$newest"
}

# Mises à jour automatiques réellement actives : paquet, réglage d'apt et minuterie. « true » ou « false ».
unattended_enabled()
{
    local installed periodic
    installed="$(dpkg-query -W -f '${db:Status-Status}' unattended-upgrades 2>/dev/null || true)"
    periodic="$(apt-config dump --format '%v%n' APT::Periodic::Unattended-Upgrade 2>/dev/null | tail -1)"
    if [[ "$installed" == "installed" && -n "$periodic" && "$periodic" != "0" ]] \
        && systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null; then echo true; else echo false; fi
}

# Écrit updates.json dans le volume de l'agent. Toute erreur laisse le relevé précédent en place.
write_updates()
(
    set -euo pipefail
    shopt -s nullglob
    sim="$(LC_ALL=C timeout 120 nice -n 19 apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null)" \
        || { log "Mises à jour Debian : simulation d'apt en échec"; exit 1; }
    last_run="$(stat -c %Y "${SYSROOT}"/var/lib/apt/periodic/{upgrade-stamp,unattended-upgrades-stamp} 2>/dev/null \
        | sort -n | tail -1 || true)"
    held="$(apt-mark showhold 2>/dev/null | jq -R -s -c 'split("\n") | map(select(. != "")) | .[:50]')"
    since="$(jq -c 'if type == "object" then . else {} end' "$SINCE_FILE" 2>/dev/null || true)"
    packages="$(grep '^Inst ' <<< "$sim" | jq -R -s -c --argjson since "${since:-{\}}" --argjson now "$(date -u +%s)" '
        [split("\n")[] | capture("^Inst (?<name>[^ ]+)( \\[(?<installed>[^]]*)\\])? \\((?<candidate>[^ ]+) (?<origin>[^)]*)\\)")
         | {name, installed, candidate, security: (.origin | test("security"; "i"))}
         | if .security then .since = ($since[.name] // $now) else . end]' || true)"
    [[ -n "$packages" ]] || packages='[]'
    jq -c 'map(select(.security) | {(.name): .since}) | add // {}' <<< "$packages" | write_atomic "$SINCE_FILE" 600
    jq -c --arg checked_at "$(now_iso)" --arg index "$(security_index)" --arg last_run "$last_run" \
        --argjson enabled "$(unattended_enabled)" --argjson held "$held" '
        def iso: if . == "" then null else (tonumber | todate) end;
        {checked_at: $checked_at, total: length, security: (map(select(.security)) | length),
         security_since: (map(.since // empty) | min | if . == null then null else todate end),
         security_index_at: ($index | iso), auto_enabled: $enabled, auto_last_run: ($last_run | iso), held: $held,
         packages: (sort_by((.security | not), .name) | .[:80]
                    | map({name, installed, candidate, security} | with_entries(select(.value != null))))}' <<< "$packages" \
        | write_atomic "${VOLUME_DIR}/updates.json" 600
)

check_updates()
{
    [[ -z "$(find "$UPDATES_STAMP" -mmin -60 2>/dev/null)" ]] || return 0
    command -v apt-get > /dev/null || return 0
    touch "$UPDATES_STAMP"
    write_updates || true  # ne doit jamais empêcher les actions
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
        update_stack) do_update_stack "$payload" || return 0 ;;  # pas encore l'heure : action conservée
        reboot) do_reboot "$payload" || return 0 ;;
        *) write_result refused unknown "$type" ;;
    esac
    rm -f "$file"
}

# Fichiers d'action dans l'ordre de leur émission (issued_at de la charge, lue sans vérification : elle ne sert qu'à
# l'ordre, chaque action est vérifiée ensuite) ; une charge illisible passe en premier et sera refusée (1.5.0).
ordered_actions()
{
    local file issued
    for file in "${VOLUME_DIR}"/actions/*.json; do
        issued="$(jq -r '.payload // empty' "$file" 2>/dev/null | base64 -d 2>/dev/null \
            | jq -r '.issued_at // empty' 2>/dev/null || true)"
        [[ "$issued" =~ ^[0-9TZ:.+-]+$ ]] || issued=""
        printf '%s\t%s\n' "${issued:-0}" "$file"
    done | LC_ALL=C sort -t $'\t' -k1,1 -k2,2 | cut -f2-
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
    install -d -m 700 "${VOLUME_DIR}/results"
    check_running
    check_reboot || exit 0  # redémarrage en cours : rien d'autre avant le retour des services
    WORK="$(mktemp -d)"
    shopt -s nullglob
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        process "$file"
        ACTION_ID=""
        [[ ! -f "$REBOOT_FILE" ]] || exit 0  # le serveur s'arrête
    done < <(ordered_actions)
    purge
    copy_stacks
    check_updates
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" == "--run-update" ]]; then
        run_update "$2" "$3" "$4"
    else
        main "$@"
    fi
fi
