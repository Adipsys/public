#!/bin/bash

USAGE="Usage: -d DAYSTOPURGE -c CONTAINERNAME (or all) [-p PASSWORD] -t TARGETDIR
  Without -p, the MYSQL_ROOT_PASSWORD variable of each DB container is used."

while getopts "c:p:t:d:" option; do
    case "${option}" in
	c)
	    CONTAINERNAME=${OPTARG}
	    ;;
	p)
	    PASSWORD=${OPTARG}
	    ;;
        t)
            TARGETDIR=${OPTARG}
            ;;
        d)
            DAYSTOPURGE=${OPTARG}
            ;;
        *)
            echo "Invalid parameter used !"
            echo "$USAGE"
            ;;
    esac
done
#shift $((OPTIND-1))

DATE=`date +%Y-%m-%d-%H-%M-%S`
TARGETFILE="docker_database_$CONTAINERNAME_$DATE.tar.gz"
LOG="/var/log/docker_backup.log"

if [ -z $CONTAINERNAME ] ; then
        echo "Missing mandatory CONTAINERNAME parameter !"
        echo $USAGE
	exit 1
else 
    if [ $CONTAINERNAME == "all" ]; then
        echo "Will backup all db containers !"
    else
	    CONTAINERFULLNAME=$(docker ps --format "{{.Names}}" | grep "$CONTAINERNAME")
	    echo "Cantainer full name is $CONTAINERFULLNAME"
    fi
fi

# Without -p, use the root password defined in the container itself
# (MYSQL_ROOT_PASSWORD, or MARIADB_ROOT_PASSWORD on recent MariaDB images).
# The dump tool is mariadb-dump when present (MariaDB 11+ no longer ships mysqldump).
# --single-transaction: InnoDB snapshot, no table lock during the dump.
DUMP_OPTS="--all-databases --single-transaction --routines --events"
dump()
{
    if [ -n "$PASSWORD" ]; then
        docker exec "$1" sh -c 'exec "$(command -v mariadb-dump || command -v mysqldump)" -u root --password="$0" '"$DUMP_OPTS" "$PASSWORD"
    else
        docker exec "$1" sh -c 'exec "$(command -v mariadb-dump || command -v mysqldump)" -u root --password="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}" '"$DUMP_OPTS"
    fi
}

# Disk guard: never fill the disk shared with the services.
# A dump runs only if, once written, MINFREE percent (default 15) of the target filesystem stays free.
# Expected size: the last dump of the same container, else half the database directory; plus 20 %.
MINFREE=${MINFREE:-15}
space_ok()
{
    local last need total avail
    last=$(ls -t "$TARGETDIR"/docker_database_$2-*.sql.gz 2>/dev/null | head -1)
    if [ -n "$last" ]; then
        need=$(( $(stat -c %s "$last") / 1024 ))
    else
        need=$(( $(docker exec "$1" du -sk /var/lib/mysql 2>/dev/null | cut -f1) / 2 ))
    fi
    need=$(( ${need:-0} * 12 / 10 ))
    read total avail <<< "$(df -Pk "$TARGETDIR" | awk 'NR==2 {print $2, $4}')"
    if [ $(( avail - need )) -lt $(( total * MINFREE / 100 )) ]; then
        echo "ERROR: not enough space in $TARGETDIR for $2 on $DATE (needs ~$(( need / 1024 )) MB, $(( avail / 1024 )) MB free, $MINFREE % kept free): dump skipped" | tee -a $LOG >&2
        FAILED=1
        return 1
    fi
}

# Dump container $1 to file $2 (name $3); on failure remove the (empty or partial) file, log it and remember the error.
dump_to()
{
    space_ok "$1" "$3" || return
    dump "$1" | gzip -9 > "$2"
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        rm -f "$2"
        echo "ERROR: dump of ${1:-$CONTAINERNAME (no running container)} failed on $DATE" | tee -a $LOG >&2
        FAILED=1
    fi
}
FAILED=0

if [ -z $TARGETDIR ] ; then
        echo "Missing mandatory TARGETDIR parameter !"
        echo $USAGE
	exit 1
fi

if [ ! -d $TARGETDIR ]; then
        echo "Target directory $TARGETDIR missing"
        exit 1
fi

backup_purge()
{
    if [ $CONTAINERNAME == "all" ]; then
        if [[ $DAYSTOPURGE -gt 0 ]]; then
            for container in $(docker ps --format "{{.Names}}"|grep -e hm-db -e dnsp-db -e studio-db); do
            strip=$(echo $container|cut -d "." -f1)
            echo "Cleaning $strip ..."
            find $TARGETDIR -name "docker_database_$strip-*.sql.gz" -mtime +$DAYSTOPURGE -exec rm {} \; >> $LOG
    	    done
        fi
	else
        if [[ $DAYSTOPURGE -gt 0 ]]; then
            echo "Purge files older than $DAYSTOPURGE days" >> $LOG
            find $TARGETDIR -name "docker_database_$CONTAINERNAME-*.sql.gz" -mtime +$DAYSTOPURGE -exec rm {} \; >> $LOG
        fi
    fi
}

backup_database()
{
    dump_to "$CONTAINERFULLNAME" "$TARGETDIR/docker_database_$CONTAINERNAME-$DATE.sql.gz" "$CONTAINERNAME"
}

backup_all_databases()
{
    for container in $(docker ps --format "{{.Names}}"|grep -e hm-db -e dnsp-db -e studio-db); do
        strip=$(echo $container|cut -d "." -f1)
        echo "Backuping $strip ..."
        dump_to "$container" "$TARGETDIR/docker_database_$strip-$DATE.sql.gz" "$strip"
    done
}

# Purge old dumps first, to free space before writing tonight's.
if [ -n "$DAYSTOPURGE" ]; then
	echo "Cleaning Database Backup on $DATE" >> $LOG
	echo "Cleaning Database Backup on $DATE"
	backup_purge
fi

if [ $CONTAINERNAME == "all" ]; then
        backup_all_databases
    else        
        echo "Running Database Backup on $DATE" >> $LOG
        echo "Running Database Backup on $DATE"
        backup_database
fi


exit $FAILED
