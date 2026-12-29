#!/bin/sh
# ubuntu/setup.sh — the Linux half of the platform stage.
#
#   ./ubuntu/setup.sh             apply what can be applied without sudo
#   ./ubuntu/setup.sh --check     report drift, change nothing
#   ./ubuntu/setup.sh --quiet     apply, no chatter
#   ./ubuntu/setup.sh --list      what this manages
#
# Unlike macos/defaults.sh this has no module directory yet: there is no
# gsettings module and no dconf dump worth tracking, so it checks what can be
# checked without root — host values, the daily history expiry, the
# distribution's daily upgrades, and a summary of whether hardening is applied.
# Applying hardening itself needs root and lives in ubuntu/setup/hardening.sh.
#
# Anything needing root lives in ubuntu/setup/ (bootstrap.sh) and is never
# applied implicitly.

set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

mode=apply
for arg in "$@"; do
	case $arg in
		--check) mode=check ;;
		--quiet) mode=quiet ;;
		--list)
			cat <<'EOF'
host-values   .env at the repo root has no placeholders left
crontab       @daily bin/expire-history.sh for the login user
apt-auto      the distribution's daily unattended upgrades are switched on
hardening     sshd drop-in, fail2ban, journal, update origins and ufw in place
EOF
			exit 0
			;;
		-h | --help)
			sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		*)
			echo "ubuntu/setup.sh: unknown option: $arg" >&2
			exit 2
			;;
	esac
done

# shellcheck source=/dev/null  # gitignored, machine-local
. "$repo/ubuntu/lib/host.sh"

home_dir=$(getent passwd "$LOGIN_USER" | cut -d: -f6)
home_dir=${home_dir:-$HOME}
cron_line="@daily /bin/bash $home_dir/bin/expire-history.sh"

say() {
	[ "$mode" = quiet ] || echo "$@"
}

drift=0
problem() {
	drift=1
}

# ─── host values ─────────────────────────────────────────────────────────────
if ! host_check > /dev/null 2>&1; then
	host_check || true
	problem
elif [ "$mode" != quiet ]; then
	say "host values: complete"
fi

# ─── daily history expiry ────────────────────────────────────────────────────
crontab_read() {
	# -u needs root; the login user's own crontab does not.
	if [ "$(id -un)" = "$LOGIN_USER" ]; then
		crontab -l 2> /dev/null || true
	else
		sudo -u "$LOGIN_USER" crontab -l 2> /dev/null || true
	fi
}

crontab_write() {
	if [ "$(id -un)" = "$LOGIN_USER" ]; then
		crontab -
	else
		sudo -u "$LOGIN_USER" crontab -
	fi
}

current=$(crontab_read)
if printf '%s\n' "$current" | grep -qF 'bin/expire-history.sh'; then
	[ "$mode" = quiet ] || say "crontab: history expiry installed"
elif [ "$mode" = check ]; then
	echo "drift: crontab has no bin/expire-history.sh entry" >&2
	problem
else
	{
		printf '%s\n' "$current"
		printf '%s\n' "$cron_line"
	} | sed '/^[[:space:]]*$/d' | crontab_write
	say "crontab: history expiry installed"
fi

# ─── daily unattended upgrades ───────────────────────────────────────────────
# Ubuntu ships unattended-upgrades and enables apt-daily.timer and
# apt-daily-upgrade.timer, so there is nothing to configure here and no cron to
# install: a second updater would only contend for the apt lock. What is worth
# checking is that the mechanism is still switched on, since `dpkg-reconfigure
# unattended-upgrades` answering "no" turns it off and nothing else notices.
apt_periodic_get() {
	apt-config dump APT::Periodic 2> /dev/null |
		sed -n "s/^APT::Periodic::$1 \"\(.*\)\";$/\1/p"
}

apt_auto_off=
for key in Update-Package-Lists Unattended-Upgrade; do
	[ "$(apt_periodic_get "$key")" = 1 ] || apt_auto_off="$apt_auto_off $key"
done
if command -v systemctl > /dev/null 2>&1; then
	for unit in apt-daily.timer apt-daily-upgrade.timer; do
		systemctl is-enabled --quiet "$unit" 2> /dev/null || apt_auto_off="$apt_auto_off $unit"
	done
fi

if [ -z "$apt_auto_off" ]; then
	[ "$mode" = quiet ] || say "apt-auto: daily unattended upgrades enabled"
else
	echo "apt-auto: switched off:$apt_auto_off" >&2
	echo "          fix with: sudo dpkg-reconfigure -plow unattended-upgrades" >&2
	problem
fi

# ─── hardening summary ───────────────────────────────────────────────────────
# hardening.sh needs root to apply, but the files it owns are world-readable,
# so the summary needs no sudo: the four drop-ins exist and ufw is enabled.
hardening_missing=
for f in /etc/ssh/sshd_config.d/10-hardening.conf \
	/etc/fail2ban/jail.local \
	/etc/systemd/journald.conf.d/50-persistent.conf \
	/etc/apt/apt.conf.d/51-unattended-upgrades-hardening; do
	[ -f "$f" ] || hardening_missing="$hardening_missing $f"
done
if [ -r /etc/ufw/ufw.conf ] && grep -qx 'ENABLED=yes' /etc/ufw/ufw.conf; then
	:
else
	hardening_missing="$hardening_missing ufw-enabled"
fi
if [ -z "$hardening_missing" ]; then
	[ "$mode" = quiet ] || say "hardening: applied"
else
	echo "hardening: not applied:$hardening_missing" >&2
	echo "          fix with: sudo bash ubuntu/setup/hardening.sh" >&2
	problem
fi

if [ "$mode" = check ]; then
	if [ "$drift" -eq 0 ]; then
		echo "ubuntu setup: no drift"
		exit 0
	fi
	echo "ubuntu setup: drift" >&2
	exit 1
fi
