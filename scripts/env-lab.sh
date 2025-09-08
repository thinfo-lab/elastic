#!/bin/bash
set -euo pipefail

# =========================
# Variables
# =========================
APP_DIR="/var/www/iform"
APP_PORT=3000

APP_LOG_DIR="/var/log/app"
APP_LOG_FILE="${APP_LOG_DIR}/app.log"

DB_NAME="iformdb"
DB_USER="iform"
DB_PASS="timm_01"

MARIADB_LOG_DIR="/var/log/mariadb"
MARIADB_ERR="${MARIADB_LOG_DIR}/error.log"
MARIADB_SLOW="${MARIADB_LOG_DIR}/slow.log"   # activé en option ci-dessous

# Utilisateur courant (si root lancé sans sudo, fallback sur $USER)
CURRENT_USER="${SUDO_USER:-$USER}"

# =========================
# Paquets
# =========================
apt update -y
apt install -y nginx mariadb-server default-mysql-client nodejs git curl

# =========================
# Dossiers & droits logs
# =========================
install -o www-data -g www-data -d "${APP_LOG_DIR}"
install -o www-data -g www-data -m 640 /dev/null "${APP_LOG_FILE}"

mkdir -p "${MARIADB_LOG_DIR}"
install -o mysql -g mysql -m 640 /dev/null "${MARIADB_ERR}"
# Option slow log (fichier créé d’avance)
install -o mysql -g mysql -m 640 /dev/null "${MARIADB_SLOW}"

# =========================
# Application Node (Express + MySQL + logs JSON)
# =========================
mkdir -p "${APP_DIR}"
chown -R "$CURRENT_USER":"$CURRENT_USER" "${APP_DIR}"

cat > "${APP_DIR}/app.js" <<'EOF'
const express = require('express');
const mysql = require('mysql2/promise');
const morgan = require('morgan');

const app = express();
const port = process.env.PORT || 3000;

const DB_CONF = { host:'localhost', user:'iform', password:'timm_01', database:'iformdb' };

// pour récupérer l'IP réelle derrière Nginx (X-Forwarded-For)
app.set('trust proxy', true);

// Morgan en JSON (type=app_access)
morgan.token('remote-addr-xff', (req) => (req.headers['x-forwarded-for'] || req.ip || '').toString());
morgan.token('req-headers', (req)=> JSON.stringify({referer:req.headers['referer']||'', 'user-agent':req.headers['user-agent']||''}));
const jsonFormat = (tokens, req, res) => JSON.stringify({
  type: 'app_access',
  ts: new Date().toISOString(),
  method: tokens.method(req, res),
  url: tokens.url(req, res),
  status: Number(tokens.status(req, res)) || 0,
  response_time_ms: Number(tokens['response-time'](req, res)) || 0,
  content_length: Number(tokens.res(req, res, 'content-length')) || 0,
  source: { ip: tokens['remote-addr-xff'](req) },
  http: { version: tokens['http-version'](req, res) },
  headers: JSON.parse(tokens['req-headers'](req, res) || '{}')
});
app.use(morgan(jsonFormat));

// Page principale
app.get('/', async (req, res) => {
  try {
    const conn = await mysql.createConnection(DB_CONF);
    const [vols] = await conn.execute('SELECT id, vol_code, origine, destination, DATE_FORMAT(depart,"%Y-%m-%d %H:%i") depart, prix, places FROM vols ORDER BY depart');
    const [resas] = await conn.execute(`SELECT r.id, r.passager, v.vol_code, CONCAT(v.origine,' -> ',v.destination) trajet,
                                               DATE_FORMAT(v.depart,"%Y-%m-%d %H:%i") depart, r.statut
                                        FROM reservations r JOIN vols v ON r.vol_id=v.id ORDER BY r.id DESC`);
    await conn.end();

    let html = `
    <html><head><meta charset="utf-8"><title>iform – Vols & Réservations</title>
    <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.3/dist/css/bootstrap.min.css"></head>
    <body class="p-4"><div class="container">
      <h1 class="mb-4">iform – Vols & Réservations</h1>
      <div class="card mb-4"><div class="card-header fw-bold">Vols disponibles</div>
      <div class="table-responsive"><table class="table table-striped mb-0">
      <thead><tr><th>#</th><th>Vol</th><th>Origine</th><th>Destination</th><th>Départ</th><th>Prix</th><th>Places</th></tr></thead><tbody>`;
    vols.forEach(v => { html += `<tr><td>${v.id}</td><td>${v.vol_code}</td><td>${v.origine}</td><td>${v.destination}</td><td>${v.depart}</td><td>${v.prix}</td><td>${v.places}</td></tr>`; });
    html += `</tbody></table></div></div>
      <div class="card"><div class="card-header fw-bold">Réservations</div>
      <div class="table-responsive"><table class="table table-striped mb-0">
      <thead><tr><th>#</th><th>Passager</th><th>Vol</th><th>Trajet</th><th>Départ</th><th>Statut</th></tr></thead><tbody>`;
    resas.forEach(r => { html += `<tr><td>${r.id}</td><td>${r.passager}</td><td>${r.vol_code}</td><td>${r.trajet}</td><td>${r.depart}</td><td>${r.statut}</td></tr>`; });
    html += `</tbody></table></div></div></div></body></html>`;
    res.send(html);
  } catch (e) {
    console.error(JSON.stringify({ type:'app_error', ts:new Date().toISOString(), message:e.message, stack:e.stack }));
    res.status(500).send('Erreur appli: ' + e.message);
  }
});

// Healthcheck DB
app.get('/api/health', async (req, res) => {
  const start = Date.now();
  try {
    const conn = await mysql.createConnection(DB_CONF);
    await conn.ping(); await conn.end();
    res.json({ status: 'ok', db: 'up', ms: Date.now()-start });
  } catch (e) {
    console.error(JSON.stringify({ type:'app_error', ts:new Date().toISOString(), message:e.message, stack:e.stack }));
    res.status(500).json({ status: 'error', db: 'down', err: e.message });
  }
});

// filets de sécurité
process.on('uncaughtException', (e) => {
  console.error(JSON.stringify({ type:'app_crash', ts:new Date().toISOString(), message:e.message, stack:e.stack }));
});
process.on('unhandledRejection', (e) => {
  console.error(JSON.stringify({ type:'app_crash', ts:new Date().toISOString(), message:(e && e.message)||String(e), stack:(e && e.stack)||'' }));
});

app.listen(port, () => console.log(`iForm sur http://localhost:${port}`));
EOF

cat > "${APP_DIR}/package.json" <<'EOF'
{
  "name": "iform",
  "version": "1.0.0",
  "description": "App iForm",
  "main": "app.js",
  "scripts": { "start": "node app.js" },
  "dependencies": {
    "express": "^4.18.2",
    "mysql2": "^3.10.0",
    "morgan": "^1.10.0"
  }
}
EOF

cat > "${APP_DIR}/db_seed.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS vols (
  id INT AUTO_INCREMENT PRIMARY KEY,
  vol_code VARCHAR(20) NOT NULL UNIQUE,
  origine VARCHAR(100) NOT NULL,
  destination VARCHAR(100) NOT NULL,
  depart DATETIME NOT NULL,
  prix DECIMAL(10,2) NOT NULL,
  places INT NOT NULL
);
CREATE TABLE IF NOT EXISTS reservations (
  id INT AUTO_INCREMENT PRIMARY KEY,
  passager VARCHAR(100) NOT NULL,
  vol_id INT NOT NULL,
  statut VARCHAR(50) NOT NULL DEFAULT 'en attente',
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_resa_vol FOREIGN KEY (vol_id) REFERENCES vols(id) ON DELETE CASCADE
);
INSERT INTO vols (vol_code, origine, destination, depart, prix, places) VALUES
('IF100','Paris','Londres',  DATE_ADD(NOW(), INTERVAL 2 DAY), 120.00, 50),
('IF200','Paris','New York', DATE_ADD(NOW(), INTERVAL 5 DAY), 520.00,220),
('IF300','Lyon','Madrid',    DATE_ADD(NOW(), INTERVAL 1 DAY),  90.00, 80),
('IF400','Marseille','Rome',    DATE_ADD(NOW(), INTERVAL 3 DAY),110.00,120),
('IF500','Toulouse','Berlin',   DATE_ADD(NOW(), INTERVAL 4 DAY),130.00,100),
('IF600','Nantes','Casablanca', DATE_ADD(NOW(), INTERVAL 6 DAY),180.00,150)
ON DUPLICATE KEY UPDATE vol_code=VALUES(vol_code);
INSERT INTO reservations (passager, vol_id, statut) VALUES
('Alice', 1, 'confirmée'),
('Bob',   2, 'en attente')
ON DUPLICATE KEY UPDATE statut=VALUES(statut);
SQL

# =========================
# Nginx: format JSON + logs unifiés -> app.log
# =========================
rm -f /etc/nginx/sites-enabled/default

cat > /etc/nginx/nginx.conf <<'EOF'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
events { worker_connections 1024; }
http {
  include       /etc/nginx/mime.types;
  default_type  application/octet-stream;
  sendfile on;
  keepalive_timeout 65;

  # Format JSON d'accès (inclut remote_addr)
  log_format json_combined escape=json
    '{'
      '"type":"nginx_access",'
      '"ts":"$time_iso8601",'
      '"remote_addr":"$remote_addr",'
      '"xff":"$http_x_forwarded_for",'
      '"method":"$request_method",'
      '"uri":"$request_uri",'
      '"protocol":"$server_protocol",'
      '"status":$status,'
      '"body_bytes_sent":$body_bytes_sent,'
      '"request_time":$request_time,'
      '"upstream_time":"$upstream_response_time",'
      '"host":"$host",'
      '"referer":"$http_referer",'
      '"user_agent":"$http_user_agent"'
    '}';

  include /etc/nginx/conf.d/*.conf;
  include /etc/nginx/sites-enabled/*;
}
EOF

cat > /etc/nginx/sites-available/iform <<EOF
server {
  listen 80;
  server_name _;

  access_log ${APP_LOG_FILE} json_combined;
  error_log  ${APP_LOG_FILE};

  location / {
    proxy_pass http://127.0.0.1:${APP_PORT};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
  }
}
EOF

ln -sf /etc/nginx/sites-available/iform /etc/nginx/sites-enabled/iform
nginx -t && systemctl restart nginx

# =========================
# MariaDB: logs fichiers (error + option slow)
# =========================
systemctl enable --now mariadb

if grep -q '^\s*log_error' /etc/mysql/mariadb.conf.d/50-server.cnf; then
  sed -i 's|^\s*log_error.*|log_error = /var/log/mariadb/error.log|' /etc/mysql/mariadb.conf.d/50-server.cnf
else
  printf "\nlog_error = /var/log/mariadb/error.log\n" >> /etc/mysql/mariadb.conf.d/50-server.cnf
fi

if ! grep -q '^\s*slow_query_log\s*=' /etc/mysql/mariadb.conf.d/50-server.cnf; then
  printf "slow_query_log = 1\n" >> /etc/mysql/mariadb.conf.d/50-server.cnf
fi
if ! grep -q '^\s*slow_query_log_file\s*=' /etc/mysql/mariadb.conf.d/50-server.cnf; then
  printf "slow_query_log_file = /var/log/mariadb/slow.log\n" >> /etc/mysql/mariadb.conf.d/50-server.cnf
fi
if ! grep -q '^\s*long_query_time\s*=' /etc/mysql/mariadb.conf.d/50-server.cnf; then
  printf "long_query_time = 1\n" >> /etc/mysql/mariadb.conf.d/50-server.cnf
fi

systemctl restart mariadb

mysql -e "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;"
mysql -e "CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';"
mysql -e "GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost'; FLUSH PRIVILEGES;"
mysql -u "${DB_USER}" -p"${DB_PASS}" "${DB_NAME}" < "${APP_DIR}/db_seed.sql"

# =========================
# Node deps + service systemd
# =========================
cd "${APP_DIR}"
npm install --omit=dev

cat > /etc/systemd/system/iform.service <<EOF
[Unit]
Description=iForm Node.js App
After=network.target mariadb.service

[Service]
ExecStart=/usr/bin/node ${APP_DIR}/app.js
WorkingDirectory=${APP_DIR}
User=www-data
Group=www-data
Restart=always
Environment=PORT=${APP_PORT}
Environment=NODE_ENV=production
StandardOutput=append:${APP_LOG_FILE}
StandardError=append:${APP_LOG_FILE}

[Install]
WantedBy=multi-user.target
EOF

chown -R www-data:www-data "${APP_DIR}"
systemctl daemon-reload
systemctl enable --now iform

# =========================
# logrotate
# =========================
cat > /etc/logrotate.d/app <<EOF
${APP_LOG_FILE} {
  daily
  rotate 7
  compress
  missingok
  notifempty
  create 640 www-data www-data
  copytruncate
  sharedscripts
  postrotate
    systemctl reload nginx >/dev/null 2>&1 || true
  endscript
}
EOF

cat > /etc/logrotate.d/mariadb-custom <<'EOF'
/var/log/mariadb/*.log {
  daily
  rotate 7
  compress
  missingok
  notifempty
  create 640 mysql mysql
  sharedscripts
  postrotate
    systemctl reload mariadb >/dev/null 2>&1 || true
  endscript
}
EOF

# =========================
# Sanity checks
# =========================
echo "=== Sanity ==="
ss -lntp | grep ':80' || echo "Nginx KO"
ss -lntp | grep ':3306' || echo "MariaDB KO"
curl -s http://127.0.0.1/api/health || true
echo "--- app.log tail ---"
tail -n 20 "${APP_LOG_FILE}" || true
echo "--- mariadb error.log tail ---"
tail -n 20 "${MARIADB_ERR}" || true
echo "OK. App: http://<IP_VM>/  | Logs app: ${APP_LOG_FILE} | Logs MariaDB: ${MARIADB_ERR}"
