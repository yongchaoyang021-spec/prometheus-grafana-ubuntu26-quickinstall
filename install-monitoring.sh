#!/usr/bin/env bash
#===============================================================================
# install-monitoring.sh
#
# One-click Prometheus + Grafana (native apt + systemd) for Ubuntu 26.04 LTS.
#
#   - Prometheus / node_exporter : Ubuntu 26.04 official archive
#   - Grafana                    : official Grafana apt repository
#   - Data                       : <data-dir>/prometheus, <data-dir>/grafana
#   - Grafana provisioning       : Prometheus datasource + bundled dashboard
#
# Usage:
#   sudo bash install-monitoring.sh
#   sudo bash install-monitoring.sh --data-dir /data --grafana-port 3000
#   sudo bash install-monitoring.sh --offline monitoring-offline-*.tar.gz
#
# All output is logged to /var/log/prometheus-grafana-install.log
#===============================================================================

set -Eeuo pipefail

SCRIPT_VERSION="1.0.2"
ZABBIX_UNUSED=""   # placeholder to keep shellcheck quiet about empty vars

C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'; C_RED='\033[0;31m'; C_BLUE='\033[0;34m'; C_OFF='\033[0m'

LOG_FILE="/var/log/prometheus-grafana-install.log"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null || true; }
info() { printf "${C_GREEN}[INFO ]${C_OFF} %s\n" "$*"; log "INFO  $*"; }
warn() { printf "${C_YELLOW}[WARN ]${C_OFF} %s\n" "$*"; log "WARN  $*"; }
err()  { printf "${C_RED}[ERROR]${C_OFF} %s\n" "$*" >&2; log "ERROR $*"; }
die()  { err "$*"; exit 1; }
step() { printf "\n${C_BLUE}==> %s${C_OFF}\n" "$*"; log "STEP  $*"; }

trap 'err "Failed at line $LINENO (exit $?). See $LOG_FILE"' ERR

#------------------------------------------------------------------------------
# Defaults / options
#------------------------------------------------------------------------------
DATA_DIR="/data"
PROM_PORT="9090"
GRAFANA_PORT="3000"
GRAFANA_ADMIN_USER="admin"
GRAFANA_ADMIN_PASSWORD=""
TIMEZONE="Asia/Shanghai"
RETENTION="30d"
SCRAPE_INTERVAL="15s"
EXTRA_TARGETS=""            # comma separated ip:port list for node_exporter
OPEN_FIREWALL="yes"
REPLACE_NODE_EXPORTER="no"
INSTALL_ALERTMANAGER="no"   # --install-alertmanager
ALERTMANAGER_PORT="9093"
SKIP_ALERT_RULES="no"       # --no-alert-rules (rules are installed together with alertmanager)
OFFLINE_DIR=""
CONFIG_FILE=""
NON_INTERACTIVE="no"
SKIP_DASHBOARD="no"
CRED_FILE="/root/.grafana-admin-password"

usage() {
    cat <<EOF
Prometheus + Grafana one-click installer for Ubuntu 26.04 (v${SCRIPT_VERSION})

Usage: sudo bash $0 [options]

  --data-dir <dir>              Persistent data root (default: /data)
  --prometheus-port <port>      Prometheus listen port (default: 9090)
  --grafana-port <port>         Grafana listen port (default: 3000)
  --grafana-admin-password <p>  Grafana admin password (default: auto-generated)
  --timezone <tz>               Default timezone for Grafana (default: Asia/Shanghai)
  --retention <duration>        Prometheus retention (default: 30d)
  --scrape-interval <duration>  Global scrape interval (default: 15s)
  --extra-targets <ip:port,...> Additional node_exporter targets to scrape
  --replace-node-exporter       Replace an existing node_exporter on :9100
  --install-alertmanager       Also install Alertmanager + basic alert rules
  --alertmanager-port <port>   Alertmanager listen port (default: 9093)
  --no-alert-rules             Do not install the bundled basic alert rules
  --no-firewall                 Do not open ports in ufw
  --skip-dashboard              Do not provision the bundled dashboard
  --offline <dir|tar.gz>        Install from an offline bundle
  --config <file>               Read options from a config file
  --non-interactive             Never prompt (use defaults)
  -h, --help                    Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --data-dir)               DATA_DIR="$2"; shift 2 ;;
        --prometheus-port)        PROM_PORT="$2"; shift 2 ;;
        --grafana-port)           GRAFANA_PORT="$2"; shift 2 ;;
        --grafana-admin-password) GRAFANA_ADMIN_PASSWORD="$2"; shift 2 ;;
        --timezone)               TIMEZONE="$2"; shift 2 ;;
        --retention)              RETENTION="$2"; shift 2 ;;
        --scrape-interval)        SCRAPE_INTERVAL="$2"; shift 2 ;;
        --extra-targets)          EXTRA_TARGETS="$2"; shift 2 ;;
        --replace-node-exporter)  REPLACE_NODE_EXPORTER="yes"; shift ;;
        --install-alertmanager)   INSTALL_ALERTMANAGER="yes"; shift ;;
        --alertmanager-port)      ALERTMANAGER_PORT="$2"; shift 2 ;;
        --no-alert-rules)         SKIP_ALERT_RULES="yes"; shift ;;
        --no-firewall)            OPEN_FIREWALL="no"; shift ;;
        --skip-dashboard)         SKIP_DASHBOARD="yes"; shift ;;
        --offline)                OFFLINE_DIR="$2"; shift 2 ;;
        --config)                 CONFIG_FILE="$2"; shift 2 ;;
        --non-interactive)        NON_INTERACTIVE="yes"; shift ;;
        -h|--help)                usage; exit 0 ;;
        *) die "Unknown option: $1 (see --help)" ;;
    esac
done

if [[ -n "$CONFIG_FILE" ]]; then
    [[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

#------------------------------------------------------------------------------
# Helpers
#------------------------------------------------------------------------------
gen_password() {
    local pw
    # `head -c` closes the pipe early -> SIGPIPE -> 141 under pipefail; disable locally
    pw=$( ( set +o pipefail; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 ) )
    printf '%s' "$pw"
}

service_active() { systemctl is-active --quiet "$1"; }

wait_http() { # url, timeout seconds
    local url="$1" timeout="${2:-60}" i
    for ((i = 0; i < timeout; i++)); do
        curl -fsS -o /dev/null "$url" 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

#------------------------------------------------------------------------------
# Preflight
#------------------------------------------------------------------------------
preflight() {
    step "Preflight checks"

    [[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"

    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        if [[ "${VERSION_ID:-}" != "26.04" ]]; then
            warn "Designed for Ubuntu 26.04; detected ${PRETTY_NAME:-unknown}."
            [[ "$NON_INTERACTIVE" == "yes" ]] || die "Aborting on unsupported OS (use --non-interactive to force)."
        fi
    fi

    local arch; arch=$(dpkg --print-architecture)
    info "Host        : $(hostname) / ${PRETTY_NAME:-unknown} / ${arch}"
    info "Mode        : $([[ -n "$OFFLINE_DIR" ]] && echo offline || echo online)"
    info "Data dir    : $DATA_DIR"
    info "Ports       : prometheus ${PROM_PORT}, grafana ${GRAFANA_PORT}"
    info "Retention   : ${RETENTION}, scrape ${SCRAPE_INTERVAL}"

    command -v curl >/dev/null 2>&1 || {
        info "Installing curl..."
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq curl
    }
}

#------------------------------------------------------------------------------
# Packages
#------------------------------------------------------------------------------
install_packages() {
    step "Installing packages"

    # Detect an existing node_exporter on :9100 so we do not fight over the port
    NODE_EXPORTER_EXTERNAL="no"
    if ss -tln 2>/dev/null | grep -q ':9100 '; then
        if [[ "$REPLACE_NODE_EXPORTER" == "yes" ]]; then
            warn "Port 9100 is in use; --replace-node-exporter given, stopping existing exporter."
            systemctl stop node_exporter 2>/dev/null || true
            systemctl disable node_exporter 2>/dev/null || true
            pkill -f node_exporter 2>/dev/null || true
            sleep 1
        else
            NODE_EXPORTER_EXTERNAL="yes"
            info "An existing node_exporter already listens on :9100 — reusing it."
        fi
    fi

    if [[ -n "$OFFLINE_DIR" ]]; then
        install_offline
    else
        info "Configuring Grafana apt repository..."
        install -d -m 0755 /etc/apt/keyrings
        curl -fsSL https://apt.grafana.com/gpg.key \
            | gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg >/dev/null 2>&1 \
            || die "Failed to fetch the Grafana GPG key (check internet access)."
        echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
            > /etc/apt/sources.list.d/grafana.list

        info "Updating apt indexes..."
        apt-get update -qq

        local pkgs=(prometheus grafana)
        [[ "$NODE_EXPORTER_EXTERNAL" == "yes" ]] || pkgs+=(prometheus-node-exporter)
        [[ "$INSTALL_ALERTMANAGER" == "yes" ]] && pkgs+=(prometheus-alertmanager)

        info "Installing: ${pkgs[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"
    fi

    info "Versions:"
    info "  prometheus            : $(dpkg-query -W -f='${Version}' prometheus 2>/dev/null || echo '?')"
    info "  node_exporter         : $(dpkg-query -W -f='${Version}' prometheus-node-exporter 2>/dev/null || echo 'external / existing')"
    info "  grafana               : $(dpkg-query -W -f='${Version}' grafana 2>/dev/null || echo '?')"
    if [[ "$INSTALL_ALERTMANAGER" == "yes" ]]; then
        info "  alertmanager          : $(dpkg-query -W -f='${Version}' prometheus-alertmanager 2>/dev/null || echo '?')"
    fi
}

install_offline() {
    local dir="$OFFLINE_DIR"
    if [[ -f "$dir" && "$dir" == *.tar.gz ]]; then
        local extract_dir; extract_dir=$(mktemp -d /tmp/monitoring-offline.XXXXXX)
        info "Extracting $(basename "$dir") -> $extract_dir"
        tar -xzf "$dir" -C "$extract_dir"
        dir=$(find "$extract_dir" -maxdepth 1 -mindepth 1 -type d | sed -n '1p')
        [[ -d "$dir" ]] || die "Could not locate the extracted bundle directory."
    fi
    [[ -d "$dir" ]] || die "Offline directory not found: $dir"

    # The bundle ships the dashboard JSON — use it when the installer was
    # copied without its dashboards/ folder (typical for intranet transfers).
    local script_dir; script_dir=$(dirname "$(readlink -f "$0")")
    if [[ -d "$dir/dashboards" && ! -f "$script_dir/dashboards/linux-basic.json" ]]; then
        mkdir -p "$script_dir/dashboards"
        cp "$dir"/dashboards/*.json "$script_dir/dashboards/"
        info "Dashboard JSON taken from the offline bundle."
    fi

    local debs_dir="$dir/debs"
    [[ -d "$debs_dir" ]] || die "'debs/' subfolder missing in $dir"
    local count; count=$(find "$debs_dir" -maxdepth 1 -name '*.deb' | wc -l)
    [[ "$count" -gt 0 ]] || die "No .deb files found in $debs_dir"

    info "Installing ${count} packages with dpkg..."
    dpkg -i "$debs_dir"/*.deb >/dev/null 2>&1 || {
        warn "dpkg reported issues, retrying configuration (offline)..."
        dpkg --configure -a >/dev/null 2>&1 || true
    }

    local audit_out
    audit_out=$(dpkg --audit 2>/dev/null || true)
    if [[ -n "$audit_out" ]]; then
        warn "Some packages are unpacked but NOT configured after the offline install:"
        printf '%s\n' "$audit_out" | grep -E '^\s+[a-z0-9][a-z0-9+.-]*\s' | sed 's/^/         /'
        warn "Typical cause: the bundle carries base-system packages newer than this host."
        warn "Fix (online host): apt-get install -f    |    (offline): dpkg --force-depends --configure <pkg>"
    fi

    # A packaged node_exporter in the bundle must not fight with an existing one
    if [[ "$NODE_EXPORTER_EXTERNAL" == "yes" ]]; then
        systemctl stop prometheus-node-exporter 2>/dev/null || true
        systemctl disable prometheus-node-exporter 2>/dev/null || true
    fi
}

#------------------------------------------------------------------------------
# Prometheus
#------------------------------------------------------------------------------
configure_prometheus() {
    step "Configuring Prometheus"

    mkdir -p "$DATA_DIR/prometheus" "$DATA_DIR/grafana"
    chown -R prometheus:prometheus "$DATA_DIR/prometheus"
    chmod 750 "$DATA_DIR/prometheus"

    local targets="'localhost:9100'"
    if [[ -n "$EXTRA_TARGETS" ]]; then
        local t
        IFS=',' read -ra _targets <<< "$EXTRA_TARGETS"
        for t in "${_targets[@]}"; do
            [[ -n "$t" ]] && targets+=", '${t}'"
        done
    fi

    local tmp_cfg; tmp_cfg=$(mktemp)
    cat > "$tmp_cfg" <<EOF
# Managed by install-monitoring.sh
global:
  scrape_interval: ${SCRAPE_INTERVAL}
  evaluation_interval: ${SCRAPE_INTERVAL}
  external_labels:
    monitor: 'prometheus'

scrape_configs:
  - job_name: 'prometheus'
    static_configs:
      - targets: ['localhost:${PROM_PORT}']

  - job_name: 'node'
    static_configs:
      - targets: [${targets}]
EOF

    if [[ "$INSTALL_ALERTMANAGER" == "yes" ]]; then
        cat >> "$tmp_cfg" <<EOF

rule_files:
  - /etc/prometheus/alert_rules.yml

alerting:
  alertmanagers:
    - static_configs:
        - targets: ['localhost:${ALERTMANAGER_PORT}']
EOF
    fi

    # Write the alert rules BEFORE 'promtool check config', because promtool
    # validates that every file listed in rule_files actually exists.
    if [[ "$INSTALL_ALERTMANAGER" == "yes" && "$SKIP_ALERT_RULES" == "no" ]]; then
        write_alert_rules_file
    fi

    if command -v promtool >/dev/null 2>&1; then
        promtool check config "$tmp_cfg" >/dev/null 2>&1 \
            || die "Generated prometheus.yml failed 'promtool check config'."
    fi
    install -m 0644 "$tmp_cfg" /etc/prometheus/prometheus.yml
    rm -f "$tmp_cfg"

    cat > /etc/default/prometheus <<EOF
# Managed by install-monitoring.sh
ARGS="--config.file=/etc/prometheus/prometheus.yml \
--storage.tsdb.path=${DATA_DIR}/prometheus \
--storage.tsdb.retention.time=${RETENTION} \
--web.listen-address=:${PROM_PORT} \
--web.enable-lifecycle"
EOF

    info "prometheus.yml written (scraping: prometheus + ${targets})"
}

write_alert_rules_file() {
    cat > /etc/prometheus/alert_rules.yml <<'RULES'
# Managed by install-monitoring.sh — basic Linux host alert rules.
# Thresholds are conservative defaults; tune them for your environment.
groups:
  - name: basic-linux-alerts
    rules:
      - alert: InstanceDown
        expr: up == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "实例失联 ({{ $labels.instance }})"
          description: "目标 {{ $labels.job }}/{{ $labels.instance }} 已超过 2 分钟无法抓取。"

      - alert: HighCPU
        expr: 100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 85
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "CPU 使用率过高 ({{ $labels.instance }})"
          description: "CPU 使用率 {{ $value | printf \"%.1f\" }}% 持续 10 分钟高于 85%。"

      - alert: HighMemory
        expr: (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100 > 90
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "内存使用率过高 ({{ $labels.instance }})"
          description: "内存使用率 {{ $value | printf \"%.1f\" }}% 高于 90%。"

      - alert: DiskSpaceLow
        expr: (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs"}) * 100 > 85
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "磁盘空间不足 ({{ $labels.instance }} {{ $labels.mountpoint }})"
          description: "挂载点 {{ $labels.mountpoint }} 已使用 {{ $value | printf \"%.1f\" }}%。"

      - alert: DiskAlmostFull
        expr: (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs"}) * 100 > 95
        for: 5m
        labels:
          severity: critical
        annotations:
          summary: "磁盘将满 ({{ $labels.instance }} {{ $labels.mountpoint }})"
          description: "挂载点 {{ $labels.mountpoint }} 已使用 {{ $value | printf \"%.1f\" }}%，请立即处理。"

      - alert: HighLoad
        expr: node_load1 / count by (instance) (node_cpu_seconds_total{mode="idle"}) > 2
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "系统负载过高 ({{ $labels.instance }})"
          description: "load1 / CPU 核数 = {{ $value | printf \"%.2f\" }}，持续 15 分钟高于 2。"
RULES
    if command -v promtool >/dev/null 2>&1; then
        promtool check rules /etc/prometheus/alert_rules.yml >/dev/null 2>&1 \
            || die "Generated alert_rules.yml failed 'promtool check rules'."
    fi
    info "Basic alert rules installed: /etc/prometheus/alert_rules.yml"
}

#------------------------------------------------------------------------------
# Grafana (systemd env overrides keep grafana.ini untouched)
#------------------------------------------------------------------------------
configure_grafana() {
    step "Configuring Grafana"

    if [[ -z "$GRAFANA_ADMIN_PASSWORD" ]]; then
        if [[ -f "$CRED_FILE" ]]; then
            GRAFANA_ADMIN_PASSWORD=$(sed -n 's/^GRAFANA_ADMIN_PASSWORD=//p' "$CRED_FILE" | sed -n '1p')
            info "Reusing existing Grafana admin password from $CRED_FILE"
        else
            GRAFANA_ADMIN_PASSWORD=$(gen_password)
            info "Generated a random Grafana admin password."
        fi
    fi
    ( umask 077; printf 'GRAFANA_ADMIN_USER=%s\nGRAFANA_ADMIN_PASSWORD=%s\n' \
        "$GRAFANA_ADMIN_USER" "$GRAFANA_ADMIN_PASSWORD" > "$CRED_FILE" )

    chown -R grafana:grafana "$DATA_DIR/grafana" 2>/dev/null || true

    install -d -m 0755 /etc/systemd/system/grafana-server.service.d
    cat > /etc/systemd/system/grafana-server.service.d/override.conf <<EOF
# Managed by install-monitoring.sh
[Service]
Environment=GF_PATHS_DATA=${DATA_DIR}/grafana
Environment=GF_PATHS_LOGS=/var/log/grafana
Environment=GF_SERVER_HTTP_PORT=${GRAFANA_PORT}
Environment=GF_SECURITY_ADMIN_USER=${GRAFANA_ADMIN_USER}
Environment=GF_SECURITY_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD}
Environment=GF_USERS_ALLOW_SIGN_UP=false
Environment=GF_ANALYTICS_REPORTING_ENABLED=false
Environment=GF_ANALYTICS_CHECK_FOR_UPDATES=false
Environment=GF_DATE_FORMATS_DEFAULT_TIMEZONE=${TIMEZONE}
EOF

    # Datasource provisioning
    install -d -m 0755 /etc/grafana/provisioning/datasources /etc/grafana/provisioning/dashboards
    cat > /etc/grafana/provisioning/datasources/prometheus.yml <<EOF
apiVersion: 1
datasources:
  - name: Prometheus
    uid: prometheus
    type: prometheus
    access: proxy
    url: http://localhost:${PROM_PORT}
    isDefault: true
    editable: false
    jsonData:
      timeInterval: ${SCRAPE_INTERVAL}
EOF

    if [[ "$INSTALL_ALERTMANAGER" == "yes" ]]; then
        cat > /etc/grafana/provisioning/datasources/alertmanager.yml <<EOF
apiVersion: 1
datasources:
  - name: Alertmanager
    uid: alertmanager
    type: alertmanager
    access: proxy
    url: http://localhost:${ALERTMANAGER_PORT}
    jsonData:
      implementation: prometheus
EOF
        info "Alertmanager datasource provisioned."
    fi

    # Dashboard provisioning
    mkdir -p "$DATA_DIR/grafana/dashboards"
    cat > /etc/grafana/provisioning/dashboards/default.yml <<EOF
apiVersion: 1
providers:
  - name: 'default'
    orgId: 1
    folder: 'Linux'
    type: file
    disableDeletion: false
    updateIntervalSeconds: 30
    allowUiUpdates: true
    options:
      path: ${DATA_DIR}/grafana/dashboards
EOF

    if [[ "$SKIP_DASHBOARD" == "no" ]]; then
        local src
        src=$(dirname "$(readlink -f "$0")")/dashboards/linux-basic.json
        if [[ -f "$src" ]]; then
            install -m 0644 "$src" "$DATA_DIR/grafana/dashboards/linux-basic.json"
            info "Bundled dashboard 'Linux 基础监控' provisioned."
        else
            warn "dashboards/linux-basic.json not found next to the script — skipping dashboard."
        fi
    fi
    chown -R grafana:grafana "$DATA_DIR/grafana" 2>/dev/null || true

    info "Grafana admin user: ${GRAFANA_ADMIN_USER} (password in ${CRED_FILE})"
}

#------------------------------------------------------------------------------
# Alertmanager + basic alert rules (optional)
#------------------------------------------------------------------------------
configure_alerting() {
    [[ "$INSTALL_ALERTMANAGER" == "yes" ]] || return 0
    step "Configuring Alertmanager and alert rules"

    # Alertmanager data on the persistent data volume
    mkdir -p "$DATA_DIR/alertmanager"
    chown -R prometheus:prometheus "$DATA_DIR/alertmanager"
    chmod 750 "$DATA_DIR/alertmanager"

    install -d -m 0755 /etc/systemd/system/prometheus-alertmanager.service.d
    cat > /etc/systemd/system/prometheus-alertmanager.service.d/override.conf <<EOF
# Managed by install-monitoring.sh
[Service]
ExecStart=
ExecStart=/usr/bin/prometheus-alertmanager \
  --config.file=/etc/prometheus/alertmanager.yml \
  --storage.path=${DATA_DIR}/alertmanager \
  --web.listen-address=:${ALERTMANAGER_PORT}
EOF

    # Minimal routing config: everything goes to the "example" receiver (noop)
    cat > /etc/prometheus/alertmanager.yml <<'EOF'
# Managed by install-monitoring.sh — replace receivers with your own
# (webhook / email / DingTalk / WeCom ...) to get real notifications.
global:
  resolve_timeout: 5m

route:
  group_by: ['alertname', 'instance']
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  receiver: 'default'

receivers:
  - name: 'default'
    webhook_configs:
      - url: 'http://localhost:5001/alert-hook'   # placeholder, harmless if unreachable
        send_resolved: true
EOF

    info "Alertmanager configured (port ${ALERTMANAGER_PORT}, data in ${DATA_DIR}/alertmanager)."
    warn "The default receiver is a placeholder webhook — edit /etc/prometheus/alertmanager.yml to add real notifications."
}

#------------------------------------------------------------------------------
# Keep the Grafana DB admin password in sync on re-runs.
# GF_SECURITY_ADMIN_PASSWORD only applies when the admin user is FIRST
# created; later runs must reset it via the grafana cli.
#------------------------------------------------------------------------------
sync_grafana_admin() {
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' \
        -u "${GRAFANA_ADMIN_USER}:${GRAFANA_ADMIN_PASSWORD}" \
        "http://localhost:${GRAFANA_PORT}/api/user" 2>/dev/null || echo 000)
    [[ "$code" == "200" ]] && return 0

    warn "Grafana admin credentials out of sync with the existing DB — resetting via grafana cli..."
    if [[ -d /usr/share/grafana ]]; then
        ( cd /usr/share/grafana && GF_PATHS_DATA="${DATA_DIR}/grafana" \
            ./bin/grafana cli admin reset-admin-password "$GRAFANA_ADMIN_PASSWORD" \
            >/dev/null 2>&1 ) || warn "grafana cli reset returned an error."
        # A restart clears brute-force login protection if earlier attempts failed
        systemctl restart grafana-server
        sleep 5
        code=$(curl -s -o /dev/null -w '%{http_code}' \
            -u "${GRAFANA_ADMIN_USER}:${GRAFANA_ADMIN_PASSWORD}" \
            "http://localhost:${GRAFANA_PORT}/api/user" 2>/dev/null || echo 000)
        [[ "$code" == "200" ]] && info "Grafana admin password re-synced." \
            || warn "Admin login still failing — check ${CRED_FILE} and try again in ~15 min (brute-force lock)."
    fi
}

#------------------------------------------------------------------------------
# AppArmor: allow the relocated data directories
#------------------------------------------------------------------------------
configure_apparmor() {
    command -v apparmor_parser >/dev/null 2>&1 || return 0

    local changed=0 profile local_file
    for profile in /etc/apparmor.d/usr.bin.prometheus /etc/apparmor.d/usr.share.grafana.bin.grafana; do
        [[ -f "$profile" ]] || continue
        local_file="/etc/apparmor.d/local/$(basename "$profile")"
        mkdir -p /etc/apparmor.d/local
        touch "$local_file"
        if ! grep -q "${DATA_DIR}/" "$local_file"; then
            {
                echo "# Managed by install-monitoring.sh"
                echo "${DATA_DIR}/** rwk,"
                echo "${DATA_DIR}/ r,"
            } >> "$local_file"
            apparmor_parser -r "$profile" 2>/dev/null || warn "Could not reload AppArmor profile: $profile"
            changed=1
        fi
    done
    [[ $changed -eq 1 ]] && info "AppArmor rules updated for ${DATA_DIR}." || true
}

#------------------------------------------------------------------------------
# Services
#------------------------------------------------------------------------------
start_services() {
    step "Starting services"
    systemctl daemon-reload

    local svcs=(prometheus grafana-server)
    [[ "$NODE_EXPORTER_EXTERNAL" == "yes" ]] || svcs+=(prometheus-node-exporter)
    [[ "$INSTALL_ALERTMANAGER" == "yes" ]] && svcs+=(prometheus-alertmanager)

    systemctl enable "${svcs[@]}" >/dev/null 2>&1 || true
    systemctl restart "${svcs[@]}"
    sync_grafana_admin

    local s
    for s in "${svcs[@]}"; do
        if service_active "$s"; then
            info "${s}: active"
        else
            err "${s}: FAILED"
            journalctl -u "$s" -n 15 --no-pager >&2 || true
            die "Service ${s} failed to start."
        fi
    done
}

#------------------------------------------------------------------------------
# Firewall
#------------------------------------------------------------------------------
configure_firewall() {
    [[ "$OPEN_FIREWALL" == "yes" ]] || { info "Firewall handling skipped (--no-firewall)."; return 0; }
    command -v ufw >/dev/null 2>&1 || { info "ufw not installed — nothing to do."; return 0; }
    ufw status 2>/dev/null | grep -q "Status: active" || { info "ufw inactive — nothing to do."; return 0; }

    step "Opening firewall ports"
    ufw allow "${PROM_PORT}/tcp" >/dev/null && info "ufw: ${PROM_PORT}/tcp allowed"
    ufw allow "${GRAFANA_PORT}/tcp" >/dev/null && info "ufw: ${GRAFANA_PORT}/tcp allowed"
}

#------------------------------------------------------------------------------
# Verification
#------------------------------------------------------------------------------
verify() {
    step "Verification"
    local failed=0

    if wait_http "http://localhost:${PROM_PORT}/-/healthy" 45; then
        info "Prometheus /-/healthy : OK"
    else
        err "Prometheus health endpoint not reachable"; failed=1
    fi

    if wait_http "http://localhost:${GRAFANA_PORT}/api/health" 45; then
        info "Grafana /api/health    : OK"
    else
        err "Grafana health endpoint not reachable"; failed=1
    fi

    if [[ "$INSTALL_ALERTMANAGER" == "yes" ]]; then
        if wait_http "http://localhost:${ALERTMANAGER_PORT}/-/healthy" 30; then
            info "Alertmanager /-/healthy  : OK"
        else
            err "Alertmanager health endpoint not reachable"; failed=1
        fi

        if curl -fsS "http://localhost:${PROM_PORT}/api/v1/rules" 2>/dev/null | grep -q '"InstanceDown"'; then
            info "Prometheus alert rules   : loaded"
        else
            warn "Alert rules not visible yet (may need one more evaluation cycle)"
        fi
    fi

    if [[ "$NODE_EXPORTER_EXTERNAL" == "no" ]]; then
        if curl -fsS "http://localhost:9100/metrics" >/dev/null 2>&1; then
            info "node_exporter :9100   : OK"
        else
            err "node_exporter :9100 not reachable"; failed=1
        fi
    else
        info "node_exporter         : external instance on :9100 (reused)"
    fi

    # Give Prometheus one scrape cycle, then check target health
    sleep 20
    local ups downs
    ups=$(curl -fsS "http://localhost:${PROM_PORT}/api/v1/targets?state=active" 2>/dev/null \
        | grep -o '"health":"up"' | wc -l || true)
    downs=$(curl -fsS "http://localhost:${PROM_PORT}/api/v1/targets?state=active" 2>/dev/null \
        | grep -o '"health":"down"' | wc -l || true)
    info "Scrape targets: ${ups} up, ${downs} down"
    [[ "$downs" -eq 0 ]] || warn "Some targets are down — check Targets page in Prometheus."

    local data_size
    data_size=$(du -sh "$DATA_DIR/prometheus" 2>/dev/null | cut -f1 || echo "?")
    info "Prometheus data on disk: ${data_size} (${DATA_DIR}/prometheus)"

    [[ $failed -eq 0 ]] || die "Verification failed — see $LOG_FILE and 'journalctl -u prometheus -u grafana-server'."
    return 0
}

#------------------------------------------------------------------------------
# Summary
#------------------------------------------------------------------------------
summary() {
    local ip
    ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    cat <<EOF

==============================================================
  Prometheus + Grafana 部署完成 (installer v${SCRIPT_VERSION})
==============================================================
  Prometheus : http://${ip}:${PROM_PORT}
  Grafana    : http://${ip}:${GRAFANA_PORT}
  node_exp   : http://${ip}:9100/metrics
$([[ "$INSTALL_ALERTMANAGER" == "yes" ]] && echo "  Alertmanager: http://${ip}:${ALERTMANAGER_PORT}" || true)

  Grafana 账号 : ${GRAFANA_ADMIN_USER}
  密码         : ${GRAFANA_ADMIN_PASSWORD}
                 （已保存到 ${CRED_FILE}，权限 600）

  数据目录     : ${DATA_DIR}/prometheus , ${DATA_DIR}/grafana
  保留期       : ${RETENTION}
  日志         : ${LOG_FILE}

  下一步：
    1. 登录 Grafana -> Dashboards -> Linux -> 「Linux 基础监控」
    2. 追加被监控机：重新执行本脚本并带 --extra-targets ip:9100
       或直接编辑 /etc/prometheus/prometheus.yml 后
       curl -X POST http://localhost:${PROM_PORT}/-/reload
==============================================================
EOF
}

#------------------------------------------------------------------------------
main() {
    step "Prometheus + Grafana installer v${SCRIPT_VERSION}"
    preflight
    install_packages
    configure_prometheus
    configure_grafana
    configure_alerting
    configure_apparmor
    start_services
    configure_firewall
    verify
    summary
}

main "$@"
