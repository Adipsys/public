#!/usr/bin/env bash
# Mise à jour d'un produit Adipsys (stack Portainer) avec sauvegarde préalable.
#
#   up-update.sh -l                                   liste les stacks et leur PRODUCT_VERSION
#   up-update.sh -s STACK -v VERSION [options]        met à jour la stack
#   up-update.sh -s STACK --rollback DOSSIER [-y]     restaure la sauvegarde et l'ancienne version (support Adipsys)
#
# Options :
#   -t SECONDES   délai d'attente de la mise à jour (défaut 900, 300 pour Traefik)
#   -y            pas de confirmation interactive
#   --no-http     ne pas tester la page de connexion
#   --no-image-check  ne pas vérifier ni télécharger les images avant la mise à jour
#
# Étapes d'une mise à jour :
#   1. vérifications (version plus récente que l'installée, stack saine, place disque) et téléchargement des images de la nouvelle version
#      par Portainer (identifiants du registre) : une version inexistante est refusée avant toute coupure ;
#   2. sauvegarde de la base (mariadb-dump ou mysqldump) et des volumes de données dans /backups/pre-update/ ;
#   3. changement de PRODUCT_VERSION par l'API Portainer (la stack reste gérée par Portainer) ;
#      à partir de la 3.43.0, le fichier de la stack Hotspot Manager est aussi basculé de l'image
#      memcached de Docker Hub (Debian 9, obsolète) vers l'image Adipsys hm-memcached (voir migrate_stack_file) ;
#      le fichier d'origine est conservé dans la sauvegarde et remis par le retour arrière ;
#   4. attente que tous les services soient à jour, que l'entrypoint ait fini (message de fin
#      dans les logs, ex. hm-web) et que la page de connexion réponde ;
#   5. contrôle des logs des services depuis la mise à jour (copiés dans DOSSIER/logs/) :
#      migration de base commencée sans être terminée, lignes d'erreur.
# Stack Traefik (toutes ses images sont traefik) : la version est celle de l'image (« 3.8.3 » ou « v3.8.3 »), pas
# PRODUCT_VERSION. Même version majeure seulement (la migration v2 → v3 demande de revoir la configuration). Les sites
# publiés qui répondaient avant doivent répondre après ; sinon l'ancienne version est remise automatiquement : Traefik
# n'a pas de base, ce retour arrière ne perd aucune donnée.
#
# Codes de sortie : 0 réussite, 2 échec, 3 réussite avec erreurs dans les logs, 4 échec avec retour automatique à
# l'ancienne version (Traefik). En cas d'échec ou d'erreurs d'un produit,
# l'outil renvoie vers le support Adipsys : le retour arrière efface des données, il n'est pas proposé.
# Les migrations de base ne sont pas réversibles : en cas d'échec, le retour arrière restaure
# la sauvegarde (il efface les données écrites depuis la mise à jour) et se lance à la main.
#
# Configuration : /root/.up-update.conf (droits 600)
#   PORTAINER_API_KEY="ptr_..."          Portainer → My account → Access tokens
#   PORTAINER_URL="https://127.0.0.1:9443"   (optionnel)
#
# Le script se met à jour au lancement (git pull du dépôt Adipsys/public dans lequel il se trouve) ;
# UP_UPDATE_NO_SELF_UPDATE=1 désactive cette mise à jour.
#
# Dépendances : docker, curl, jq, gzip, tar, git.

set -euo pipefail
umask 077

readonly CONF_FILE="${UP_UPDATE_CONF:-/root/.up-update.conf}"
readonly BACKUP_ROOT="${UP_UPDATE_BACKUP_ROOT:-/backups/pre-update}"
readonly LOG_FILE="${UP_UPDATE_LOG:-/var/log/up-update.log}"
readonly LOCK_FILE="${UP_UPDATE_LOCK:-/run/up-update.lock}"
readonly RETENTION="${UP_UPDATE_RETENTION:-3}"
readonly POLL="${UP_UPDATE_POLL:-10}"
# Volumes non sauvegardés : la base (sauvegardée par un export SQL), les logs, les index Elasticsearch.
readonly VOLUME_EXCLUDE="${UP_UPDATE_VOLUME_EXCLUDE:-db_vol|logs|dashboard}"
readonly DB_SERVICE_PATTERN='_(hm-db-seed|hm-db|dnsp-db|studio-db)\.'
# Lignes de log signalées après une mise à jour (expression régulière étendue, sans casse).
readonly LOG_ERROR_PATTERN="${UP_UPDATE_LOG_ERRORS:-(^|[^[:alnum:]_])(error|fatal|exception|sqlstate|failed|failure)([^[:alnum:]_]|$)}"
# Lignes à ne pas signaler (ex. bruit connu d'un produit) ; vide : aucune.
readonly LOG_IGNORE_PATTERN="${UP_UPDATE_LOG_IGNORE:-}"
# Première version dont l'image hm-memcached repose sur une Debian à jour.
readonly HM_MEMCACHED_MIN_VERSION="3.43.0"

STACK=""
VERSION=""
ROLLBACK_DIR=""
TIMEOUT=""
ASSUME_YES=0
HTTP_CHECK=1
IMAGE_CHECK=1
LIST=0
ENGAGED=0   # 1 dès que la stack va être modifiée

# Tant que rien n'est modifié, toute erreur sort avec le code 1 (« refusée avant toute modification » dans la console),
# quel que soit le code de la commande en cause ; les codes 2 et plus annoncent une mise à jour engagée.
on_exit()
{
    local code=$?
    if (( code > 1 && ! ENGAGED )); then
        log "ERREUR : arrêt inattendu (code ${code}) avant toute modification de la stack"
        exit 1
    fi
}
trap on_exit EXIT

usage()
{
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
}

log()
{
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [${STACK:-up-update}] $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE" 2>/dev/null || true
}

die()
{
    log "ERREUR : $*" >&2  # stdout peut être capturée : stack="$(stack_json)"
    exit 1
}

confirm()
{
    local answer

    (( ASSUME_YES )) && return 0
    read -r -p "$1 [o/N] " answer
    [[ "$answer" =~ ^[oOyY] ]]
}

# ---------------------------------------------------------------- Portainer API

load_config()
{
    [[ -f "$CONF_FILE" ]] || die "configuration absente : $CONF_FILE (voir l'en-tête du script)"
    if [[ "$(stat -c '%a' "$CONF_FILE" 2>/dev/null || echo 600)" != "600" ]]; then
        die "$CONF_FILE doit avoir les droits 600"
    fi
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    : "${PORTAINER_URL:=https://127.0.0.1:9443}"
    [[ -n "${PORTAINER_API_KEY:-}" ]] || die "PORTAINER_API_KEY absent de $CONF_FILE"
}

api()
{
    local method="$1" path="$2"
    shift 2
    curl --fail --silent --show-error --insecure --noproxy '*' \
        --header "X-API-Key: ${PORTAINER_API_KEY}" \
        --request "$method" "$@" \
        "${PORTAINER_URL%/}/api${path}"
}

# Cluster Swarm de ce serveur (vide hors Swarm).
local_swarm_id()
{
    docker info --format '{{.Swarm.Cluster.ID}}' 2>/dev/null || true
}

# Garde les stacks (JSON de /stacks, $1) de ce serveur. Un Portainer séparé gère souvent plusieurs environnements, chacun
# avec ses stacks up-agent, traefik… de même nom. Stack Swarm : même cluster. Stack compose (sans cluster) : son
# environnement doit être ce serveur (même moteur Docker ou même cluster) ; injoignable ou supprimé, il ne compte pas.
local_stacks()
{
    local swarm engine id info ids='[]'
    swarm="$(docker info --format '{{.Swarm.Cluster.ID}}' 2>/dev/null || true)"
    engine="$(docker info --format '{{.ID}}' 2>/dev/null || true)"
    for id in $(jq -r '[.[] | select((.SwarmId // "") == "") | .EndpointId] | unique | .[]' <<< "$1"); do
        info="$(api GET "/endpoints/${id}/docker/info" --max-time 10 2>/dev/null)" || continue
        if jq -e --arg swarm "$swarm" --arg engine "$engine" \
            '($engine != "" and .ID == $engine) or ($swarm != "" and .Swarm.Cluster.ID == $swarm)' <<< "$info" > /dev/null 2>&1; then
            ids="$(jq -c --argjson id "$id" '. + [$id]' <<< "$ids")"
        fi
    done
    jq -c --arg swarm "$swarm" --argjson ids "$ids" \
        '[.[] | select(if (.SwarmId // "") == "" then (.EndpointId | IN($ids[])) else .SwarmId == $swarm end)]' <<< "$1"
}

stack_json()
{
    local swarm found count
    swarm="$(local_swarm_id)"
    found="$(api GET /stacks | jq -c --arg name "$STACK" 'map(select(.Name == $name))')" \
        && found="$(local_stacks "$found")" \
        || die "liste des stacks illisible (Portainer)"
    count="$(jq 'length' <<< "$found")"
    (( count > 0 )) || die "stack '$STACK' introuvable dans Portainer${swarm:+ pour ce cluster Swarm (${swarm})}"
    (( count == 1 )) || die "${count} stacks '$STACK' pour ce serveur dans Portainer : impossible de choisir, rien n'est fait"
    jq '.[0]' <<< "$found"
}

stack_env_value()
{
    jq -r --arg name "$2" '(.Env // [])[] | select(.name == $name) | .value' <<< "$1"
}

stack_file_content()
{
    local content
    content="$(api GET "/stacks/$(jq -r '.Id' <<< "$1")/file" | jq -r '.StackFileContent')"
    [[ -n "$content" && "$content" != "null" ]] || die "impossible de lire le fichier de la stack"
    printf '%s\n' "$content"
}

# Images du fichier de stack $3 qui suivent PRODUCT_VERSION, résolues pour la version $2 (une par ligne).
# Les variables ${NOM} et ${NOM:-défaut} sont remplacées par les valeurs de la stack $1.
target_images()
{
    local stack="$1" version="$2" file="$3" image name value

    while read -r image; do
        [[ -n "$image" ]] || continue
        image="${image//\$\{PRODUCT_VERSION\}/$version}"
        while [[ "$image" =~ \$\{([A-Za-z_][A-Za-z0-9_]*)(:-([^}]*))?\} ]]; do
            name="${BASH_REMATCH[1]}"
            value="$(stack_env_value "$stack" "$name")"
            [[ -n "$value" ]] || value="${BASH_REMATCH[3]}"
            image="${image/"${BASH_REMATCH[0]}"/$value}"
        done
        echo "$image"
    done < <(printf '%s\n' "$file" \
        | sed -n "s/^[[:space:]]*image:[[:space:]]*[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}[[:space:]]*\$/\1/p" \
        | grep -F '${PRODUCT_VERSION}' | sort -u || true)
}

# Télécharge par Portainer (qui fournit les identifiants du registre) les images de la version $2,
# d'après le fichier de stack $3. S'arrête avant toute modification si l'une d'elles n'existe pas
# ou n'est pas accessible.
pull_images()
{
    local stack="$1" version="$2" file="$3" images

    images="$(target_images "$stack" "$version" "$file")"
    [[ -n "$images" ]] || { log "Aucune image ne dépend de PRODUCT_VERSION : vérification ignorée"; return 0; }
    pull_image_list "$stack" "$version" "$images"
}

# Télécharge les images $3 (une par ligne) de la version $2, dans l'environnement Portainer de la stack $1.
pull_image_list()
{
    local stack="$1" version="$2" images="$3" endpoint_id registries image repo tag host registry_id code body reason
    local auth=()

    endpoint_id="$(jq -r '.EndpointId' <<< "$stack")"
    registries="$(api GET /registries 2>/dev/null || echo '[]')"

    body="$(mktemp)"
    while read -r image; do
        repo="${image%:*}"; tag="${image##*:}"
        host="${repo%%/*}"
        registry_id="$(jq -r --arg h "$host" \
            '[.[] | select((.URL // "" | sub("^https?://"; "") | sub("/.*$"; "")) == $h)] | first | .Id // empty' \
            <<< "$registries")"
        auth=()
        if [[ -n "$registry_id" ]]; then
            auth=(--header "X-Registry-Auth: $(printf '{"registryId":%s}' "$registry_id" | base64 | tr -d '\n')")
        fi
        log "Téléchargement de ${image} ..."
        code="$(curl --silent --insecure --noproxy '*' --max-time 1800 \
            --header "X-API-Key: ${PORTAINER_API_KEY}" ${auth[@]+"${auth[@]}"} \
            --request POST --output "$body" --write-out '%{http_code}' \
            "${PORTAINER_URL%/}/api/endpoints/${endpoint_id}/docker/images/create?fromImage=${repo}&tag=${tag}" || true)"
        reason="$(jq -r 'select(.error? // .message?) | (.error // .message)' "$body" 2>/dev/null | tail -n 1 || true)"
        if [[ "$code" != "200" || -n "$reason" ]]; then
            rm -f "$body"
            die "image ${image} indisponible (HTTP ${code:-?}${reason:+ : ${reason}}). Vérifier le numéro de version ${version} : la stack n'a pas été modifiée."
        fi
    done <<< "$images"
    rm -f "$body"
    log "Images de la version ${version} disponibles"
}

# Redéploie la stack $1 avec la version $2 et le fichier de stack $3. $4 : variable de la stack qui porte la version
# (défaut PRODUCT_VERSION) ; « - » si la version est écrite dans le fichier (variables inchangées).
update_stack_version()
{
    local stack="$1" new_version="$2" stack_file="$3" variable="${4:-PRODUCT_VERSION}"
    local stack_id endpoint_id payload

    stack_id="$(jq -r '.Id' <<< "$stack")"
    endpoint_id="$(jq -r '.EndpointId' <<< "$stack")"

    payload="$(jq -n \
        --arg file "$stack_file" \
        --arg version "$new_version" \
        --arg variable "$variable" \
        --argjson env "$(jq '.Env // []' <<< "$stack")" \
        '{
            stackFileContent: $file,
            env: ( if $variable == "-" then $env
                   elif any($env[]; .name == $variable)
                   then [ $env[] | if .name == $variable then .value = $version else . end ]
                   else $env + [ { name: $variable, value: $version } ] end ),
            prune: false,
            pullImage: true
        }')"

    api PUT "/stacks/${stack_id}?endpointId=${endpoint_id}" \
        --header 'Content-Type: application/json' \
        --data "$payload" > /dev/null
}

# ---------------------------------------------------------------- Fichier de stack

# $1 >= $2 (numéros de version)
version_ge()
{
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$2" ]]
}

# Bascule memcached de Hotspot Manager : image memcached 1.4.x de Docker Hub (Debian 9, obsolète,
# avec ou sans préfixe de miroir) → image Adipsys hm-memcached versionnée avec le produit,
# et désactivation de l'UDP (-U 0). Fichier de stack sur l'entrée standard, résultat sur la sortie.
# Une stack déjà basculée ou sans memcached ressort inchangée.
migrate_stack_file()
{
    sed -E \
        -e "s#^([[:space:]]*image:[[:space:]]*)[\"']?([^\"'[:space:]]*/)?(library/)?memcached:1\.4\.[0-9]+[\"']?[[:space:]]*\$#\1\${PRODUCT_SOURCE}/hm-memcached:\${PRODUCT_VERSION}#" \
        -e "s#^([[:space:]]*command:[[:space:]]*)\"memcached -p 11212\"[[:space:]]*\$#\1\"memcached -p 11212 -U 0\"#"
}

# Fichier de stack à déployer pour la version $3, à partir du fichier actuel $2 de la stack $1.
# Les modifications sont journalisées ; un cas non reconnu est signalé sans être modifié.
target_stack_file()
{
    local stack="$1" file="$2" version="$3" migrated

    if ! version_ge "$version" "$HM_MEMCACHED_MIN_VERSION"; then
        printf '%s\n' "$file"
        return 0
    fi
    migrated="$(migrate_stack_file <<< "$file")"
    if [[ "$migrated" != "$file" ]]; then
        if [[ -z "$(stack_env_value "$stack" PRODUCT_SOURCE)" ]]; then
            log "Avertissement : variable PRODUCT_SOURCE absente de la stack, memcached n'est pas basculé sur hm-memcached" >&2
            migrated="$file"
        else
            log "Fichier de la stack : memcached basculé sur l'image Adipsys hm-memcached" >&2
            diff <(printf '%s\n' "$file") <(printf '%s\n' "$migrated") | grep '^[<>]' | sed 's/^/    /' >&2 || true
        fi
    fi
    if grep -qE '^[[:space:]]*image:.*[^-_[:alnum:]]memcached:' <<< "$migrated"; then
        log "Avertissement : image memcached de Docker Hub non reconnue dans la stack, à basculer à la main sur hm-memcached" >&2
    fi
    printf '%s\n' "$migrated"
}

# ---------------------------------------------------------------- Docker

stack_services()
{
    docker stack services "$STACK" --format '{{.Name}}' 2>/dev/null | sort
}

db_container()
{
    docker ps --filter "label=com.docker.stack.namespace=${STACK}" --format '{{.Names}}' \
        | grep -E "$DB_SERVICE_PATTERN" | head -n 1 || true
}

data_volumes()
{
    docker volume ls --filter "label=com.docker.stack.namespace=${STACK}" --format '{{.Name}}' \
        | grep -vE "$VOLUME_EXCLUDE" || true
}

# Logs d'un service depuis $2 (epoch), toutes instances confondues (y compris celles remplacées).
service_logs()
{
    docker service logs --since "$2" --no-trunc --timestamps "$1" 2>&1 || true
}

# Message affiché par l'entrypoint d'un service quand son démarrage (migration comprise) est terminé.
ready_marker()
{
    case "$1" in
        hm-web) echo 'Admin interface is reachable' ;;
    esac
}

# Services dont le message de fin d'entrypoint n'est pas encore apparu depuis $1 (epoch).
pending_markers()
{
    local since="$1" service short marker

    for service in $(stack_services); do
        short="${service#"${STACK}_"}"
        marker="$(ready_marker "$short")"
        [[ -n "$marker" ]] || continue
        service_logs "$service" "$since" | grep -qF "$marker" || echo "$short"
    done
}

# Copie les logs de chaque service depuis $1 (epoch) dans $2/logs/ et les analyse.
# Retourne 1 si un problème est trouvé (lignes affichées et journalisées).
check_logs()
{
    local since="$1" dir="$2" service short file lines found=0

    mkdir -p "${dir}/logs"
    for service in $(stack_services); do
        short="${service#"${STACK}_"}"
        file="${dir}/logs/${short}.log"
        service_logs "$service" "$since" > "$file"

        if grep -qF 'There IS a database update to install' "$file" \
            && ! grep -qF 'DB has been updated' "$file"; then
            log "Logs ${short} : migration de base commencée mais pas terminée"
            found=1
        fi

        lines="$(grep -iE "$LOG_ERROR_PATTERN" "$file" | { if [[ -n "$LOG_IGNORE_PATTERN" ]]; then grep -viE "$LOG_IGNORE_PATTERN"; else cat; fi; } || true)"
        if [[ -n "$lines" ]]; then
            log "Logs ${short} : $(wc -l <<< "$lines") ligne(s) d'erreur, dont :"
            head -n 10 <<< "$lines" | sed 's/^/    /' | tee -a "$LOG_FILE"
            found=1
        fi
    done
    log "Logs des services depuis la mise à jour : ${dir}/logs/"
    (( found == 0 ))
}

# Affiche "ok", "wait" ou "fail:<raison>" pour l'ensemble des services de la stack.
# $1 : début de la mise à jour (epoch). Les états Swarm plus anciens sont ignorés ;
# sans $1 (vérification préalable), seul un état bloquant (en cours, en pause) est pris en compte.
stack_state()
{
    local since="${1:-}" service mode desired status state started running

    for service in $(stack_services); do
        mode="$(docker service inspect -f '{{if .Spec.Mode.Replicated}}{{.Spec.Mode.Replicated.Replicas}}{{else}}global{{end}}' "$service")"
        status="$(docker service inspect -f '{{if .UpdateStatus}}{{.UpdateStatus.State}}|{{if .UpdateStatus.StartedAt}}{{.UpdateStatus.StartedAt.Unix}}{{end}}{{end}}' "$service")"
        state="${status%%|*}"
        started="${status#*|}"
        if [[ -n "$since" ]]; then
            if [[ -z "$started" ]] || (( started < since )); then
                state=""
            fi
            case "$state" in
                paused|rollback_started|rollback_paused|rollback_completed)
                    echo "fail:${service} (mise à jour Swarm : ${state})"; return ;;
                updating)
                    echo "wait"; return ;;
            esac
        else
            case "$state" in
                updating|paused|rollback_started|rollback_paused)
                    echo "fail:${service} (mise à jour Swarm : ${state})"; return ;;
            esac
        fi
        running="$(docker service ps "$service" --filter desired-state=running --format '{{.CurrentState}}' | grep -c '^Running' || true)"
        if [[ "$mode" == "global" ]]; then
            desired=1
        else
            desired="$mode"
        fi
        if (( running < desired )); then
            echo "wait"; return
        fi
    done
    echo "ok"
}

# Nom d'hôte de l'interface d'administration, déduit des variables de la stack.
admin_host()
{
    local stack="$1" hm_name hm_suffix studio dnsp

    hm_name="$(stack_env_value "$stack" HM_SERVER_NAME)"
    hm_suffix="$(stack_env_value "$stack" HM_URL_SUFFIX)"
    studio="$(stack_env_value "$stack" STUDIO_NAME)"
    dnsp="$(stack_env_value "$stack" SERVER_NAME)"

    if [[ -n "$hm_name" && -n "$hm_suffix" ]]; then
        echo "${hm_name}-admin.${hm_suffix}"
    elif [[ -n "$studio" ]]; then
        echo "$studio"
    elif [[ -n "$dnsp" ]]; then
        echo "$dnsp"
    fi
}

http_code()
{
    curl --silent --insecure --noproxy '*' --output /dev/null --max-time 10 --write-out '%{http_code}' \
        --resolve "$1:443:127.0.0.1" "https://$1/" || true
}

wait_for_stack()
{
    local stack="$1" new_version="$2" since="$3"
    local deadline state host code="" waiting=""

    deadline=$(( $(date +%s) + TIMEOUT ))
    host=""
    (( HTTP_CHECK )) && host="$(admin_host "$stack")"
    if (( HTTP_CHECK )) && [[ -z "$host" ]]; then
        log "Nom d'hôte d'administration inconnu : test de la page de connexion ignoré"
    fi

    sleep "$POLL"
    while (( $(date +%s) < deadline )); do
        state="$(stack_state "$since")"
        case "$state" in
            fail:*) log "Échec : ${state#fail:}"; return 1 ;;
            ok)
                waiting="$(pending_markers "$since" | paste -sd, -)"
                if [[ -n "$waiting" ]]; then
                    sleep "$POLL"; continue
                fi
                if [[ -z "$host" ]]; then
                    return 0
                fi
                code="$(http_code "$host")"
                if [[ "$code" =~ ^[23] ]]; then
                    log "Page de connexion https://${host}/ : HTTP ${code}"
                    return 0
                fi
                ;;
        esac
        sleep "$POLL"
    done
    log "Délai dépassé (${TIMEOUT}s). Dernier état : ${state:-?}${waiting:+, démarrage non terminé (logs) : ${waiting}}${host:+, page de connexion HTTP ${code:-?}}"
    return 1
}

# ---------------------------------------------------------------- Sauvegarde / restauration

# Vrai si le fichier de stack $1 ne déclare aucune base (ni service ni image de base) : stack up-agent, par exemple.
# Sa mise à jour se passe alors de sauvegarde de base ; les volumes restent sauvegardés.
stack_without_db()
{
    ! grep -qiE '^[[:space:]]*(image:.*(db|mysql|mariadb)|[-_[:alnum:]]*db[-_[:alnum:]]*:[[:space:]]*$)' <<< "$1"
}

backup()
{
    local dir="$1" without_db="${2:-0}" db volume mountpoint reason

    mkdir -p "$dir"

    if (( without_db )); then
        log "Pas de base dans la stack : sauvegarde de la base sans objet"
    else
        db="$(db_container)"
        [[ -n "$db" ]] || die "aucun conteneur de base de la stack sur ce serveur (en HA, lancer sur le nœud principal)"

        log "Sauvegarde de la base (${db}) ..."
        # Les images MariaDB récentes (hm-ha-db 3.42.0) n'ont plus mysqldump, seulement mariadb-dump.
        if ! docker exec "$db" sh -c 'exec "$(command -v mariadb-dump || command -v mysqldump || echo mysqldump)" -u root --password="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}" --all-databases --single-transaction --routines --events' \
            2> "${dir}/database.err" | gzip -6 > "${dir}/database.sql.gz"; then
            reason="$(grep -v 'Using a password' "${dir}/database.err" | tail -n 3 | paste -sd' ' - | cut -c1-300 || true)"
            rm -f "${dir}/database.sql.gz"
            die "sauvegarde de la base impossible : ${reason:-raison inconnue}. La stack n'a pas été modifiée."
        fi
        rm -f "${dir}/database.err"
        gzip -t "${dir}/database.sql.gz"
        [[ $(gzip -dc "${dir}/database.sql.gz" | head -c 4096 | wc -c) -gt 0 ]] || die "sauvegarde de la base vide"
        log "Base sauvegardée : $(du -h "${dir}/database.sql.gz" | cut -f1)"
    fi

    for volume in $(data_volumes); do
        mountpoint="$(docker volume inspect -f '{{.Mountpoint}}' "$volume")"
        log "Sauvegarde du volume ${volume} ..."
        tar -czf "${dir}/volume-${volume}.tar.gz" -C "$mountpoint" . \
            || die "sauvegarde du volume ${volume} impossible. La stack n'a pas été modifiée."
    done
}

restore()
{
    local dir="$1" db archive volume mountpoint

    if [[ -e "${dir}/database.sql.gz" ]]; then
        db="$(db_container)"
        [[ -n "$db" ]] || die "aucun conteneur de base de la stack sur ce serveur"

        log "Restauration de la base dans ${db} ..."
        gzip -dc "${dir}/database.sql.gz" \
            | docker exec -i "$db" sh -c 'exec "$(command -v mariadb || command -v mysql || echo mysql)" -u root --password="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}"'
    else
        log "Pas de sauvegarde de base (stack sans base) : base non restaurée"
    fi

    for archive in "$dir"/volume-*.tar.gz; do
        [[ -e "$archive" ]] || continue
        volume="$(basename "$archive" .tar.gz)"
        volume="${volume#volume-}"
        mountpoint="$(docker volume inspect -f '{{.Mountpoint}}' "$volume")"
        log "Restauration du volume ${volume} ..."
        find "$mountpoint" -mindepth 1 -delete
        tar -xzf "$archive" -C "$mountpoint"
    done
}

purge_old_backups()
{
    local old

    ls -1dt "${BACKUP_ROOT}/${STACK}-"*/ 2>/dev/null | tail -n +"$(( RETENTION + 1 ))" | while read -r old; do
        rm -rf "$old"
        log "Ancienne sauvegarde supprimée : ${old}"
    done
}

# ---------------------------------------------------------------- Actions

do_list()
{
    local stacks mine others
    load_config
    stacks="$(api GET /stacks)"
    mine="$(local_stacks "$stacks")"
    jq -r '.[] | [.Name, ((.Env // [])[] | select(.name == "PRODUCT_VERSION") | .value) // "-"] | @tsv' <<< "$mine" \
        | sort | awk -F'\t' '{ printf "%-30s %s\n", $1, $2 }'
    others="$(( $(jq 'length' <<< "$stacks") - $(jq 'length' <<< "$mine") ))"
    if (( others > 0 )); then
        echo "(${others} stack(s) d'autres environnements de ce Portainer non listées)"
    fi
}

do_update()
{
    local stack current dir state free needed since file new_file

    load_config
    stack="$(stack_json)"
    file="$(stack_file_content "$stack")"
    if traefik_file "$file"; then
        TIMEOUT="${TIMEOUT:-300}"
        do_update_traefik "$stack" "$file"
        return
    fi
    TIMEOUT="${TIMEOUT:-900}"
    current="$(stack_env_value "$stack" PRODUCT_VERSION)"
    [[ -n "$current" ]] || die "la stack n'a pas de variable PRODUCT_VERSION"
    [[ "$current" != "$VERSION" ]] || die "la stack est déjà en version ${VERSION}"
    # Pas de descente de version : la base, déjà migrée, ne fonctionne pas avec une version plus ancienne.
    # Revenir à une version précédente passe par la restauration d'une sauvegarde (support Adipsys).
    if [[ "$(printf '%s\n%s\n' "$current" "$VERSION" | sort -V | head -n 1)" == "$VERSION" ]]; then
        die "la version ${VERSION} est antérieure à la version installée ${current} : descente de version interdite. Pour revenir à une version précédente, contacter le support Adipsys (support@adipsys.com)."
    fi

    state="$(stack_state)"
    [[ "$state" == "ok" ]] || die "la stack n'est pas saine avant la mise à jour (${state}) : corriger d'abord"

    mkdir -p "$BACKUP_ROOT"
    free="$(df -Pk "$BACKUP_ROOT" | awk 'NR==2 {print $4}')"
    needed=1048576   # 1 Go minimum
    (( free > needed )) || die "moins de 1 Go libre dans ${BACKUP_ROOT}"

    new_file="$(target_stack_file "$stack" "$file" "$VERSION")"

    if (( IMAGE_CHECK )); then
        pull_images "$stack" "$VERSION" "$new_file"
    fi

    log "Mise à jour ${current} → ${VERSION}"
    echo
    echo "  Stack     : ${STACK}"
    echo "  Version   : ${current} → ${VERSION}"
    echo "  Sauvegarde: ${BACKUP_ROOT}/${STACK}-${current}-<date>/"
    if [[ "$new_file" != "$file" ]]; then
        echo "  memcached : image Docker Hub (Debian 9) → hm-memcached:${VERSION} (image Adipsys)"
    fi
    echo "  Les migrations de base ne sont pas réversibles. Un snapshot de la VM est recommandé."
    echo
    confirm "Lancer la mise à jour ?" || die "annulé"

    dir="${BACKUP_ROOT}/${STACK}-${current}-$(date +%Y%m%d-%H%M%S)"
    if stack_without_db "$file"; then backup "$dir" 1; else backup "$dir"; fi
    jq '{Id, Name, EndpointId, Env}' <<< "$stack" > "${dir}/stack.json"
    printf '%s\n' "$file" > "${dir}/stack-file.yml"
    printf 'STACK=%s\nFROM_VERSION=%s\nTO_VERSION=%s\nDATE=%s\n' \
        "$STACK" "$current" "$VERSION" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "${dir}/update.env"
    log "Sauvegarde terminée : ${dir}"

    log "Mise à jour de la stack par l'API Portainer ..."
    ENGAGED=1
    since="$(date +%s)"
    update_stack_version "$stack" "$VERSION" "$new_file"

    if wait_for_stack "$stack" "$VERSION" "$since"; then
        if check_logs "$since" "$dir"; then
            log "Mise à jour réussie : ${STACK} en version ${VERSION}"
            purge_old_backups
            return 0
        fi
        log "Mise à jour terminée en version ${VERSION}, mais avec des erreurs dans les logs."
        contact_support "$dir"
        exit 3
    fi

    check_logs "$since" "$dir" || true
    log "La mise à jour n'a pas abouti. État des services :"
    docker stack ps "$STACK" --no-trunc --filter desired-state=running 2>&1 | tee -a "$LOG_FILE" || true
    contact_support "$dir"
    exit 2
}

# ---------------------------------------------------------------- Traefik

readonly TRAEFIK_IMAGE_RE='^[[:space:]]*image:[[:space:]]*["'"'"']?([^"'"'"'[:space:]]*/)?traefik:([^"'"'"'[:space:]]+)["'"'"']?[[:space:]]*(#.*)?$'

# Vrai si le fichier de stack $1 ne contient qu'une image, et que c'est Traefik.
traefik_file()
{
    [[ "$(grep -cE '^[[:space:]]*image:' <<< "$1")" == "1" ]] && grep -qE "$TRAEFIK_IMAGE_RE" <<< "$1"
}

# Variable de la stack qui porte la version (« image: traefik:${TRAEFIK_VERSION:-v3.8.0} »), ou « - ».
traefik_variable()
{
    local tag
    tag="$(sed -nE "s~${TRAEFIK_IMAGE_RE}~\\2~p" <<< "$1")"
    if [[ "$tag" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)(:?-[^}]*)?\}$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "-"
    fi
}

# Fichier de stack $1 avec la version exacte $2 (« v3.8.3 ») ; inchangé si la version vient d'une variable.
traefik_target_file()
{
    if [[ "$(traefik_variable "$1")" != "-" ]]; then
        printf '%s\n' "$1"
    else
        sed -E "/${TRAEFIK_IMAGE_RE//\//\\/}/ s~traefik:[^\"'[:space:]]+~traefik:$2~" <<< "$1"
    fi
}

# Version réelle de Traefik (sans « v ») : label de l'image en service, sinon son tag s'il est exact ; vide si inconnue.
traefik_version()
{
    local service image version
    service="$(stack_services | head -n 1)"
    [[ -n "$service" ]] || return 0
    image="$(docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$service")"
    version="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image" 2>/dev/null || true)"
    [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { version="${image%%@*}"; version="${version##*:}"; }
    [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "${version#v}"
    return 0
}

# Nombre de tâches en cours de la stack, tous nœuds confondus (Traefik tourne en général sur chaque manager).
traefik_running()
{
    local service total=0 count
    for service in $(stack_services); do
        count="$(docker service ps "$service" --filter desired-state=running --format '{{.CurrentState}}' | grep -c '^Running' || true)"
        total=$(( total + count ))
    done
    echo "$total"
}

# Sites publiés par Traefik qui répondent sur ce serveur : « nom code » par ligne (30 au plus). Le nom inconnu
# « up-update.invalid », auquel Traefik répond 404, sert de témoin même si aucun site ne répond.
traefik_sites()
{
    local host code
    code="$(http_code up-update.invalid)"
    [[ "$code" == "404" ]] && echo "up-update.invalid 404"
    while read -r host; do
        [[ -n "$host" ]] || continue
        code="$(http_code "$host")"
        if [[ "$code" =~ ^([23]..|401|403)$ ]]; then echo "$host $code"; fi
    done < <(docker service ls -q | while read -r id; do
                 docker service inspect -f '{{json .Spec.Labels}}' "$id" 2>/dev/null || true
             done | jq -r 'to_entries[]? | select(.key | test("^traefik\\.http\\.routers\\..*\\.rule$")) | .value' \
                  | grep -oE 'Host\([^)]*\)' | grep -oE '`[^`]+`' | tr -d '`' | sort -u | head -n 30 || true)
    return 0
}

# Attend que Traefik soit à jour (début $1), que $2 tâches tournent et que les sites $3 répondent comme avant.
wait_for_traefik()
{
    local since="$1" expected="$2" sites="$3" deadline state="" host before code bad=""

    deadline=$(( $(date +%s) + TIMEOUT ))
    sleep "$POLL"
    while (( $(date +%s) < deadline )); do
        state="$(stack_state "$since")"
        [[ "$state" != fail:* ]] || { log "Échec : ${state#fail:}"; return 1; }
        if [[ "$state" == "ok" ]] && (( $(traefik_running) >= expected )); then
            bad=""
            while read -r host before; do
                [[ -n "$host" ]] || continue
                code="$(http_code "$host")"
                [[ "$code" == "$before" || ( "$before" != "404" && "$code" =~ ^[23] ) ]] || bad+="${bad:+, }${host} (${before} → ${code})"
            done <<< "$sites"
            [[ -n "$bad" ]] || return 0
        fi
        sleep "$POLL"
    done
    log "Délai dépassé (${TIMEOUT}s). Dernier état : ${state:-?}${bad:+, sites qui ne répondent plus comme avant : ${bad}}"
    return 1
}

do_update_traefik()
{
    local stack="$1" file="$2" current state variable new_file image expected sites dir since free count

    VERSION="${VERSION#v}"
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version de Traefik exacte attendue (exemple : 3.8.3)"
    current="$(traefik_version)"
    [[ -n "$current" ]] || die "version actuelle de Traefik inconnue : rien n'est fait"
    [[ "$current" != "$VERSION" ]] || die "Traefik est déjà en version ${VERSION}"
    version_ge "$VERSION" "$current" || die "la version ${VERSION} est antérieure à la version installée ${current} : descente de version interdite"
    [[ "${VERSION%%.*}" == "${current%%.*}" ]] \
        || die "passage de Traefik ${current} à ${VERSION} : changement de version majeure, migration à préparer à la main"

    state="$(stack_state)"
    [[ "$state" == "ok" ]] || die "Traefik n'est pas sain avant la mise à jour (${state}) : corriger d'abord"
    mkdir -p "$BACKUP_ROOT"
    free="$(df -Pk "$BACKUP_ROOT" | awk 'NR==2 {print $4}')"
    (( free > 1048576 )) || die "moins de 1 Go libre dans ${BACKUP_ROOT}"

    variable="$(traefik_variable "$file")"
    new_file="$(traefik_target_file "$file" "v${VERSION}")"
    if (( IMAGE_CHECK )); then
        image="$(sed -nE "s~${TRAEFIK_IMAGE_RE}~\\1~p" <<< "$file")traefik:v${VERSION}"
        pull_image_list "$stack" "$VERSION" "$image"
    fi
    expected="$(traefik_running)"
    sites=""
    (( HTTP_CHECK )) && sites="$(traefik_sites)"
    count="$(grep -c . <<< "$sites" || true)"

    log "Mise à jour de Traefik ${current} → ${VERSION} (${expected} instance(s), ${count} réponse(s) à contrôler)"
    echo "  Tous les sites publiés par ce Traefik sont coupés quelques secondes."
    confirm "Lancer la mise à jour ?" || die "annulé"

    dir="${BACKUP_ROOT}/${STACK}-${current}-$(date +%Y%m%d-%H%M%S)"
    backup "$dir" 1
    jq '{Id, Name, EndpointId, Env}' <<< "$stack" > "${dir}/stack.json"
    printf '%s\n' "$file" > "${dir}/stack-file.yml"
    printf '%s\n' "$sites" > "${dir}/sites.txt"
    printf 'STACK=%s\nFROM_VERSION=%s\nTO_VERSION=%s\nDATE=%s\n' \
        "$STACK" "$current" "$VERSION" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "${dir}/update.env"
    log "Sauvegarde terminée : ${dir}"

    ENGAGED=1
    since="$(date +%s)"
    if update_stack_version "$stack" "v${VERSION}" "$new_file" "$variable" && wait_for_traefik "$since" "$expected" "$sites"; then
        if check_logs "$since" "$dir"; then
            log "Mise à jour réussie : ${STACK} en version ${VERSION}"
            purge_old_backups
            return 0
        fi
        log "Mise à jour terminée en version ${VERSION}, mais avec des erreurs dans les logs (${dir}/logs/)."
        exit 3
    fi

    check_logs "$since" "$dir" || true
    log "La mise à jour n'a pas abouti : retour à Traefik ${current} ..."
    since="$(date +%s)"
    # Version exacte, même si l'ancien fichier avait un tag flottant : « latest » ramènerait une autre version.
    if update_stack_version "$stack" "v${current}" "$(traefik_target_file "$file" "v${current}")" "$variable" \
        && wait_for_traefik "$since" "$expected" "$sites"; then
        log "Retour arrière terminé : Traefik ${current} de nouveau en service. Contacter le support Adipsys : support@adipsys.com (${dir})"
        exit 4
    fi
    log "ERREUR : Traefik ne répond pas comme avant, même en version ${current} : intervention immédiate du support Adipsys (support@adipsys.com, ${dir})"
    docker stack ps "$STACK" --no-trunc 2>&1 | head -n 20 | tee -a "$LOG_FILE" || true
    exit 2
}

# Le retour arrière efface les données écrites depuis la mise à jour : il est décidé avec le support.
contact_support()
{
    local dir="$1"

    log "Contacter le support Adipsys : support@adipsys.com (sauvegarde et logs : ${dir})"
    echo
    echo "  Ne tentez pas de revenir à l'ancienne version vous-même : cela efface des données."
    echo "  Écrivez à support@adipsys.com en indiquant :"
    echo "    - le produit et les versions : ${STACK}, ${current:-?} → ${VERSION:-?}"
    echo "    - le journal : ${LOG_FILE}"
    echo "    - le dossier de sauvegarde et de logs : ${dir}"
    echo "  La sauvegarde d'avant la mise à jour y est conservée."
}

do_rollback()
{
    TIMEOUT="${TIMEOUT:-900}"
    local stack from_version service replicas since entry file
    local saved_replicas=()

    load_config
    [[ -f "${ROLLBACK_DIR}/update.env" && -f "${ROLLBACK_DIR}/database.sql.gz" ]] \
        || die "${ROLLBACK_DIR} n'est pas une sauvegarde up-update valide"
    from_version="$(sed -n 's/^FROM_VERSION=//p' "${ROLLBACK_DIR}/update.env")"
    [[ "$(sed -n 's/^STACK=//p' "${ROLLBACK_DIR}/update.env")" == "$STACK" ]] \
        || die "cette sauvegarde n'appartient pas à la stack ${STACK}"
    stack="$(stack_json)"

    echo
    echo "  Stack   : ${STACK}"
    echo "  Retour  : version ${from_version}"
    echo "  Source  : ${ROLLBACK_DIR}"
    echo "  ATTENTION : les données écrites depuis la sauvegarde seront PERDUES."
    echo
    confirm "Restaurer la sauvegarde ?" || die "annulé"

    ENGAGED=1
    log "Arrêt des services applicatifs ..."
    for service in $(stack_services); do
        [[ "$service" =~ _(hm-db-seed|hm-db|dnsp-db|studio-db)$ ]] && continue
        replicas="$(docker service inspect -f '{{if .Spec.Mode.Replicated}}{{.Spec.Mode.Replicated.Replicas}}{{end}}' "$service")"
        [[ -n "$replicas" ]] || continue
        saved_replicas+=("${service}=${replicas}")
        docker service scale --detach "${service}=0" > /dev/null
    done
    sleep "$POLL"

    restore "$ROLLBACK_DIR"

    # Fichier de stack d'avant la mise à jour (sauvegardes récentes) ; sinon le fichier actuel.
    if [[ -f "${ROLLBACK_DIR}/stack-file.yml" ]]; then
        file="$(cat "${ROLLBACK_DIR}/stack-file.yml")"
        log "Fichier de la stack d'avant la mise à jour remis en place"
    else
        file="$(stack_file_content "$stack")"
    fi

    log "Retour à la version ${from_version} par l'API Portainer ..."
    since="$(date +%s)"
    update_stack_version "$stack" "$from_version" "$file"

    # Remet le nombre de réplicas d'origine aux services restés à 0 après le redéploiement.
    for entry in ${saved_replicas[@]+"${saved_replicas[@]}"}; do
        service="${entry%=*}"
        replicas="$(docker service inspect -f '{{.Spec.Mode.Replicated.Replicas}}' "$service" 2>/dev/null || echo "")"
        if [[ "$replicas" == "0" ]]; then
            docker service scale --detach "$entry" > /dev/null
        fi
    done

    if wait_for_stack "$stack" "$from_version" "$since"; then
        log "Retour arrière terminé : ${STACK} en version ${from_version}"
        return 0
    fi
    die "la stack ne redémarre pas correctement après le retour arrière : intervention manuelle nécessaire"
}

# ---------------------------------------------------------------- Main

# Met à jour le dépôt des outils puis relance la nouvelle version du script, avec les mêmes arguments.
self_update()
{
    local repo before after

    [[ -z "${UP_UPDATE_UPDATED:-}" && -z "${UP_UPDATE_NO_SELF_UPDATE:-}" ]] || return 0
    command -v git > /dev/null || return 0
    repo="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
    [[ -d "${repo}/.git" ]] || return 0

    before="$(git -C "$repo" rev-parse HEAD)"
    if ! git -C "$repo" pull --ff-only --quiet 2>> "$LOG_FILE"; then
        log "Avertissement : mise à jour des outils impossible (accès GitHub ou modifications locales), version locale ${before:0:7} utilisée"
        return 0
    fi
    after="$(git -C "$repo" rev-parse HEAD)"
    if [[ "$before" != "$after" ]]; then
        log "Outils mis à jour : ${before:0:7} → ${after:0:7}, relance"
        export UP_UPDATE_UPDATED=1
        exec bash "$(readlink -f "$0")" "$@"
    fi
}

self_update "$@"

while (( $# )); do
    case "$1" in
        -l) LIST=1 ;;
        -s) STACK="${2:-}"; shift ;;
        -v) VERSION="${2:-}"; shift ;;
        -t) TIMEOUT="${2:-}"; shift ;;
        -y) ASSUME_YES=1 ;;
        --no-http) HTTP_CHECK=0 ;;
        --no-image-check) IMAGE_CHECK=0 ;;
        --rollback) ROLLBACK_DIR="${2:-}"; shift ;;
        -h|--help) usage ;;
        *) echo "Option inconnue : $1"; usage ;;
    esac
    shift
done

for cmd in docker curl jq gzip tar; do
    command -v "$cmd" > /dev/null || { echo "Commande manquante : $cmd (apt update && apt install -y $cmd)"; exit 1; }
done

if (( LIST )); then
    do_list
    exit 0
fi

[[ -n "$STACK" ]] || usage
[[ "$TIMEOUT" =~ ^[0-9]*$ ]] || usage

exec 9> "$LOCK_FILE"
flock -n 9 || { echo "Une autre exécution de up-update est en cours."; exit 1; }

if [[ -n "$ROLLBACK_DIR" ]]; then
    do_rollback
elif [[ -n "$VERSION" ]]; then
    do_update
else
    usage
fi
