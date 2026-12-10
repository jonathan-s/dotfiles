#!/bin/sh
# router-dns.sh — wildcard LAN DNS on an OpenWrt router.
#
# Runs ON THE ROUTER, as root, not on the server: it edits the router's UCI
# config, which is where dnsmasq lives once you want every device on the LAN to
# resolve *.your-domain to the server.
#
# The addresses and domains are supplied by the caller, because this file is in
# a public repository. On the server they come from .env at the repo root,
# which is gitignored:
#
#   . .env
#   scp -O router-dns.sh root@$ROUTER_IP:/tmp/ && \      # -O: no sftp-server
#       ssh root@$ROUTER_IP "ROUTER_IP=$ROUTER_IP LAN_SERVER_IP=$LAN_SERVER_IP \
#           LAN_DOMAIN=$LAN_DOMAIN PUBLIC_DOMAIN=$PUBLIC_DOMAIN sh /tmp/router-dns.sh"
#
# Add ROUTER_DNS_TAILNET=1 to the remote command to let dnsmasq answer queries
# arriving over Tailscale too (step 4).
#
# Idempotent: safe to re-run, and it leaves unrelated router settings alone.
# Verified against GL.iNet 4.11 (GL-MT6000): wildcards are added as `address`
# entries only, and a dnsmasq that fails to come back up is rolled back.

set -eu

: "${ROUTER_IP:?set ROUTER_IP to the router address}"
: "${LAN_SERVER_IP:?set LAN_SERVER_IP to the server address}"
: "${LAN_DOMAIN:?set LAN_DOMAIN to the LAN domain, e.g. home.example.lan}"
: "${PUBLIC_DOMAIN:?set PUBLIC_DOMAIN to the dokku domain}"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() { printf '%b[INFO]%b  %s\n' "$CYAN" "$NC" "$*"; }
ok()   { printf '%b[OK]%b    %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[WARN]%b  %s\n' "$YELLOW" "$NC" "$*"; }

# The dnsmasq search domain is the last label of the LAN domain.
DOMAIN_SUFFIX=${LAN_DOMAIN#*.}

# ─── 0. Preconditions ────────────────────────────────────────────────────────
command -v uci > /dev/null 2>&1 || {
	echo "uci not found — this script targets OpenWrt routers." >&2
	exit 1
}
[ "$(id -u)" = 0 ] || {
	echo "Must run as root on the router." >&2
	exit 1
}

# list_has checks whether a UCI list already contains a value. It reads the
# option directly instead of grepping `uci show`, so the comparison is exact and
# can never match a different section's option.
list_has() { # section option value
	uci -q get "${1}.${2}" 2> /dev/null | tr ' ' '\n' | grep -qxF "$3"
}
add_list() { # section option value
	if list_has "$1" "$2" "$3"; then
		echo "  already present: $2: $3"
	else
		uci add_list "${1}.${2}=${3}" > /dev/null
		echo "        adding:      $2: $3"
	fi
}

# ─── 1. dnsmasq local search domain ──────────────────────────────────────────
info "Setting the dnsmasq search domain to '$DOMAIN_SUFFIX'..."
uci set "dhcp.@dnsmasq[0].domain=$DOMAIN_SUFFIX"
ok "dnsmasq domain set to '$DOMAIN_SUFFIX'."

# ─── 2. Wildcard DNS for the LAN and public domains ─────────────────────────
# `address=/domain/ip` already answers every name in the domain locally, so
# `local=/domain/` entries add nothing — and on GL.iNet firmware they are
# actively harmful: the generator joins the whole `local` UCI list with spaces
# onto one line,
#
#     local=/lan/ /home.example.lan/ /home.example.com/
#
# which dnsmasq rejects ("error at line 15"), so it never starts and the entire
# LAN loses DNS. `address` entries are emitted one per line and are safe.
info "Ensuring *.$LAN_DOMAIN and *.$PUBLIC_DOMAIN resolve to $LAN_SERVER_IP..."
add_list 'dhcp.@dnsmasq[0]' address "/$LAN_DOMAIN/$LAN_SERVER_IP"
add_list 'dhcp.@dnsmasq[0]' address "/$PUBLIC_DOMAIN/$LAN_SERVER_IP"
ok "Wildcard entries ensured."

# ─── 3. Advertise the router as DNS to DHCP clients ─────────────────────────
info "Making LAN DHCP advertise $ROUTER_IP as DNS (option 6)..."
add_list 'dhcp.lan' dhcp_option "6,$ROUTER_IP"
ok "DHCP DNS advertisement ensured."

dnsmasq_running() { pgrep -f dnsmasq > /dev/null 2>&1; }

# A config dnsmasq cannot parse leaves DNS down for every client, so keep the
# pre-change file and undo the change when verification fails.
rollback() { # reason
	warn "$1"
	if [ -z "$DHCP_BACKUP" ] || [ ! -f "$DHCP_BACKUP" ]; then
		echo "No backup available — restore /etc/config/dhcp by hand." >&2
		exit 1
	fi
	info "Rolling back to the pre-change dhcp config..."
	cp "$DHCP_BACKUP" /etc/config/dhcp
	uci commit dhcp
	/etc/init.d/dnsmasq restart > /dev/null 2>&1
	sleep 2
	if dnsmasq_running; then
		ok "Rolled back; dnsmasq is running again."
	else
		warn "dnsmasq still down after rollback — check it by hand."
	fi
	exit 1
}

# ─── 4. Serve the same names to the tailnet ─────────────────────────────────
# dnsmasq runs with `local-service` (localservice='1'), which answers only
# hosts on a directly attached subnet. tailscale0 is a /32, so a peer's 100.x
# source is never on it and its queries are refused: the wildcards above then
# resolve on the LAN and nowhere else, which looks like "Tailscale DNS is
# broken" from a laptop.
#
# Dropping local-service does not make this an open resolver — the wan zone is
# input DROP, so nothing from the internet arrives — and the wildcards stay
# private. What does change: guest and IoT clients can resolve LAN names as
# well (they still cannot route to them).
#
# Opt-in, because it changes who the resolver answers:
#   ROUTER_DNS_TAILNET=1 sh router-dns.sh
if [ "$(uci -q get dhcp.@dnsmasq[0].localservice || echo 0)" = 1 ]; then
	if [ "${ROUTER_DNS_TAILNET:-0}" = 1 ]; then
		info "Letting dnsmasq answer tailnet clients (localservice off)..."
		uci set dhcp.@dnsmasq[0].localservice=0
		ok "dnsmasq will answer queries that arrive over the tailnet."
	else
		warn "localservice=1: these names resolve on the LAN only."
		warn "For the tailnet, re-run with ROUTER_DNS_TAILNET=1 (safe: wan input is DROP)."
	fi
fi

# ─── 5. Backup, commit and restart ───────────────────────────────────────────
DHCP_BACKUP=
if [ -f /etc/config/dhcp ]; then
	DHCP_BACKUP=/tmp/dhcp.pre-router-dns.$$
	cp /etc/config/dhcp "$DHCP_BACKUP"
fi

info "Committing UCI config and restarting dnsmasq..."
uci commit dhcp
/etc/init.d/dnsmasq restart > /dev/null 2>&1
sleep 2

if dnsmasq_running; then
	ok "dnsmasq restarted."
else
	logread 2> /dev/null | grep -i 'dnsmasq.*\(error\|FAILED\)' | tail -n3
	rollback "dnsmasq is not running after the restart."
fi

# ─── 6. Verify ───────────────────────────────────────────────────────────────
# Query the router's own address: GL.iNet's dnsmasq runs with bind-dynamic and
# local-service, so it does not answer on 127.0.0.1 even when it is healthy.
info "Verifying wildcard DNS via $ROUTER_IP..."
LOCAL=$(dig +short "test.$LAN_DOMAIN" "@$ROUTER_IP" 2> /dev/null | tail -n1)
if [ "$LOCAL" = "$LAN_SERVER_IP" ]; then
	ok "test.$LAN_DOMAIN → $LOCAL"
else
	rollback "Wildcard check failed: got '$LOCAL', expected $LAN_SERVER_IP."
fi

info "Verifying external DNS..."
EXTERNAL=$(dig +short example.com "@$ROUTER_IP" 2> /dev/null | tail -n1)
if [ -n "$EXTERNAL" ]; then
	ok "External DNS working (example.com → $EXTERNAL)"
else
	warn "External DNS not resolving — check upstream WAN DNS (unrelated to this change)."
fi

printf '\n%s\n' "Done. Clients pick up $ROUTER_IP as DNS when their DHCP lease renews."
