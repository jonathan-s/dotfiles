#!/bin/sh
# tailscale.sh — put the router on a tailnet and advertise the LAN.
#
# Runs ON THE ROUTER, as root, like router-dns.sh:
#
#   scp tailscale.sh root@$LAN_ROUTER_IP:/tmp/
#   ssh -t root@$LAN_ROUTER_IP 'sh /tmp/tailscale.sh'
#
# GL.iNet firmware owns this feature outright. The Web Admin Panel only ever
# calls /usr/bin/gl_tailscale, which builds the entire
# `tailscale up --reset --accept-routes … --accept-dns=false` from
# /etc/config/tailscale, installs the tailscale0 firewall section, the policy
# routes and the MagicDNS forward, then drives /etc/init.d/tailscale. Anything
# set by hand with `tailscale up`/`tailscale set` is reset the next time the
# panel touches it.
#
# So this writes the same UCI the panel writes and asks that wrapper to apply
# it. What the script sets therefore survives a restart, a reboot and the next
# visit to the panel, and the firewall, MTU and DNS logic stays where GL.iNet
# tested it.
#
# There is deliberately no fallback for firmware without the wrapper. The
# upstream package needs an unmanaged network interface, a firewall zone and
# two forwardings before it routes anything, and a wrong zone costs the whole
# LAN rather than one service. The script prints the upstream steps instead of
# guessing at them.
#
# Values, all optional, from the environment:
#   TS_AUTHKEY_FILE   file holding a pre-auth key; logs in without a browser
#   TS_AUTHKEY        the same key inline (it lands in argv — prefer the file)
#   TS_ADVERTISE_LAN  1 (default): advertise the LAN subnet to the tailnet
#   TS_ADVERTISE_WAN  0 (default): advertise the WAN subnet
#   TS_EXIT_NODE      tailnet IP of an exit node to route through
#
# Idempotent: an option already at the wanted value is left alone, and a run
# with nothing to change does not restart the daemon.

set -eu

mode=apply
for arg in "$@"; do
	case $arg in
		--dry-run) mode=dry-run ;;
		-h | --help)
			sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		*)
			echo "tailscale.sh: unknown option: $arg" >&2
			exit 2
			;;
	esac
done

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() { printf '%b[INFO]%b  %s\n' "$CYAN" "$NC" "$*"; }
ok()   { printf '%b[OK]%b    %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[WARN]%b  %s\n' "$YELLOW" "$NC" "$*"; }

# ─── 0. Preconditions ────────────────────────────────────────────────────────
[ "$(id -u)" = 0 ] || {
	echo "Must run as root on the router." >&2
	exit 1
}
command -v uci > /dev/null 2>&1 || {
	echo "uci not found — this script targets OpenWrt routers." >&2
	exit 1
}

if [ ! -x /usr/bin/gl_tailscale ]; then
	warn "No /usr/bin/gl_tailscale: this is not GL.iNet firmware."
	warn "Nothing was changed. The upstream tailscale package needs, in order:"
	cat <<'EOF'
  1. opkg update && opkg install tailscale        (apk add tailscale on 25.12+)
  2. uci set network.tailscale=interface
     uci set network.tailscale.proto='none'
     uci set network.tailscale.device='tailscale0'
  3. a `tailscale` firewall zone covering that interface, input/output/forward
     ACCEPT and masquerading on, plus forwardings to and from `lan`
  4. /etc/init.d/tailscale enable && /etc/init.d/tailscale start
  5. tailscale up --advertise-routes=<LAN_SUBNET> --accept-routes --accept-dns=false
EOF
	exit 1
fi

ADVERTISE_LAN=${TS_ADVERTISE_LAN:-1}
ADVERTISE_WAN=${TS_ADVERTISE_WAN:-0}
EXIT_NODE=${TS_EXIT_NODE:-}

# apply runs the write it is given, or prints it in a dry run, so the whole
# option-writing section reads the same either way.
apply() {
	if [ "$mode" = dry-run ]; then
		printf '  would: %s\n' "$*"
	else
		"$@"
	fi
}

changed=0
set_opt() { # uci path value
	current=$(uci -q get "$1" 2> /dev/null || true)
	if [ "$current" = "$2" ]; then
		echo "  already: $1='$2'"
	else
		echo "  setting: $1='$2'"
		apply uci set "$1=$2"
		changed=1
	fi
}

# ─── 1. Settings ─────────────────────────────────────────────────────────────
info "Writing the settings the panel writes (Applications -> Tailscale)..."
set_opt tailscale.settings.enabled 1
set_opt tailscale.settings.lan_enabled "$ADVERTISE_LAN"
set_opt tailscale.settings.wan_enabled "$ADVERTISE_WAN"
# Only when asked: an empty exit_node_ip is the panel's "no exit node", so
# writing it would change behaviour the caller never mentioned.
if [ -n "$EXIT_NODE" ]; then
	set_opt tailscale.settings.exit_node_ip "$EXIT_NODE"
fi

if [ "$changed" = 1 ]; then
	apply uci commit tailscale
else
	ok "settings already correct."
fi

if [ "$mode" = dry-run ]; then
	apply /usr/bin/gl_tailscale restart
	ok "Dry run: nothing was changed."
	exit 0
fi

# ─── 2. Apply through the wrapper ────────────────────────────────────────────
# The wrapper, not init.d: it starts the daemon, advertises the routes, sets up
# the firewall section and the MagicDNS forward in one pass.
info "Applying through the GL wrapper (gl_tailscale restart)..."
/usr/bin/gl_tailscale restart > /dev/null 2>&1 || true

# ─── 3. Log in ───────────────────────────────────────────────────────────────
# `tailscale status --json` prints one compact JSON line, so a sed with a
# non-greedy field is enough and this needs no jsonfilter.
ts_json() { timeout 10 tailscale status --json 2> /dev/null || true; }
json_string() { # field
	ts_json | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -n1
}
json_routes() {
	ts_json | sed -n 's/.*"PrimaryRoutes":\[\([^]]*\)\].*/\1/p' |
		tr ',' '\n' | sed 's/"//g' | sed '/^$/d'
}

state=$(json_string BackendState)
if [ "$state" = Running ]; then
	ok "daemon running and logged in."
else
	# The wrapper runs `up --reset … --timeout 3s` with its output discarded,
	# so a node that has never logged in simply sits in NeedsLogin and the
	# panel shows a bind link. Finish the login here instead.
	warn "tailnet login pending (state: ${state:-unknown})."

	key=
	if [ -n "${TS_AUTHKEY_FILE:-}" ]; then
		[ -r "$TS_AUTHKEY_FILE" ] || {
			echo "TS_AUTHKEY_FILE is not readable: $TS_AUTHKEY_FILE" >&2
			exit 1
		}
		key="file:$TS_AUTHKEY_FILE"
	elif [ -n "${TS_AUTHKEY:-}" ]; then
		key=$TS_AUTHKEY
	fi

	if [ -n "$key" ]; then
		info "Logging in with the auth key..."
		# No --reset: the wrapper's address and route flags must stay as it
		# set them, and `up` only touches the flags it is given.
		tailscale up --auth-key="$key" --timeout=90s || warn "login did not complete."
	else
		info "Logging in interactively — open the URL below within 90s:"
		tailscale up --timeout=90s || warn "login did not complete."
	fi

	# Re-apply so the wrapper's view (routes, masquerading, MagicDNS) is the
	# last thing that wrote, not our bare `up`.
	/usr/bin/gl_tailscale restart > /dev/null 2>&1 || true
fi

# ─── 4. Verify ───────────────────────────────────────────────────────────────
state=$(json_string BackendState)
if [ "$state" = Running ]; then
	ok "BackendState: Running"
else
	warn "BackendState: ${state:-unknown} — check with: uci show tailscale; tailscale status"
fi

ip4=$(tailscale ip -4 2> /dev/null | head -n1 || true)
if [ -n "$ip4" ]; then
	ok "tailnet address: $ip4"
else
	warn "No tailnet address yet."
fi

routes=$(json_routes)
if [ -n "$routes" ]; then
	info "Advertised routes:"
	printf '  %s\n' "$routes"
	printf '%s\n' "  Approve them once, or they stay inactive:" \
		"  https://login.tailscale.com/admin/machines -> this router -> Edit route settings"
fi

# ─── 5. What is left ─────────────────────────────────────────────────────────
printf '\n%s\n' "Done. The setting lives in /etc/config/tailscale, so it survives a reboot;"
printf '%s\n' "re-run this script after a factory reset instead of clicking through the panel."
printf '%s\n' ""
printf '%s\n' "Two things worth knowing:"
printf '%s\n' "  - GL.iNet's wrapper also points a MagicDNS forward and the dnsmasq search"
printf '%s\n' "    domain at the tailnet. If router-dns.sh's wildcard domain stops resolving,"
printf '%s\n' "    check uci show dhcp | grep domain."
printf '%s\n' "  - GL.iNet says not to run Tailscale alongside the OpenVPN client, the"
printf '%s\n' "    WireGuard client, GoodCloud site-to-site, ZeroTier or AstroWarp."
