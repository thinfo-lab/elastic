#!/usr/bin/env bash

set -euo pipefail

ROLE="${1:-}"
shift || true

# VM01 : Serveur client qui hébérge l'application NodeJS + Nginx + Base de doonées
# VM02 : Serveur Elasticsearch + Kibana + logstash


# Vars override via ENV (ES_URL, LOGSTASH_HOST, LS_CONF_DIR, APP_IP, MYSQL_*)
ES_URL="${ES_URL:-http://127.0.0.1:9200}"
LOGSTASH_HOST="${LOGSTASH_HOST:-192.168.1.2:5044}"
LS_CONF_DIR="${LS_CONF_DIR:-/etc/logstash/conf.d}"

APP_IP="${APP_IP:-<IP_APP>}"
MYSQL_USER="${MYSQL_USER:-iform}"
MYSQL_PASS="${MYSQL_PASS:-timm_01}"
MYSQL_DB="${MYSQL_DB:-iformdb}"
MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"

need_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "Manque: $1"; exit 1; }; }

setup_template() {
  echo "[ES] Template logs-thinfo…"
  cat >/tmp/logs-thinfo-template.json <<'JSON'
{
  "index_patterns": [
    "logs-nginx.access-*",
    "logs-app.access-*",
    "logs-app.error-*",
    "logs-mariadb.error-*",
    "logs-mariadb.slow-*"
  ],
  "priority": 500,
  "template": {
    "settings": { "number_of_shards": 1, "number_of_replicas": 0 },
    "mappings": {
      "dynamic": true,
      "properties": {
        "@timestamp": { "type": "date" },
        "event": { "properties": { "dataset": { "type": "keyword" } } },
        "log_type": { "type": "keyword" },
        "source": { "properties": {
          "ip":  { "type": "ip" },
          "geo": { "properties": { "location": { "type": "geo_point" } } }
        }},
        "url": { "properties": { "path": { "type": "keyword" }, "domain": { "type": "keyword" } } },
        "http": { "properties": {
          "version": { "type": "keyword" },
          "request": { "properties": {
            "method": { "type": "keyword" },
            "referrer": { "type": "keyword" },
            "time_s": { "type": "float" }
          }},
          "response": { "properties": {
            "status_code": { "type": "integer" },
            "bytes": { "type": "long" },
            "time_ms": { "type": "float" }
          }},
          "upstream": { "properties": { "time_s": { "type": "float" } } }
        }},
        "user_agent": { "properties": {
          "original": { "type": "keyword" },
          "name": { "type": "keyword" },
          "version": { "type": "keyword" },
          "device": { "properties": { "name": { "type": "keyword" } } },
          "os": { "properties": {
            "name": { "type": "keyword" },
            "version": { "type": "keyword" },
            "full": { "type": "keyword" }
          }}
        }},
        "error": { "properties": { "message": { "type": "text" }, "stack_trace": { "type": "text" } } },
        "query_time": { "type": "float" }, "lock_time": { "type": "float" },
        "rows_sent": { "type": "integer" }, "rows_examined": { "type": "integer" }, "sql": { "type": "text" }
      }
    }
  }
}
JSON
  curl -s -X PUT "$ES_URL/_index_template/logs-thinfo" \
    -H 'Content-Type: application/json' --data-binary @/tmp/logs-thinfo-template.json >/dev/null
  echo "OK template."
}

setup_logstash() {
  echo "[Logstash] Écriture conf dans $LS_CONF_DIR …"
  sudo tee "$LS_CONF_DIR/01-input-beats.conf" >/dev/null <<'CONF'
input {
  beats { port => 5044 }
}
CONF

  sudo tee "$LS_CONF_DIR/10-filter-app-nginx.conf" >/dev/null <<'CONF'
filter {
  if [log_origin] == "app" {
    json { source => "message" target => "json" remove_field => ["message"] }

    mutate {
      rename => { "[json][type]" => "log_type" }
      rename => { "[json][ts]"   => "event_ts" }
    }

    if [log_type] == "nginx_access" {
      mutate {
        rename => { "[json][remote_addr]"       => "[source][ip]" }
        rename => { "[json][xff]"               => "[http][xff]" }
        rename => { "[json][method]"            => "[http][request][method]" }
        rename => { "[json][uri]"               => "[url][path]" }
        rename => { "[json][protocol]"          => "[http][version]" }
        rename => { "[json][status]"            => "[http][response][status_code]" }
        rename => { "[json][body_bytes_sent]"   => "[http][response][bytes]" }
        rename => { "[json][request_time]"      => "[http][request][time_s]" }
        rename => { "[json][upstream_time]"     => "[http][upstream][time_s]" }
        rename => { "[json][host]"              => "[url][domain]" }
        rename => { "[json][referer]"           => "[http][request][referrer]" }
        rename => { "[json][user_agent]"        => "[user_agent][original]" }
      }
      mutate {
        add_field => { "[event][dataset]" => "nginx.access" }
        add_field => { "message" => "%{[source][ip]} %{[http][request][method]} %{[url][path]} -> %{[http][response][status_code]} (rt=%{[http][request][time_s]}s)" }
      }

    } else if [log_type] == "app_access" {
      mutate {
        rename => { "[json][source][ip]"        => "[source][ip]" }
        rename => { "[json][method]"            => "[http][request][method]" }
        rename => { "[json][url]"               => "[url][path]" }
        rename => { "[json][status]"            => "[http][response][status_code]" }
        rename => { "[json][response_time_ms]"  => "[http][response][time_ms]" }
        rename => { "[json][content_length]"    => "[http][response][bytes]" }
        rename => { "[json][headers][user-agent]" => "[user_agent][original]" }
        rename => { "[json][headers][referer]"    => "[http][request][referrer]" }
        rename => { "[json][http][version]"     => "[http][version]" }
      }
      mutate {
        add_field => { "[event][dataset]" => "app.access" }
        add_field => { "message" => "%{[source][ip]} %{[http][request][method]} %{[url][path]} -> %{[http][response][status_code]} (%{[http][response][time_ms]} ms)" }
      }

    } else {
      if [json][message] { mutate { add_field => { "[error][message]" => "%{[json][message]}" } } }
      if [json][stack]   { mutate { add_field => { "[error][stack_trace]" => "%{[json][stack]}" } } }
      mutate {
        add_field => { "[event][dataset]" => "app.error" }
        add_field => { "message" => "APP ERROR: %{[error][message]}" }
      }
    }

    mutate { remove_field => ["json"] }

    date {
      match   => [ "event_ts", "ISO8601" ]
      target  => "@timestamp"
      timezone => "UTC"
    }

    cidr {
      add_tag => ["private_ip"]
      address => [ "%{[source][ip]}" ]
      network => [ "10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","127.0.0.0/8","::1/128","fc00::/7" ]
    }
    if "private_ip" not in [tags] and [source][ip] {
      geoip {
        source => "[source][ip]"
        target => "source"              # ECS v8 -> source.geo.*
        ecs_compatibility => v8
      }
    }

    if [user_agent][original] {
      useragent { source => "[user_agent][original]" target => "[user_agent]" }
    }

    if [source][geo][geo][location] {
      mutate {
        copy =>   { "[source][geo][geo][location]" => "[source][geo][location]" }
        remove_field => ["[source][geo][geo]"]
      }
    }
  }
}
CONF

  sudo tee "$LS_CONF_DIR/20-filter-mariadb.conf" >/dev/null <<'CONF'
filter {
  if [log_origin] == "mariadb_error" {
    grok {
      match => { "message" => [
        "^%{TIMESTAMP_ISO8601:event_ts} %{NUMBER:thread:int} \[(?<log.level>\w+)\] %{GREEDYDATA:message}$"
      ] }
    }
    date {
      match   => [ "event_ts", "yyyy-MM-dd HH:mm:ss" ]
      target  => "@timestamp"
      timezone => "UTC"
    }
    mutate { add_field => { "[event][dataset]" => "mariadb.error" } }
  }

  if [log_origin] == "mariadb_slow" {
    grok {
      match => { "message" => [
        "^# Time: %{YEAR:year}%{MONTHNUM:month}%{MONTHDAY:day} %{TIME:time}",
        "^# Query_time: %{NUMBER:query_time:float}\s+Lock_time: %{NUMBER:lock_time:float}\s+Rows_sent: %{NUMBER:rows_sent:int}\s+Rows_examined: %{NUMBER:rows_examined:int}",
        "^SET timestamp=%{NUMBER:unix_ts:int};",
        "^(?<sql>.+)$"
      ] }
      break_on_match => false
    }
    mutate {
      add_field => { "[event][dataset]" => "mariadb.slow" }
      convert => {
        "query_time" => "float"
        "lock_time"  => "float"
        "rows_sent"  => "integer"
        "rows_examined" => "integer"
      }
    }
    date {
      match   => [ "unix_ts", "UNIX" ]
      target  => "@timestamp"
      timezone => "UTC"
    }
  }
}
CONF

  sudo tee "$LS_CONF_DIR/99-output-es.conf" >/dev/null <<CONF
output {
  elasticsearch {
    hosts  => ["$ES_URL"]
    index  => "logs-%{[event][dataset]}-%{+YYYY.MM.dd}"
    ilm_enabled => false
  }
}
CONF

  echo "[Logstash] Validation…"
  /usr/share/logstash/bin/logstash --path.settings /etc/logstash -t
  sudo systemctl enable --now logstash
  sudo systemctl restart logstash
  sudo ufw allow 5044/tcp >/dev/null 2>&1 || true
  echo "[Logstash] OK."
}

setup_filebeat() {
  echo "[Filebeat] /etc/filebeat/filebeat.yml … sur VM01 (trés important)"
  sudo tee /etc/filebeat/filebeat.yml >/dev/null <<YML
filebeat.inputs:
  - type: filestream
    id: app_logs
    paths: ["/var/log/app/app.log"]
    scan_frequency: 5s
    fields: { log_origin: app, env: "tp" }
    fields_under_root: true

  - type: filestream
    id: mariadb_error
    paths: ["/var/log/mariadb/error.log"]
    scan_frequency: 5s
    fields: { log_origin: mariadb_error, env: "tp" }
    fields_under_root: true

  - type: filestream
    id: mariadb_slow
    paths: ["/var/log/mariadb/slow.log"]
    scan_frequency: 5s
    ignore_older: 0
    fields: { log_origin: mariadb_slow, env: "tp" }
    fields_under_root: true

output.logstash:
  hosts: ["${LOGSTASH_HOST}"]

processors:
  - add_host_metadata: {}
  - add_process_metadata: {}
  - add_locale: {}
YML

  sudo systemctl enable --now filebeat
  sudo systemctl restart filebeat
  filebeat test output || true
  echo "[Filebeat] OK."
}

run_tests() {
  echo "[Tests] Génération trafic via Nginx…"
  need_cmd curl
  for i in {1..5}; do
    curl -sI "http://${APP_IP}/" >/dev/null || true
    curl -sI "http://${APP_IP}/api/health" >/dev/null || true
  done
  curl -sI "http://${APP_IP}/not-found" >/dev/null || true

  echo "[Tests] 500 app (DB down)…"
  sudo systemctl stop mariadb || true
  curl -sI "http://${APP_IP}/" >/dev/null || true
  sudo systemctl start mariadb || true

  echo "[Tests] 502 Nginx (app down)…"
  sudo systemctl stop iform || true
  curl -sI "http://${APP_IP}/api/health" >/dev/null || true
  sudo systemctl start iform || true

  echo "[Tests] Slow log MariaDB…"
  need_cmd mysql || { echo "mysql client manquant (apt install mariadb-client)"; }
  mysql -h "${MYSQL_HOST}" -u "${MYSQL_USER}" -p"${MYSQL_PASS}" -D "${MYSQL_DB}" -e "SELECT SLEEP(2);" || true

  echo "[Tests] Auth KO MariaDB…"
  mysql -h "${MYSQL_HOST}" -u "${MYSQL_USER}" -p'BADPASS' -e "SELECT 1;" 2>/dev/null || true

  sleep 2
  echo "[Checks] Index + volumes:"
  curl -s "${ES_URL}/_cat/indices/logs-*?h=index,docs.count" | sort

  echo "[Checks] Champs clés (exemples récents):"
  curl -s "${ES_URL}/logs-*/_search?size=5&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp,hits.hits._source.source.ip,hits.hits._source.source.geo.location,hits.hits._source.event.dataset" | jq .

  echo "[Checks] Types @timestamp/source.ip/source.geo.location:"
  curl -s "${ES_URL}/logs-*/_field_caps?fields=@timestamp,source.ip,source.geo.location&filter_path=fields.*.*.type" | jq .

  echo "[OK] Tests terminés."
}

case "$ROLE" in
  logstash-es)
    need_cmd curl
    setup_template
    setup_logstash
    ;;
  filebeat)
    setup_filebeat
    ;;
  tests)
    run_tests
    ;;
  *)
    cat <<'USAGE'
Usage:
  sudo bash tp03.sh logstash-es ES_URL=http://127.0.0.1:9200
  sudo bash tp03.sh filebeat LOGSTASH_HOST=192.168.1.2:5044
  bash tp03.sh tests APP_IP=<IP_APP> ES_URL=http://192.168.1.2:9200

Notes:
- Le script suppose que l'app écrit déjà dans /var/log/app/app.log et MariaDB dans /var/log/mariadb/{error.log,slow.log}.
- Kibana: créer un data view "logs-*" avec @timestamp.
USAGE
    exit 1
    ;;
esac
