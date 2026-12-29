#!/usr/bin/env bash
# hardening.sh — harden this Ubuntu box: sshd, firewall, fail2ban, journal, updates.
#
#   sudo bash ubuntu/setup/hardening.sh             apply
#   sudo bash ubuntu/setup/hardening.sh --check     report drift, change nothing
#   sudo bash ubuntu/setup/hardening.sh --dry-run   print what would be done
#
# The config files are tracked under ubuntu/etc/ (mirroring /etc) and copied
# into place:
#   /etc/ssh/sshd_config.d/10-hardening.conf
#   /etc/fail2ban/jail.local
#   /etc/systemd/journald.conf.d/50-persistent.conf
#   /etc/apt/apt.conf.d/51-unattended-upgrades-hardening
# It also configures:
#   ufw default-deny rules and the ports this box serves
#   ufw-docker's DOCKER-USER rules (pinned download with a sha256 check)
#
# Host-agnostic: one script serves the home server and the internet-facing box.
# Nothing hard-codes a network; host values come from .env via ubuntu/lib/host.sh
# and the tailnet rules are added only when tailscale0 exists. Reboot policy is
# manual: --check reports a pending reboot, nothing here reboots.
#
# Idempotent: a second run changes nothing. --check never writes, never enables
# ufw and never restarts a unit.
#
# Needs ufw, nftables and fail2ban from ubuntu/apt/packages.sh.

set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)

mode=apply
for arg in "$@"; do
	case $arg in
		--check) mode=check ;;
		--dry-run) mode=dry-run ;;
		-h | --help)
			sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		*)
			echo "hardening.sh: unknown option: $arg" >&2
			exit 2
			;;
	esac
done

# shellcheck source=/dev/null  # gitignored, machine-local
. "$repo/ubuntu/lib/host.sh"

[ "$(id -u)" = 0 ] || {
	echo "hardening: run this as root" >&2
	exit 1
}

if ! host_check > /dev/null 2>&1; then
	host_check || true
	exit 1
fi

id "$LOGIN_USER" > /dev/null 2>&1 || {
	echo "hardening: LOGIN_USER '$LOGIN_USER' does not exist" >&2
	exit 1
}

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
section() { echo -e "\n${GREEN}══ $* ══${NC}"; }

drift=0
problem() { drift=1; }

missing=
for cmd in ufw nft fail2ban-client; do
	command -v "$cmd" > /dev/null 2>&1 || missing="$missing $cmd"
done
if [ -n "$missing" ]; then
	if [ "$mode" = check ]; then
		warn "drift: missing packages:$missing"
		echo "hardening: drift" >&2
		exit 1
	fi
	echo "hardening: missing packages:$missing (run: sudo bash ubuntu/apt/packages.sh)" >&2
	exit 1
fi

wrote=''

want_file() { # path mode content
	local path=$1 perm=$2 want=$3
	if [ -f "$path" ] && [ "$(cat "$path")" = "$want" ]; then
		ok "$path"
		return 0
	fi
	if [ "$mode" = check ]; then
		warn "drift: $path is missing or differs"
		problem
		return 0
	fi
	if [ "$mode" = dry-run ]; then
		info "would write $path"
		return 0
	fi
	mkdir -p "$(dirname "$path")"
	printf '%s\n' "$want" > "$path"
	chmod "$perm" "$path"
	ok "wrote $path"
	wrote="$wrote $path"
}

# ─── tracked config files ────────────────────────────────────────────────────
# The files live under ubuntu/etc/ mirroring /etc. render substitutes the few
# values that come from the machine (.env, local apt lists); all else is copied
# verbatim.
etc_src="$repo/ubuntu/etc"

render() { # path relative to ubuntu/etc and /etc
	local rel=$1
	case $rel in
		ssh/sshd_config.d/10-hardening.conf)
			sed "s|@LOGIN_USER@|$LOGIN_USER|g" "$etc_src/$rel"
			;;
		apt/apt.conf.d/51-unattended-upgrades-hardening)
			while IFS= read -r line; do
				if [ "$line" = '@THIRD_PARTY_ORIGINS@' ]; then
					apt_origins | sed 's/^/\t/'
				else
					printf '%s\n' "$line"
				fi
			done < "$etc_src/$rel"
			;;
		*)
			cat "$etc_src/$rel"
			;;
	esac
}

# ─── sshd ────────────────────────────────────────────────────────────────────
# One drop-in instead of edits to the main file: sshd_config.d is read in
# lexical order and the first value for a keyword wins, so 10- sorts before
# cloud-init's 50-cloud-init.conf. Socket activation re-reads it per connection,
# so no restart is needed.
section "sshd"
want_file /etc/ssh/sshd_config.d/10-hardening.conf 0644 "$(render ssh/sshd_config.d/10-hardening.conf)"

keys="$(getent passwd "$LOGIN_USER" | cut -d: -f6)/.ssh/authorized_keys"
if [ -s "$keys" ]; then
	ok "authorized_keys present for $LOGIN_USER"
else
	warn "no $keys — add a key before relying on key-only SSH"
	if [ "$mode" = check ]; then problem; fi
fi

# ─── fail2ban ────────────────────────────────────────────────────────────────
section "fail2ban"
want_file /etc/fail2ban/jail.local 0644 "$(render fail2ban/jail.local)"

case " $wrote " in
	*" /etc/fail2ban/jail.local "*)
		if fail2ban-client -t > /dev/null 2>&1; then
			systemctl enable --now fail2ban > /dev/null 2>&1 || true
			if systemctl restart fail2ban; then
				ok "fail2ban restarted"
			else
				warn "fail2ban restart failed"
			fi
		else
			warn "fail2ban-client -t failed — check /etc/fail2ban/jail.local"
		fi
		;;
esac

# ─── journald ────────────────────────────────────────────────────────────────
section "journald"
want_file /etc/systemd/journald.conf.d/50-persistent.conf 0644 "$(render systemd/journald.conf.d/50-persistent.conf)"

case " $wrote " in
	*" /etc/systemd/journald.conf.d/50-persistent.conf "*)
		if systemctl restart systemd-journald; then
			ok "systemd-journald restarted"
		else
			warn "systemd-journald restart failed"
		fi
		;;
esac

# ─── unattended upgrades ─────────────────────────────────────────────────────
# Third-party repos are not in the distro's allow-list, so docker-ce and
# tailscale would never be upgraded unattended. Discover the origin from the
# local apt lists instead of guessing: Origin and Codename/Suite from each
# repo's InRelease. Own file so 50unattended-upgrades stays untouched.
section "unattended upgrades"
apt_origins() {
	local file origin suite
	for file in /var/lib/apt/lists/*_InRelease /var/lib/apt/lists/*_Release; do
		[ -f "$file" ] || continue
		origin=$(sed -n 's/^Origin: //p' "$file" | head -n1)
		case $origin in
			Docker | Tailscale) ;;
			*) continue ;;
		esac
		suite=$(sed -n 's/^Codename: //p' "$file" | head -n1)
		if [ -z "$suite" ]; then
			suite=$(sed -n 's/^Suite: //p' "$file" | head -n1)
		fi
		[ -n "$suite" ] || continue
		printf '"%s:%s";\n' "$origin" "$suite"
	done | sort -u
}

want_file /etc/apt/apt.conf.d/51-unattended-upgrades-hardening 0644 "$(render apt/apt.conf.d/51-unattended-upgrades-hardening)"

# ─── ufw-docker ──────────────────────────────────────────────────────────────
# Docker publishes ports by DNAT in prerouting, before INPUT, so ufw cannot see
# them. ufw-docker inserts a DOCKER-USER block into /etc/ufw/after.rules that
# sends forwarded traffic through ufw's forward chain, plus a oneshot service
# that re-applies the rules after Docker restarts. Pinned to a commit and
# verified by sha256.
section "ufw-docker"
UFW_DOCKER_COMMIT=020a8699f95592561f254d8d4ad1bb40d401dfc7
UFW_DOCKER_SHA256=643e56b080567c567b4aa28650196849b2a2da5dd0473fd3e5216b0886035ab0
UFW_DOCKER_URL="https://raw.githubusercontent.com/chaifeng/ufw-docker/$UFW_DOCKER_COMMIT/ufw-docker"

ufw_docker_present() {
	[ -x /usr/local/bin/ufw-docker ] || return 1
	[ "$(sha256sum /usr/local/bin/ufw-docker | awk '{print $1}')" = "$UFW_DOCKER_SHA256" ] || return 1
	grep -q '^# BEGIN UFW AND DOCKER' /etc/ufw/after.rules 2> /dev/null || return 1
	systemctl is-enabled --quiet ufw-docker 2> /dev/null || return 1
}

if [ "$mode" = check ]; then
	if ufw_docker_present; then
		ok "ufw-docker present and its DOCKER-USER block installed"
	else
		warn "drift: ufw-docker missing, outdated, or its DOCKER-USER block absent"
		problem
	fi
elif ufw_docker_present; then
	ok "ufw-docker up to date"
elif [ "$mode" = dry-run ]; then
	info "would install ufw-docker $UFW_DOCKER_COMMIT and its DOCKER-USER block"
else
	tmp=$(mktemp)
	if ! curl -fsSL "$UFW_DOCKER_URL" -o "$tmp"; then
		rm -f "$tmp"
		echo "hardening: could not download ufw-docker from $UFW_DOCKER_URL" >&2
		exit 1
	fi
	got=$(sha256sum "$tmp" | awk '{print $1}')
	if [ "$got" != "$UFW_DOCKER_SHA256" ]; then
		rm -f "$tmp"
		echo "hardening: ufw-docker checksum mismatch (got $got)" >&2
		exit 1
	fi
	install -m 0755 "$tmp" /usr/local/bin/ufw-docker
	rm -f "$tmp"
	/usr/local/bin/ufw-docker install > /dev/null
	/usr/local/bin/ufw-docker install-service > /dev/null 2>&1 || warn "ufw-docker install-service failed"
	ok "installed ufw-docker $UFW_DOCKER_COMMIT"
fi

# ─── ufw ─────────────────────────────────────────────────────────────────────
# Interface-agnostic rules: 22/80/443 are open on both boxes (the home server is
# behind NAT, the internet box is not). Tailnet-only rules are added only when
# tailscale0 exists, so they appear on their own the day the box joins a
# tailnet. Container traffic reaches the forward chain through ufw-docker, and
# only 80/443 are allowed through it.
section "ufw"

check_added() { # pattern description
	if printf '%s\n' "$added" | grep -qE -- "$1"; then
		ok "$2"
	else
		warn "drift: $2"
		problem
	fi
}

ufw_check() {
	local status added
	status=$(ufw status verbose 2> /dev/null || true)
	added=$(ufw show added 2> /dev/null || true)

	if printf '%s\n' "$status" | grep -q '^Status: active$'; then
		ok "ufw is active"
	else
		warn "drift: ufw is not active"
		problem
	fi
	if printf '%s\n' "$status" | grep -q 'Default: deny (incoming)'; then
		ok "ufw default incoming: deny"
	else
		warn "drift: ufw default incoming is not deny"
		problem
	fi
	if printf '%s\n' "$status" | grep -q 'Default: allow (outgoing)'; then
		ok "ufw default outgoing: allow"
	else
		warn "drift: ufw default outgoing is not allow"
		problem
	fi
	if printf '%s\n' "$status" | grep -q 'Logging: on (low)'; then
		ok "ufw logging: low"
	else
		warn "drift: ufw logging is not low"
		problem
	fi
	check_added 'allow 22/tcp' 'ufw allows 22/tcp'
	check_added 'allow 80/tcp' 'ufw allows 80/tcp'
	check_added 'allow 443/tcp' 'ufw allows 443/tcp'
	check_added 'route allow .*port 80( |$)' 'ufw route allows container port 80'
	check_added 'route allow .*port 443( |$)' 'ufw route allows container port 443'
	if [ -e /sys/class/net/tailscale0 ]; then
		check_added 'in on tailscale0.*port 22( |$)' 'ufw allows 22 on tailscale0'
		check_added 'in on tailscale0.*port 6443( |$)' 'ufw allows 6443 on tailscale0'
		check_added 'in on tailscale0.*port 10250( |$)' 'ufw allows 10250 on tailscale0'
	fi
}

run_ufw() {
	if [ "$mode" = dry-run ]; then
		printf '  would: ufw %s\n' "$*"
	else
		ufw "$@" > /dev/null
	fi
}

ufw_apply() {
	run_ufw --force default deny incoming
	run_ufw --force default allow outgoing
	run_ufw logging low
	run_ufw allow 22/tcp comment 'ssh'
	run_ufw allow 80/tcp comment 'http'
	run_ufw allow 443/tcp comment 'https'
	run_ufw route allow proto tcp from any to any port 80 comment 'http to containers'
	run_ufw route allow proto tcp from any to any port 443 comment 'https to containers'
	if [ -e /sys/class/net/tailscale0 ]; then
		run_ufw allow in on tailscale0 to any port 22 proto tcp comment 'ssh from tailnet'
		run_ufw allow in on tailscale0 to any port 6443 proto tcp comment 'k3s api from tailnet'
		run_ufw allow in on tailscale0 to any port 10250 proto tcp comment 'kubelet from tailnet'
	fi
	run_ufw --force enable
	if [ "$mode" = apply ]; then ok "ufw rules applied"; fi
}

if [ "$mode" = check ]; then
	ufw_check
else
	ufw_apply
fi

# ─── reboot notice ───────────────────────────────────────────────────────────
# Manual reboot policy: report, never reboot.
if [ -e /var/run/reboot-required ]; then
	warn "reboot required"
else
	ok "no reboot required"
fi

if [ "$mode" = check ]; then
	if [ "$drift" -eq 0 ]; then
		echo "hardening: no drift"
		exit 0
	fi
	echo "hardening: drift" >&2
	exit 1
fi

info "Done. Verify with: $repo/ubuntu/home/bin/security-status"
