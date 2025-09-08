# Elastic Observability Lab (Nginx + Node.js + MariaDB → Elastic Stack)

## Objectif
Chaîne d’observabilité complète : collecte (Filebeat), parsing (Logstash), indexation (Elasticsearch) et visualisation (Kibana) des logs d’une app Node.js derrière Nginx avec MariaDB.

## Architecture (2 VMs)
- **VM01** : Nginx (reverse proxy), App Node.js, MariaDB → logs:
  - `/var/log/app/app.log` (JSON app)
  - `/var/log/mariadb/error.log`, `/var/log/mariadb/slow.log`
- **VM02** : Logstash (inputs Beats, filtres JSON/Grok, GeoIP, UserAgent), Elasticsearch, Kibana.

## Prérequis
- OS: Debian/Ubuntu récents avec `sudo` et `systemd`.
- Réseau: VM01 peut joindre VM02 sur **5044/tcp** (Logstash) et VM02 peut joindre ES sur **9200/tcp**.
- Variables à renseigner via `.env.example` (cloner en `.env` si besoin).

### VM01 (App + Logs)
- Paquets: `curl git nginx mariadb-server nodejs npm` (selon distro).
- Script: **`scripts/env-lab.sh`** (s’exécute **sur VM01**).

### VM02 (Elastic Stack)
- Paquets: **Elasticsearch**, **Logstash**, **Kibana**, **OpenJDK 17** (ou 11 selon repo), `curl`.
- Services: `elasticsearch`, `logstash`, `kibana` activés/ouverts au firewall (si utilisé).
- Script: **`scripts/elastic-lab.sh`** (s’exécute **sur VM02**).  
  Ce script :
  - crée le **template d’index** (`logs-*`) et les pipelines/logstash conf,
  - configure **Logstash** (input Beats 5044, filtres JSON/Grok, GeoIP, UserAgent),
  - prépare la conf **Filebeat** côté VM01 (host/port de Logstash),
  - fournit un mode **tests** (trafic Nginx, erreurs 500/502, requêtes lentes MariaDB, vérifs indices `logs-*`).

## Détails des fichiers
- `scripts/env-lab.sh` (VM01) : installe et configure Nginx, MariaDB, Node.js, déploie l’app, active logs JSON app + logs MariaDB (error/slow), logrotate, DB `iformdb`.
- `scripts/elastic-lab.sh` (VM02) :
  - `logstash-es` : template d’index + conf Logstash → ES (`ES_URL=...`)
  - `filebeat` : génère la conf Filebeat pour VM01 (`LOGSTASH_HOST=<IP_VM02>:5044`)
  - `tests` : génère trafic et vérifie indices `logs-*` dans Elasticsearch.
- `.env.example` : ES_URL, LOGSTASH_HOST, MYSQL_*.
- `.gitignore`, `LICENSE`, `SECURITY.md`, `CONTRIBUTING.md` : hygiène projet.

## Déploiement
### 1) VM01
```bash
sudo bash scripts/env-lab.sh
# App: http://<IP_VM01>   Health: http://<IP_VM01>/api/health
# Logs: /var/log/app/app.log  /var/log/mariadb/error.log  /var/log/mariadb/slow.log
