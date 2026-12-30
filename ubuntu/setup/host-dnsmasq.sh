#!/usr/bin/env bash
# host-dnsmasq.sh — wildcard DNS for the LAN domains, served by this server.
#
# Writes /etc/dnsmasq.conf from the host values, installs a systemd drop-in so
# dnsmasq starts after docker0 exists (it binds 172.17.0.1) and restarts on
# failure, then enables and restarts dnsmasq.
#
#   sudo bash ubuntu/setup/host-dnsmasq.sh
#
# Values come from .env at the repo root via ubuntu/lib/host.sh (gitignored),
# because this repository is public:
#
#   repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
#   . "$repo/ubuntu/lib/host.sh"
#
# Idempotent: files are only replaced when their content differs, and dnsmasq
# is restarted only when a file changed or the service is not active.

set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
# shellcheck source=/dev/null  # gitignored, machine-local
. "$repo/ubuntu/lib/host.sh"

DNSMASQ_CONF=/etc/dnsmasq.conf
DROPIN_DIR=/etc/systemd/system/dnsmasq.service.d
DROPIN_FILE=$DROPIN_DIR/docker.conf

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }

[ "$(id -u)" = 0 ] || {
	warn "host-dnsmasq.sh: run this as root"
	exit 1
}

command -v dnsmasq > /dev/null 2>&1 || {
	warn "dnsmasq not installed — run ubuntu/apt/packages.sh first."
	exit 1
}

changed=0

# ─── 1. /etc/dnsmasq.conf ────────────────────────────────────────────────────
# Wildcard DNS: anything.<LAN_DOMAIN> or <PUBLIC_DOMAIN> resolves to this
# server. 172.17.0.1 is docker0, included so containers using the default
# bridge can resolve these names too. bind-interfaces keeps dnsmasq on these
# addresses only, so it can coexist with systemd-resolved's 127.0.0.53 stub.

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

cat > "$tmp" <<EOF
# dnsmasq configuration for wildcard LAN DNS
# Managed by ubuntu/setup/host-dnsmasq.sh — do not edit manually

# Listen on loopback, LAN interface, and Docker bridge so containers can
# resolve internal names
listen-address=127.0.0.1,${LAN_SERVER_IP},172.17.0.1

# Don't forward these domains to upstream DNS
local=/${LAN_DOMAIN}/
local=/${PUBLIC_DOMAIN}/

# Wildcard: anything.<domain> → this server
address=/${LAN_DOMAIN}/${LAN_SERVER_IP}
address=/${PUBLIC_DOMAIN}/${LAN_SERVER_IP}

# Upstream DNS for everything else
server=8.8.8.8
server=8.8.4.4

bind-interfaces
EOF

if ! test_output=$(dnsmasq --test -C "$tmp" 2>&1); then
	warn "dnsmasq config check failed: $test_output"
	exit 1
fi

if cmp -s "$tmp" "$DNSMASQ_CONF"; then
	ok "$DNSMASQ_CONF already correct."
else
	info "Writing $DNSMASQ_CONF..."
	install -m 644 "$tmp" "$DNSMASQ_CONF"
	changed=1
	ok "$DNSMASQ_CONF written."
fi

# ─── 2. systemd drop-in ──────────────────────────────────────────────────────
# dnsmasq binds 172.17.0.1 (docker0). On a cold boot it can start before
# docker.service creates that interface and fail with "Cannot assign requested
# address"; wait for docker and restart on failure instead.

info "Ensuring dnsmasq systemd drop-in..."
mkdir -p "$DROPIN_DIR"
cat > "$tmp" <<'EOF'
[Unit]
After=docker.service
Wants=docker.service

[Service]
Restart=on-failure
EOF

if cmp -s "$tmp" "$DROPIN_FILE"; then
	ok "dnsmasq drop-in already correct."
else
	install -m 644 "$tmp" "$DROPIN_FILE"
	systemctl daemon-reload
	changed=1
	ok "dnsmasq drop-in written."
fi

# ─── 3. Enable, start or reload ──────────────────────────────────────────────

systemctl enable dnsmasq > /dev/null 2>&1

if [ "$changed" = 1 ] || ! systemctl is-active --quiet dnsmasq; then
	info "Restarting dnsmasq..."
	systemctl restart dnsmasq
	ok "dnsmasq restarted."
else
	ok "dnsmasq already running."
fi

systemctl is-active --quiet dnsmasq || {
	warn "dnsmasq is not active after restart — check: journalctl -u dnsmasq"
	exit 1
}

printf '\n%s\n' "Done. Wildcard DNS for *.${LAN_DOMAIN} and *.${PUBLIC_DOMAIN} → ${LAN_SERVER_IP}."
