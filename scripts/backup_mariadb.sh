#!/bin/bash
# =============================================================================
# backup_mariadb.sh - Sauvegarde de la base "appdb" du cluster Swarm (PRA)
#
# Fonctionnement :
#   1. Lance une tâche Swarm ponctuelle (replicated-job) sur le réseau backend.
#      Elle joint MariaDB par son nom de service, quel que soit le nœud où
#      MariaDB tourne, et écrit le dump compressé sur le NFS.
#   2. Vérifie que la sauvegarde est complète.
#   3. Garde une 2e copie sur le disque local du manager.
#   4. Supprime les sauvegardes de plus de RETENTION_JOURS jours.
#
# À lancer sur swarm-manager (manuellement ou par cron).
# =============================================================================
set -uo pipefail

RETENTION_JOURS=7
NFS_BACKUP_DIR="/mnt/nfs/backups"          # NFS monté sur le manager
LOCAL_BACKUP_DIR="/home/matthieu/backups"   # 2e copie, hors NFS
LOG="/home/matthieu/backups/backup.log"
JOB="backup-job"
FICHIER="appdb_$(date +%F_%H%M).sql.gz"

mkdir -p "$LOCAL_BACKUP_DIR"

log() {
    echo "$(date '+%F %T') $1" | tee -a "$LOG"
}

# Le NFS doit être monté pour vérifier la sauvegarde
if ! mountpoint -q /mnt/nfs; then
    log "ERREUR : /mnt/nfs n'est pas monté (lancer : sudo mount -a)"
    exit 1
fi

log "Début de la sauvegarde -> $FICHIER"

# Nettoyage d'une éventuelle tâche restée d'un lancement précédent
docker service rm "$JOB" >/dev/null 2>&1

# 1. Tâche Swarm ponctuelle : dump de la base vers le NFS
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
    sh -c 'mariadb-dump -h mariadb -uroot -p"$(cat /run/secrets/db_root_password)" --single-transaction --databases appdb | gzip > /backup/$BACKUP_FILE'

ETAT=$(docker service ps "$JOB" --format '{{.CurrentState}}' | head -1)
docker service rm "$JOB" >/dev/null 2>&1

# 2. Vérification : le fichier existe et le dump est allé jusqu'au bout
if [[ "$ETAT" != Complete* ]] || [ ! -s "$NFS_BACKUP_DIR/$FICHIER" ] \
   || ! zcat "$NFS_BACKUP_DIR/$FICHIER" | grep -q "Dump completed"; then
    log "ERREUR : sauvegarde incomplète (état de la tâche : $ETAT)"
    rm -f "$NFS_BACKUP_DIR/$FICHIER"
    exit 1
fi

# 3. Deuxième copie, sur le disque local du manager
cp "$NFS_BACKUP_DIR/$FICHIER" "$LOCAL_BACKUP_DIR/"

# 4. Rotation : suppression des sauvegardes trop anciennes
find "$NFS_BACKUP_DIR" "$LOCAL_BACKUP_DIR" -name 'appdb_*.sql.gz' -mtime +"$RETENTION_JOURS" -delete

TAILLE=$(du -h "$NFS_BACKUP_DIR/$FICHIER" | cut -f1)
log "OK : $FICHIER ($TAILLE) - copies sur le NFS et sur le manager"
