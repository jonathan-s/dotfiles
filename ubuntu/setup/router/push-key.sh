#!/bin/sh
# push-key.sh — install this machine's public key on the OpenWrt router.
#
#   sh ubuntu/setup/router/push-key.sh      (values from .env, see .env.example)
#
# Runs HERE and reaches over ssh — the opposite of router-dns.sh, which is
# copied to the router and run there. It exists because OpenWrt ships dropbear,
# not OpenSSH, and two of its habits cost an afternoon:
#
#   - the key belongs in /etc/dropbear/authorized_keys. dropbear never reads
#     ~/.ssh/authorized_keys, so `ssh-copy-id` reports success and the key is
#     then ignored without a word.
#   - /etc/dropbear must be 700 and authorized_keys 600. Other modes make
#     dropbear skip the file silently.
#
# ROUTER_IP comes from the environment. .env at the repo root (see .env.example)
# is sourced when it exists, so its LAN_ROUTER_IP is enough on its own.
# ROUTER_USER and SSH_KEY default to root and ~/.ssh/id_ed25519.pub.
#
# Idempotent: the key's type and body are compared, so a key already installed
# under a different comment is left alone rather than appended twice.

set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../../.." && pwd)

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() { printf '%b[INFO]%b  %s\n' "$CYAN" "$NC" "$*"; }
ok()   { printf '%b[OK]%b    %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[WARN]%b  %s\n' "$YELLOW" "$NC" "$*"; }

# ─── 0. Values ───────────────────────────────────────────────────────────────
# The caller's ROUTER_IP is stashed before .env is read, so an explicit
# `ROUTER_IP=... push-key.sh` always wins over whatever the file says. Otherwise
# a stale .env would quietly redirect a command aimed at one router to another.
env_router_ip=${ROUTER_IP-}

if [ -r "$repo/.env" ]; then
	# shellcheck source=/dev/null  # gitignored, machine-local
	. "$repo/.env"
fi

ROUTER_IP=${env_router_ip:-${ROUTER_IP:-${LAN_ROUTER_IP:-}}}
ROUTER_USER=${ROUTER_USER:-root}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/id_ed25519.pub}

if [ -z "$ROUTER_IP" ]; then
	echo "push-key: set ROUTER_IP, or LAN_ROUTER_IP in $repo/.env" >&2
	echo "push-key: cp .env.example .env and fill it in, or pass ROUTER_IP=..." >&2
	exit 1
fi

[ -r "$SSH_KEY" ] || {
	echo "push-key: no public key at $SSH_KEY (set SSH_KEY, or ssh-keygen -t ed25519)" >&2
	exit 1
}

# One line, single-spaced: a key wrapped across two lines is not a key, and
# dropbear skips it without a word — usually the whole reason someone ends up
# reading this file.
KEY=$(tr -d '\r\n' < "$SSH_KEY" | sed 's/^[[:space:]]*//; s/[[:space:]]\{1,\}/ /g; s/ *$//')

case $KEY in
	ssh-* | ecdsa-* | sk-*) ;;
	*)
		echo "push-key: $SSH_KEY does not look like an SSH public key" >&2
		exit 1
		;;
esac

KEYTYPE=${KEY%% *}
KEYBODY=${KEY#* }
KEYBODY=${KEYBODY%% *}

ssh_router() {
	ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o LogLevel=ERROR \
		"$ROUTER_USER@$ROUTER_IP" "$@"
}

# ─── 1. Read what is already there ───────────────────────────────────────────
# Fetching first keeps the decision local: no nested quoting of the key through
# a remote shell, and nothing is written until it is known to be missing.
info "Reading $ROUTER_USER@$ROUTER_IP:/etc/dropbear/authorized_keys..."
if ! existing=$(ssh_router '
	if [ ! -e /etc/config/dropbear ] && ! command -v uci > /dev/null 2>&1; then
		echo "not OpenWrt (no /etc/config/dropbear, no uci)" >&2
		exit 1
	fi
	cat /etc/dropbear/authorized_keys 2> /dev/null || true
'); then
	warn "cannot reach $ROUTER_USER@$ROUTER_IP over ssh."
	warn "Is the router up, and is password ssh still allowed for the first copy?"
	exit 1
fi

if printf '%s\n' "$existing" | cut -d' ' -f1,2 | grep -qxF "$KEYTYPE $KEYBODY"; then
	ok "$KEYTYPE key already installed — nothing to do."
else
	# mkdir rather than install(1): busybox has no install applet on every build,
	# and a missing one fails after the file is already half-written.
	info "Appending the $KEYTYPE key to /etc/dropbear/authorized_keys..."
	if ! printf '%s\n' "$KEY" | ssh_router '
		mkdir -p /etc/dropbear
		chmod 700 /etc/dropbear
		cat >> /etc/dropbear/authorized_keys
		chmod 600 /etc/dropbear/authorized_keys
	'; then
		warn "could not write /etc/dropbear/authorized_keys."
		exit 1
	fi
	ok "key installed."
fi

# ─── 2. Verify ───────────────────────────────────────────────────────────────
# BatchMode turns a password prompt into a failure, so this proves the key alone
# got in. It is the check that actually matters: the file can look correct and
# still be ignored.
info "Verifying key-only login..."
if ssh -o BatchMode=yes -o PreferredAuthentications=publickey -o PasswordAuthentication=no \
	-o ConnectTimeout=5 -o LogLevel=ERROR "$ROUTER_USER@$ROUTER_IP" true 2> /dev/null; then
	ok "key authentication works."
else
	warn "key authentication failed. Worth checking, in order:"
	warn "  - $SSH_KEY is one unbroken line, and its .pub matches the private half"
	warn "  - /etc/dropbear is 700 and authorized_keys is 600"
	warn "  - ssh -v $ROUTER_USER@$ROUTER_IP shows the key being offered"
	warn "  - IdentitiesOnly yes in ~/.ssh/config, so dropbear's attempt limit"
	warn "    is not spent on the other keys in ~/.ssh"
	exit 1
fi

# ─── 3. What is left ─────────────────────────────────────────────────────────
printf '\n%s\n' "Done. The router still accepts passwords — key-only is a separate edit:"
printf '%s\n' "  /etc/config/dropbear:  option PasswordAuth 'off'"
printf '%s\n' "                         option RootPasswordAuth 'off'"
printf '%s\n' "  /etc/init.d/dropbear restart"
printf '%s\n' "Keep a logged-in session open until a fresh ssh proves it still works."
