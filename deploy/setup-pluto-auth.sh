#!/usr/bin/env bash
# One-time helper so you stop having to retype the Pluto's SSH/SCP password
# on every deploy.sh run. Offers two options:
#
#   1) SSH key auth (recommended) - installs your local public key into the
#      Pluto's authorized_keys so no password is ever needed again for SSH
#      or SCP. The password is used ONCE here, interactively, purely to
#      install the key, and is never written to disk anywhere.
#
#   2) Cached password fallback - saves the password to a file OUTSIDE this
#      repo (in your home directory), permission-locked to 600 (owner
#      read/write only, chosen deliberately over storing anything inside
#      the project folder). deploy.sh auto-loads it if present. Less secure
#      than option 1 - the password sits on disk in plain text, even if
#      access-restricted - so option 1 is preferred whenever the Pluto's
#      dropbear build supports it. Requires `sshpass` to actually be used.
#
# Usage: ./deploy/setup-pluto-auth.sh

set -euo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
CRED_DIR="$HOME/.config/pluto-noaa"
CRED_FILE="$CRED_DIR/deploy.env"

echo "== Pluto SSH auth setup for $PLUTO_USER@$PLUTO_HOST =="
echo
echo "1) Install an SSH key (recommended - no password ever again)"
echo "2) Cache the password locally (deploy.sh will use it automatically)"
read -rp "Choose 1 or 2: " CHOICE

case "$CHOICE" in
  1)
    KEY_FILE="$HOME/.ssh/id_ed25519"
    if [ ! -f "$KEY_FILE" ]; then
      echo "-- No SSH key found at $KEY_FILE, generating one (no passphrase, so"
      echo "   deploy.sh can run unattended)"
      ssh-keygen -t ed25519 -f "$KEY_FILE" -N ""
    fi
    PUBKEY=$(cat "$KEY_FILE.pub")
    echo "-- Installing the key on $PLUTO_USER@$PLUTO_HOST"
    echo "   (you'll be asked for the Pluto password ONE more time here)"
    ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" \
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qF \"$PUBKEY\" ~/.ssh/authorized_keys 2>/dev/null || echo \"$PUBKEY\" >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"

    echo "-- Verifying key-only login works"
    if ssh -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o PasswordAuthentication=no "$PLUTO_USER@$PLUTO_HOST" "true"; then
      echo "   Success - deploy.sh will no longer prompt for a password."
    else
      echo "   Key install ran, but a key-only login attempt failed." >&2
      echo "   Some dropbear builds keep authorized_keys at" >&2
      echo "   /etc/dropbear/authorized_keys instead of ~/.ssh/authorized_keys -" >&2
      echo "   check the Pluto's dropbear config/docs if this persists." >&2
      exit 1
    fi
    ;;
  2)
    mkdir -p "$CRED_DIR"
    chmod 700 "$CRED_DIR"
    read -rsp "Pluto password (input hidden, not echoed): " PW
    echo
    ( umask 177; printf 'PLUTO_PASS=%q\n' "$PW" > "$CRED_FILE" )
    unset PW
    echo "-- Saved to $CRED_FILE, permission-locked to your user only (600)."
    echo "   This file lives in your home directory, outside the project"
    echo "   folder, so it can't end up in this repo even by accident."
    echo "   deploy.sh will load it automatically from now on."
    if ! command -v sshpass >/dev/null 2>&1; then
      echo
      echo "   NOTE: sshpass isn't installed, so deploy.sh can't actually use" >&2
      echo "   this cached password yet. Install sshpass, or re-run this" >&2
      echo "   script and choose option 1 (SSH key) instead - that needs no" >&2
      echo "   extra tooling at all." >&2
    fi
    ;;
  *)
    echo "Invalid choice." >&2
    exit 1
    ;;
esac
