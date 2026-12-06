# Docker Swarm pour la Résilience

Déploiement d'un cluster **Docker Swarm** sur des machines virtuelles **Debian 12**, pour assurer la **continuité d'activité (PCA)** et la **reprise d'activité (PRA)** de services conteneurisés.

Projet réalisé à **La Plateforme**.

---

## Sommaire

1. [Résultat en bref](#1-résultat-en-bref)
2. [Architecture](#2-architecture)
3. [Contenu du dépôt](#3-contenu-du-dépôt)
4. [Installation pas à pas](#4-installation-pas-à-pas)
5. [Vérifications fonctionnelles](#5-vérifications-fonctionnelles)
6. [Procédures de test PCA / PRA](#6-procédures-de-test-pca--pra)
7. [Sauvegarde automatique](#7-sauvegarde-automatique)
8. [Sécurité](#8-sécurité)
9. [Limites et améliorations](#9-limites-et-améliorations)

---

## 1. Résultat en bref

| Test | Ce qui est simulé | Résultat | Temps de reprise |
|---|---|---|---|
| Test 1 | Plantage d'un conteneur PHP | Conteneur recréé automatiquement, site toujours en ligne | ~7 s |
| Test 2 | Panne d'un nœud complet (worker2 coupé) | Conteneurs replanifiés sur les autres nœuds, **16 requêtes servies sans erreur pendant la panne** | ~30 s |
| Test 3 | Perte de données (`DROP TABLE`) | Restauration complète depuis la sauvegarde | < 10 s (script) |

---

## 2. Architecture

### Machines virtuelles

Hyperviseur : **VMware Workstation**, réseau NAT `192.168.218.0/24` (passerelle et DNS `192.168.218.2`).

| VM | Rôle | IP | RAM | vCPU |
|---|---|---|---|---|
| `swarm-manager` | Nœud de contrôle (Leader) | 192.168.218.10 | 1,5 Go | 2 |
| `swarm-worker1` | Nœud de calcul | 192.168.218.11 | 1,5 Go | 2 |
| `swarm-worker2` | Nœud de calcul | 192.168.218.12 | 1,5 Go | 2 |
| `swarm-nfs` | Stockage persistant (NFS) | 192.168.218.20 | 768 Mo | 2 |

Toutes les VM sont des clones complets d'une VM modèle Debian 12 (sans interface graphique, avec SSH), chacun avec un machine-id, des clés SSH et une adresse MAC uniques.

### Schéma

```mermaid
flowchart TB
    user([Navigateur]) -->|":80 / :8443"| mesh

    subgraph cluster["Cluster Docker Swarm"]
        mesh{{Routing mesh<br/>port publié sur les 3 nœuds}}
        mesh --> nginx1[Nginx #1]
        mesh --> nginx2[Nginx #2]
        mesh --> vscode[VSCode Server]
        nginx1 --> php1[PHP-FPM #1]
        nginx1 --> php2[PHP-FPM #2]
        nginx2 --> php1
        nginx2 --> php2
        php1 --> db[(MariaDB)]
        php2 --> db
        registry[Registry :5000]
    end

    subgraph nfs["swarm-nfs : /srv/nfs/swarm"]
        v1[/mariadb/]
        v2[/www/]
        v3[/registry/]
        v4[/vscode/]
        v5[/backups/]
    end

    db -.-> v1
    php1 -.-> v2
    php2 -.-> v2
    vscode -.-> v2
    vscode -.-> v4
    registry -.-> v3
```

### Services déployés

| Service | Image | Répliques | Port | Données (NFS) |
|---|---|---|---|---|
| `registry` | `registry:2` | 1 | 5000 | `/srv/nfs/swarm/registry` |
| `app_mariadb` | `mariadb:11` | 1 | – (réseau interne) | `/srv/nfs/swarm/mariadb` |
| `app_php` | `192.168.218.10:5000/php-app:1.0` (image maison) | 2 | – (réseau interne) | `/srv/nfs/swarm/www` |
| `app_nginx` | `192.168.218.10:5000/nginx:alpine` | 2 | 80 | `/srv/nfs/swarm/www` (lecture seule) |
| `app_vscode` | `lscr.io/linuxserver/code-server` | 1 | 8443 | `/srv/nfs/swarm/vscode` + `www` |

**Réseaux overlay séparés :**
- `frontend` : Nginx et VSCode Server, les services exposés
- `backend` : Nginx, PHP et MariaDB. La base de données n'est **jamais exposée** à l'extérieur.

---

## 3. Contenu du dépôt

```
swarm/
├── README.md
├── docker-stack.yml          # Définition du stack (MariaDB, PHP, Nginx, VSCode)
├── nginx/default.conf        # Configuration Nginx (transmet les .php à PHP-FPM)
├── php/Dockerfile            # Image PHP avec les extensions mysqli et pdo_mysql
├── www/index.php             # Page de test : conteneur qui répond + compteur en base
├── scripts/
│   ├── backup_mariadb.sh     # Sauvegarde automatique (cron)
│   └── restore_mariadb.sh    # Restauration en une commande
└── captures/                 # Captures d'écran des tests
```

---

## 4. Installation pas à pas

### 4.1 Préparation des VM (sur chaque clone)

Identité unique, puis nom et IP fixe (exemple pour le manager) :

```bash
# Identité unique
rm -f /etc/machine-id /var/lib/dbus/machine-id
systemd-machine-id-setup
rm -f /etc/ssh/ssh_host_*
dpkg-reconfigure openssh-server

# Nom et IP fixe
hostnamectl set-hostname swarm-manager
cat > /etc/network/interfaces <<EOF
source /etc/network/interfaces.d/*
auto lo
iface lo inet loopback
auto ens32
iface ens32 inet static
    address 192.168.218.10/24
    gateway 192.168.218.2
EOF
echo "nameserver 192.168.218.2" > /etc/resolv.conf
```

Les 4 machines sont déclarées dans `/etc/hosts` sur chaque VM.

![Réseau de worker1](captures/01-reseau-worker1.png)

### 4.2 Installation de Docker (manager et workers)

Docker Engine est installé depuis le dépôt officiel Docker (`docker-ce`, `containerd.io`, `docker-compose-plugin`), et l'utilisateur est ajouté au groupe `docker`. Version installée : **29.9.3**.

### 4.3 Création du cluster

```bash
# Sur le manager
docker swarm init --advertise-addr 192.168.218.10

# Sur chaque worker (commande affichée par swarm init)
docker swarm join --token <TOKEN> 192.168.218.10:2377
```

![Nœuds du cluster](captures/02-cluster-noeuds.png)

### 4.4 Stockage NFS (sur swarm-nfs)

```bash
sudo apt install -y nfs-kernel-server
sudo mkdir -p /srv/nfs/swarm/{registry,mariadb,www,vscode,backups}
sudo chown -R nobody:nogroup /srv/nfs/swarm
sudo chmod -R 777 /srv/nfs/swarm
echo "/srv/nfs/swarm 192.168.218.0/24(rw,sync,no_subtree_check,no_root_squash)" | sudo tee -a /etc/exports
sudo exportfs -ra
sudo systemctl enable --now nfs-kernel-server
```

![Export NFS](captures/03-nfs-export.png)

Test de montage et d'écriture depuis un worker :

![Test NFS depuis worker1](captures/04-nfs-test-worker1.png)

### 4.5 Registry interne

Sur **les 3 nœuds** (le registry fonctionne en HTTP) :

```bash
echo '{ "insecure-registries": ["192.168.218.10:5000"] }' | sudo tee /etc/docker/daemon.json
sudo systemctl restart docker
```

Sur le manager :

```bash
docker service create --name registry --publish 5000:5000 \
  --mount type=volume,source=registry-data,target=/var/lib/registry,volume-driver=local,volume-opt=type=nfs,volume-opt=device=:/srv/nfs/swarm/registry,volume-opt=o=addr=192.168.218.20 \
  registry:2
```

Envoi des images dans le registry :

![Push vers le registry](captures/05-registry-push.png)

Les images sont bien stockées sur le NFS :

![Registry sur le NFS](captures/06-registry-sur-nfs.png)

### 4.6 Image PHP personnalisée

L'image PHP officielle n'a pas les extensions MariaDB. Une image maison est construite, puis stockée dans le registry interne :

```bash
docker build -t 192.168.218.10:5000/php-app:1.0 ./php
docker push 192.168.218.10:5000/php-app:1.0
```

![Build de l'image PHP](captures/07-image-php-build.png)

### 4.7 Secrets

Les mots de passe sont stockés **chiffrés dans le cluster**, jamais en clair dans les fichiers :

```bash
printf '<mot_de_passe_root>'   | docker secret create db_root_password -
printf '<mot_de_passe_app>'    | docker secret create db_password -
printf '<mot_de_passe_vscode>' | docker secret create vscode_password -
```

### 4.8 Déploiement du stack

La page `www/index.php` est copiée dans `/srv/nfs/swarm/www/`, puis :

```bash
cd ~/swarm
docker stack deploy -c docker-stack.yml app
docker stack services app
```

![Services du stack](captures/08-stack-services.png)

---

## 5. Vérifications fonctionnelles

### Répartition de charge entre les 2 répliques PHP

À chaque rechargement, le conteneur PHP qui répond change, et le compteur de visites (stocké dans MariaDB) augmente :

| Réplique 1 | Réplique 2 |
|---|---|
| ![Réplique 1](captures/09-site-replique-1.png) | ![Réplique 2](captures/10-site-replique-2.png) |

### Routing mesh

Le site répond sur **les 3 IP du cluster**, même sur un nœud qui n'héberge pas Nginx :

![Site via worker1](captures/11-routing-mesh-worker1.png)

### Persistance après redémarrage du cluster

Après une extinction complète des VM, Swarm recrée les conteneurs (nouveau nom de conteneur), et le compteur **reprend là où il s'était arrêté**, car les données sont sur le NFS :

![Persistance](captures/12-persistance-apres-redemarrage.png)

### VSCode Server : édition en direct

VSCode Server (`http://192.168.218.10:8443`) partage le dossier `www` avec PHP et Nginx. Une modification enregistrée dans l'éditeur est visible immédiatement sur le site, sans redéploiement :

![VSCode Server](captures/13-vscode-server.png)

![Site modifié depuis VSCode](captures/14-site-edite-vscode.png)

### Répartition des conteneurs sur les nœuds

Après un redémarrage, Swarm ne rééquilibre pas tout seul. Une mise à jour progressive (*rolling update*) répartit les répliques sur des nœuds différents, **sans couper le site** :

```bash
docker service update --force app_php
docker service update --force app_nginx
```

![Répartition](captures/15-repartition-conteneurs.png)

---

## 6. Procédures de test PCA / PRA

### Test 1 : perte d'un conteneur (PCA)

**Objectif :** vérifier que Swarm remplace automatiquement un conteneur qui plante.

**Procédure :**
1. Sur le nœud qui héberge une réplique PHP, tuer le conteneur :
   ```bash
   docker kill $(docker ps -q --filter name=app_php)
   ```
2. Recharger le site pendant l'opération.
3. Sur le manager, observer le service :
   ```bash
   docker service ps app_php --format "table {{.Name}}\t{{.Node}}\t{{.CurrentState}}\t{{.Error}}"
   ```

**Résultat attendu :** l'ancien conteneur est en `Failed`, un nouveau est en `Running`, et le site ne s'interrompt pas.

**Résultat obtenu :** conteneur tué (`exit 137`), **nouveau conteneur démarré 7 secondes plus tard**. Le site a continué de répondre grâce à la seconde réplique. ✅

![Test 1](captures/16-test1-conteneur-recree.png)

---

### Test 2 : perte d'un nœud complet (PCA)

**Objectif :** vérifier la continuité du service lorsqu'un serveur tombe en panne.

**Procédure :**
1. Relever l'état initial : `docker node ls` et `docker stack ps app`.
2. Couper brutalement `swarm-worker2` dans VMware (**VM → Alimentation → Mettre hors tension**).
3. Recharger le site en continu.
4. Après ~30 s, relever de nouveau l'état du cluster.
5. Rallumer le nœud, puis rééquilibrer (`docker service update --force`).

**Résultat attendu :** le nœud passe en `Down`, ses conteneurs sont relancés ailleurs, et le site reste disponible.

**Résultat obtenu :** ✅
- `swarm-worker2` est passé en **Down**.
- `nginx.1` et `php.1` ont été **replanifiés automatiquement sur le manager** en ~30 s.
- **Aucune interruption du site** : la sauvegarde de la base montre 16 visites (n° 13 à 28) enregistrées entre 13:03:38 et 13:03:43, pendant la panne, toutes sans erreur.
- **Aucune perte de données.**

| Avant la panne | Pendant la panne |
|---|---|
| ![Avant](captures/17-test2-avant-panne.png) | ![Nœud Down](captures/18-test2-noeud-down.png) |

![Site pendant la panne](captures/19-test2-site-pendant-panne.png)

Retour à la normale après la remise en service et le rééquilibrage :

![Rééquilibrage](captures/20-test2-reequilibrage.png)

---

### Test 3 : perte de données et restauration (PRA)

**Objectif :** vérifier qu'une erreur humaine (suppression de table) est récupérable.

**Procédure :**
1. Sauvegarder la base, puis **vérifier le contenu de la sauvegarde** avant toute manipulation :
   ```bash
   docker exec $(docker ps -q -f name=app_mariadb) sh -c \
     'mariadb-dump -uroot -p"$(cat /run/secrets/db_root_password)" --databases appdb' \
     > ~/backups/appdb_$(date +%F_%H%M).sql
   ```
2. Simuler la catastrophe :
   ```bash
   docker exec $(docker ps -q -f name=app_mariadb) sh -c \
     'mariadb -uroot -p"$(cat /run/secrets/db_root_password)" appdb -e "DROP TABLE visites;"'
   ```
3. Restaurer :
   ```bash
   docker exec -i $(docker ps -q -f name=app_mariadb) sh -c \
     'mariadb -uroot -p"$(cat /run/secrets/db_root_password)"' < ~/backups/appdb_XXXX.sql
   ```

**Résultat obtenu :** les 28 visites sauvegardées ont été perdues (compteur à 1), puis **intégralement restaurées** (compteur à 29). ✅

Contenu vérifié de la sauvegarde :

![Contenu de la sauvegarde](captures/21-test3-contenu-sauvegarde.png)

| Après la suppression | Après la restauration |
|---|---|
| ![Données perdues](captures/22-test3-donnees-perdues.png) | ![Données restaurées](captures/23-test3-donnees-restaurees.png) |

---

## 7. Sauvegarde automatique

Les scripts du dossier `scripts/` automatisent le PRA. Ils s'exécutent sur le manager.

### `backup_mariadb.sh`

1. Lance une **tâche Swarm ponctuelle** (`--mode replicated-job`) sur le réseau `backend`. Elle joint MariaDB par son nom de service, donc **le script fonctionne quel que soit le nœud où tourne MariaDB**.
2. Écrit le dump compressé (`.sql.gz`) sur le NFS.
3. **Vérifie** que la sauvegarde est complète (présence de `Dump completed`).
4. Garde une **deuxième copie** sur le disque du manager.
5. Supprime les sauvegardes de **plus de 7 jours**.
6. Écrit chaque opération dans `~/backups/backup.log`.

Prérequis : le NFS est monté sur le manager (`/mnt/nfs`, déclaré dans `/etc/fstab`).

![Script de sauvegarde](captures/24-script-sauvegarde.png)

**Planification quotidienne à 2 h 30 :**

```bash
30 2 * * * /home/matthieu/swarm/scripts/backup_mariadb.sh >> /home/matthieu/backups/cron.log 2>&1
```

![Crontab](captures/25-crontab.png)

### `restore_mariadb.sh`

Restaure la sauvegarde la plus récente, ou celle passée en argument, après une confirmation :

```bash
./scripts/restore_mariadb.sh                       # la plus récente
./scripts/restore_mariadb.sh appdb_2026-12-05_1425.sql.gz
```

Test réalisé : suppression de la table, puis restauration par le script en **9 secondes**. ✅

![Script de restauration](captures/26-script-restauration.png)

![Site après restauration](captures/27-site-apres-restauration-script.png)

---

## 8. Sécurité

- **Secrets Docker** : aucun mot de passe en clair, ni dans les fichiers ni dans les commandes. Les scripts lisent le secret directement dans le conteneur.
- **Réseaux séparés** : MariaDB n'est accessible que depuis le réseau `backend` et n'a aucun port publié.
- **Nginx en lecture seule** sur le dossier du site (`:ro`).
- **Export NFS limité** au sous-réseau du cluster (`192.168.218.0/24`).
- **Token d'adhésion Swarm** non publié dans ce dépôt.
- Les fichiers de sauvegarde sont exclus du dépôt (`.gitignore`).

---

## 9. Limites et améliorations

| Limite actuelle | Risque | Amélioration possible |
|---|---|---|
| **1 seul manager** | Si le manager tombe, les conteneurs continuent de tourner, mais le cluster ne peut plus être piloté | Passer à **3 managers** (`docker node promote`), le minimum pour la tolérance de panne du consensus Raft |
| **MariaDB en 1 réplique** | Courte coupure de la base pendant sa replanification | Cluster **Galera** (réplication multi-maître) |
| **NFS sur une seule VM** | Point de défaillance unique du stockage | NFS redondant (DRBD), GlusterFS ou Ceph |
| **Registry en HTTP** | Trafic des images non chiffré | Certificat TLS sur le registry |
| **Heure de PHP en UTC** | Heure affichée décalée d'1 h | Image `php-app:1.1` avec `date.timezone=Europe/Paris`, déployée en *rolling update* |
| **Sauvegardes dans le même réseau** | Un sinistre global toucherait aussi les sauvegardes | Copie externalisée (règle 3-2-1) |
