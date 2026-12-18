#!/bin/bash

USAGE="Usage: -v VOLUMENAME|all -t TARGETDIR [-d DAYSTOPURGE] [-x EXCLUDE_REGEX]
  With -v all, every local volume is archived except databases and logs: volumes
  whose name has a 'db', 'logs' or 'dashboard' part (name split on _ and -),
  and the volumes matching EXCLUDE_REGEX (grep -E) if given."

while getopts "v:t:d:x:" option; do
    case "${option}" in
	v)
	    VOLUMENAME=${OPTARG}
	    ;;
        t)
            TARGETDIR=${OPTARG}
            ;;
        d)
            DAYSTOPURGE=${OPTARG}
            ;;
        x)
            EXCLUDE=${OPTARG}
            ;;
        *)
            echo "Invalid parameter used !"
            echo "$USAGE"
            exit 1
            ;;
    esac
done

DATE=`date +%Y-%m-%d-%H-%M-%S`
LOG="/var/log/docker_backup.log"

if [ -z "$VOLUMENAME" ] ; then
        echo "Missing mandatory VOLUMENAME parameter !"
        echo "$USAGE"
	exit 1
fi

if [ -z "$TARGETDIR" ] ; then
        echo "Missing mandatory TARGETDIR parameter !"
        echo "$USAGE"
	exit 1
fi

if [ ! -d "$TARGETDIR" ]; then
        echo "Target directory $TARGETDIR missing"
        exit 1
fi

FAILED=0
error()
{
    echo "ERROR: $1" | tee -a $LOG >&2
    FAILED=1
}

# Volumes archived by "-v all": local volumes, without anonymous ones (64 hex characters),
# databases (dumped by docker-db-backup.sh) and logs.
list_volumes()
{
    docker volume ls -q --filter driver=local \
        | grep -v -E '^[0-9a-f]{64}$' \
        | grep -v -E '(^|[_-])(db|logs|dashboard)([_-]|$)' \
        | { if [ -n "$EXCLUDE" ]; then grep -v -E "$EXCLUDE"; else cat; fi; }
}

# Disk guard: never fill the disk shared with the services.
# An archive is written only if, once written, MINFREE percent (default 15) of the target filesystem stays free.
# Expected size: the last archive of the same volume, else half the volume; plus 20 %.
MINFREE=${MINFREE:-15}
space_ok()
{
    local last need total avail
    last=$(ls -t "$TARGETDIR"/docker_volume_$1-*.tar.gz 2>/dev/null | head -1)
    if [ -n "$last" ]; then
        need=$(( $(stat -c %s "$last") / 1024 ))
    else
        need=$(( $(du -sk "$(docker volume inspect -f '{{.Mountpoint}}' "$1")" | cut -f1) / 2 ))
    fi
    need=$(( ${need:-0} * 12 / 10 ))
    read total avail <<< "$(df -Pk "$TARGETDIR" | awk 'NR==2 {print $2, $4}')"
    if [ $(( avail - need )) -lt $(( total * MINFREE / 100 )) ]; then
        error "not enough space in $TARGETDIR for volume $1 on $DATE (needs ~$(( need / 1024 )) MB, $(( avail / 1024 )) MB free, $MINFREE % kept free): archive skipped"
        return 1
    fi
}

# Archive volume $1 (mounted read-only). tar exit code 1 only means a file changed while
# being read (live volume): the archive is kept. Any other failure removes the partial file.
backup_volume()
{
    local file="$TARGETDIR/docker_volume_$1-$DATE.tar.gz" rc
    if ! docker volume inspect "$1" > /dev/null 2>&1; then
        error "volume $1 does not exist on $(hostname) on $DATE"
        return
    fi
    space_ok "$1" || return
    echo "Proceeding with $1..."
    docker run --rm -v "$1":/var/www:ro -v "$TARGETDIR":/backups/ debian:jessie-slim \
        bash -c "cd /var/www && tar czf /backups/docker_volume_$1-$DATE.tar.gz ." >> $LOG 2>&1
    rc=$?
    if [ $rc -eq 1 ]; then
        echo "WARNING: files of volume $1 changed during the archive on $DATE" >> $LOG
    elif [ $rc -ne 0 ]; then
        rm -f "$file"
        error "archive of volume $1 failed on $DATE (exit code $rc)"
    fi
}

# Purge old archives first, to free space before writing tonight's.
# With "all", every old archive of the directory goes, including those of deleted volumes.
if [[ $DAYSTOPURGE -gt 0 ]]; then
    echo "Cleaning Volume Backup on $DATE" >> $LOG
    echo "Purge files older than $DAYSTOPURGE days" >> $LOG
    if [ "$VOLUMENAME" == "all" ]; then
        find "$TARGETDIR" -name "docker_volume_*.tar.gz" -mtime +$DAYSTOPURGE -delete
    else
        find "$TARGETDIR" -name "docker_volume_$VOLUMENAME-*.tar.gz" -mtime +$DAYSTOPURGE -delete
    fi
fi

echo "Running Volume Backup on $DATE" >> $LOG
echo "Running Volume Backup on $DATE"
if [ "$VOLUMENAME" == "all" ]; then
    for VOLUME in $(list_volumes); do
        backup_volume "$VOLUME"
    done
else
    backup_volume "$VOLUMENAME"
fi

exit $FAILED
