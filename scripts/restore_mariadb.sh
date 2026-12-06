#!/bin/bash
# =============================================================================
# restore_mariadb.sh - Restauration de la base "appdb" depuis une sauvegarde
#
# Usage :
#   ./restore_mariadb.sh                    -> restaure la sauvegarde la plus récente
#   ./restore_mariadb.sh appdb_XXXX.sql.gz  -> restaure ce fichier précis
#
# Comme pour la sauvegarde, une tâche Swarm ponctuelle joint MariaDB par son
# nom de service : la restauration marche quel que soit le nœud de MariaDB.
# =============================================================================
set -uo pipefail

NFS_BACKUP_DIR="/mnt/nfs/backups"
LOG="/home/matthieu/backups/backup.log"
JOB="restore-job"

log() {
    echo "$(date '+%F %T') $1" | tee -a "$LOG"
}

if ! mountpoint -q /mnt/nfs; then
    log "ERREUR : /mnt/nfs n'est pas monté (lancer : sudo mount -a)"
    exit 1
fi

# Choix du fichier : argument, ou sinon le plus récent
if [ $# -ge 1 ]; then
    FICHIER=$(basename "$1")
else
    FICHIER=$(ls -t "$NFS_BACKUP_DIR"/appdb_*.sql.gz 2>/dev/null | head -1 | xargs -r basename)
fi

if [ -z "${FICHIER:-}" ] || [ ! -f "$NFS_BACKUP_DIR/$FICHIER" ]; then
    log "ERREUR : aucune sauvegarde trouvée dans $NFS_BACKUP_DIR"
    exit 1
fi

read -r -p "Restaurer $FICHIER ? Les données actuelles seront remplacées (oui/non) : " REPONSE
if [ "$REPONSE" != "oui" ]; then
    echo "Restauration annulée."
    exit 0
fi

log "Début de la restauration <- $FICHIER"
docker service rm "$JOB" >/dev/null 2>&1

docker service create \
    --name "$JOB" \
    --mode replicated-job \
    --restart-condition none \
    --network app_backend \
    --secret db_root_password \
    --env BACKUP_FILE="$FICHIER" \
    --mount type=volume,source=backups-data,target=/backup,volume-driver=local,volume-opt=type=nfs,volume-opt=device=:/srv/nfs/swarm/backups,volume-opt=o=addr=192.168.218.20 \
    --detach=false \
    --quiet \
    mariadb:11 \
    sh -c 'zcat /backup/$BACKUP_FILE | mariadb -h mariadb -uroot -p"$(cat /run/secrets/db_root_password)"'

ETAT=$(docker service ps "$JOB" --format '{{.CurrentState}}' | head -1)
docker service rm "$JOB" >/dev/null 2>&1

if [[ "$ETAT" == Complete* ]]; then
    log "OK : base restaurée depuis $FICHIER"
else
    log "ERREUR : restauration échouée (état de la tâche : $ETAT)"
    exit 1
fi
