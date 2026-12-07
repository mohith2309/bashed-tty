#!/bin/sh
set -eu

REPO="mohith2309/bashed-tty"
RAW="https://raw.githubusercontent.com/$REPO/main/tty_client.sh"
INSTALL_DIR=${INSTALL_DIR:-"$HOME/.local/bin"}

mkdir -p "$INSTALL_DIR"

if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$RAW" -o "$INSTALL_DIR/bashed-tty"
elif command -v wget >/dev/null 2>&1; then
    wget -qO "$INSTALL_DIR/bashed-tty" "$RAW"
else
    printf 'curl or wget is required\n' >&2
    exit 1
fi

chmod +x "$INSTALL_DIR/bashed-tty"
printf 'Installed bashed-tty to %s/bashed-tty\n' "$INSTALL_DIR"
printf 'Make sure %s is on PATH, then run: bashed-tty\n' "$INSTALL_DIR"
