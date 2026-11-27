#!/usr/bin/env bash
#===============================================================================
# make-offline-package.sh
#
# Build an offline installation bundle for Prometheus + Grafana on Ubuntu 26.04.
# Script version: 1.0.2
#
# Run on an INTERNET-CONNECTED Ubuntu 26.04 machine with the SAME architecture
# as the target intranet server. The tarball contains every .deb required for a
# full install (Prometheus, node_exporter, Grafana and all dependencies), plus
# the bundled Grafana dashboard and SHA256 checksums.
#
# Usage:
#   sudo bash make-offline-package.sh
#   sudo bash make-offline-package.sh --output /root/offline-build
#
# Deploy:
#   copy the tar.gz to the target host, then:
#     sudo bash install-monitoring.sh --offline /path/to/bundle.tar.gz
#===============================================================================

set -Eeuo pipefail

C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'; C_RED='\033[0;31m'; C_OFF='\033[0m'
info() { printf "${C_GREEN}[INFO ]${C_OFF} %s\n" "$*"; }
warn() { printf "${C_YELLOW}[WARN ]${C_OFF} %s\n" "$*"; }
err()  { printf "${C_RED}[ERROR]${C_OFF} %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

UBUNTU_VERSION="26.04"
OUTPUT_DIR="$(pwd)"
WITH_ALERTMANAGER="no"
SEED_CACHE_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) OUTPUT_DIR="$2"; shift 2 ;;
        --alertmanager) WITH_ALERTMANAGER="yes"; shift ;;
        --seed-cache) SEED_CACHE_DIR="$2"; shift 2 ;;
        -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"

if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ "${VERSION_ID:-}" == "$UBUNTU_VERSION" ]] || \
        warn "Designed for Ubuntu ${UBUNTU_VERSION}; found ${PRETTY_NAME:-unknown}. Packages must match the TARGET host."
fi

WORK_DIR=$(mktemp -d /tmp/monitoring-offline.XXXXXX)
DEBS_DIR="${WORK_DIR}/debs"
mkdir -p "$DEBS_DIR/partial"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

#------------------------------------------------------------------------------
# 1. Repositories (Ubuntu archive + Grafana official)
#------------------------------------------------------------------------------
step_repo() { info "Configuring the Grafana apt repository on this build host..."; }
step_repo
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg >/dev/null 2>&1 \
    || die "Failed to download the Grafana GPG key — check internet access."
echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
    > /etc/apt/sources.list.d/grafana.list
apt-get update -qq

#------------------------------------------------------------------------------
# 2. Download the full dependency closure
#------------------------------------------------------------------------------
info "Downloading Prometheus, node_exporter, Grafana and ALL dependencies..."
# Empty Dir::State::status makes apt treat this build host as bare, so every
# dependency is downloaded instead of being skipped as "already installed".
: > "${WORK_DIR}/empty-status"

PKGS=(prometheus prometheus-node-exporter grafana)
[[ "$WITH_ALERTMANAGER" == "yes" ]] && PKGS+=(prometheus-alertmanager)

# Optional: pre-seed the download dir from a local cache (e.g. a host that
# already installed everything, or an apt cache from a faster mirror). apt
# verifies name/size/hash and only fetches what is missing or mismatched.
if [[ -n "$SEED_CACHE_DIR" ]]; then
    [[ -d "$SEED_CACHE_DIR" ]] || die "Seed cache dir not found: $SEED_CACHE_DIR"
    info "Seeding download dir from $SEED_CACHE_DIR ..."
    find "$SEED_CACHE_DIR" -maxdepth 1 -name '*.deb' -exec cp -n {} "$DEBS_DIR/" \;
    seeded=$(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l)
    info "Seeded ${seeded} packages (apt will still verify and fetch anything missing)."
fi
if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --download-only \
        -o Dir::State::status="${WORK_DIR}/empty-status" \
        -o Dir::Cache::archives="${DEBS_DIR}" \
        -o Dir::Cache::archives/partial="${DEBS_DIR}/partial" \
        "${PKGS[@]}"; then
    warn "'prometheus-node-exporter' may be unavailable; retrying without it."
    PKGS=(prometheus grafana)
    DEBIAN_FRONTEND=noninteractive apt-get install -y --download-only \
        -o Dir::State::status="${WORK_DIR}/empty-status" \
        -o Dir::Cache::archives="${DEBS_DIR}" \
        -o Dir::Cache::archives/partial="${DEBS_DIR}/partial" \
        "${PKGS[@]}"
fi

ls "$DEBS_DIR" | grep -q '^prometheus_' || die "Bundle is missing the prometheus package."
ls "$DEBS_DIR" | grep -q '^grafana_'    || die "Bundle is missing the grafana package."

#------------------------------------------------------------------------------
# Exclude core-system packages from the bundle.
#
# The dependency closure is resolved against the CURRENT repo snapshot, so on
# a host whose base system is older it may contain e.g. a newer systemd-
# resolved while the host's systemd stays behind (systemd itself is Essential
# and never downloaded). dpkg -i would then unpack but FAIL to configure it
# (version skew). Every bootable Ubuntu host already has these packages, so
# shipping them only creates risk.
#------------------------------------------------------------------------------
# Matches systemd*, lib*systemd*, lib*udev*, dbus*, lib*dbus* (incl. version
# suffixes like -1-3) plus libc6 — all guaranteed present on a bootable host.
EXCLUDE_RE='^(systemd[a-z0-9+~-]*|lib[a-z0-9+~-]*(systemd|udev|dbus)[a-z0-9+~-]*|udev|libc6|dbus[a-z0-9+~-]*)$'
excluded=0
for d in "$DEBS_DIR"/*.deb; do
    p=$(dpkg-deb -f "$d" Package 2>/dev/null || true)
    if [[ "$p" =~ $EXCLUDE_RE ]]; then
        rm -f "$d"
        excluded=$((excluded + 1))
    fi
done
if [[ $excluded -gt 0 ]]; then
    info "Excluded ${excluded} core-system package(s) (systemd/libc/dbus family) — already present on every Ubuntu host."
fi

#------------------------------------------------------------------------------
# 3. Bundle the dashboard so the offline host gets the same experience
#------------------------------------------------------------------------------
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
if [[ -f "${SCRIPT_DIR}/dashboards/linux-basic.json" ]]; then
    mkdir -p "${WORK_DIR}/dashboards"
    cp "${SCRIPT_DIR}/dashboards/linux-basic.json" "${WORK_DIR}/dashboards/"
else
    warn "dashboards/linux-basic.json not found next to this script — bundle will lack the dashboard."
fi

#------------------------------------------------------------------------------
# 4. Metadata + checksums + tarball
#------------------------------------------------------------------------------
cat > "${WORK_DIR}/BUNDLE-INFO.txt" <<EOF
Prometheus + Grafana offline installation bundle
  Created      : $(date '+%F %T')
  Target OS    : Ubuntu ${UBUNTU_VERSION}
  Architecture : $(dpkg --print-architecture)
  Packages     : prometheus, prometheus-node-exporter, grafana
  Note         : core-system packages (systemd/libc/dbus family) are excluded
                 on purpose to avoid version skew with the target host.
  Usage        : sudo bash install-monitoring.sh --offline /path/to/this.tar.gz
EOF

find "$DEBS_DIR" -maxdepth 1 -name '*.deb' -exec sha256sum {} \; > "${WORK_DIR}/SHA256SUMS"

BUNDLE_NAME="monitoring-offline-ubuntu${UBUNTU_VERSION}-$(dpkg --print-architecture)-$(date +%Y%m%d)"
mkdir -p "$OUTPUT_DIR"

info "Creating ${OUTPUT_DIR}/${BUNDLE_NAME}.tar.gz ..."
tar -czf "${OUTPUT_DIR}/${BUNDLE_NAME}.tar.gz" -C "$WORK_DIR" \
    --transform "s,^,${BUNDLE_NAME}/," BUNDLE-INFO.txt SHA256SUMS debs dashboards

( cd "$OUTPUT_DIR" && sha256sum "${BUNDLE_NAME}.tar.gz" > "${BUNDLE_NAME}.tar.gz.sha256" )

SIZE=$(du -h "${OUTPUT_DIR}/${BUNDLE_NAME}.tar.gz" | cut -f1)
DEB_COUNT=$(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l)
cat <<DONE

==============================================================
  Offline bundle ready!
==============================================================
  File      : ${OUTPUT_DIR}/${BUNDLE_NAME}.tar.gz
  Size      : ${SIZE}  (${DEB_COUNT} packages)
  Checksum  : ${OUTPUT_DIR}/${BUNDLE_NAME}.tar.gz.sha256

  Next steps:
    1. Copy the .tar.gz to the intranet host.
    2. Verify:  sha256sum -c ${BUNDLE_NAME}.tar.gz.sha256
    3. Install: sudo bash install-monitoring.sh --offline ${BUNDLE_NAME}.tar.gz
==============================================================
DONE
