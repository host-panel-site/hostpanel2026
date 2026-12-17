#!/bin/bash
# HostPanel v3 — secure bootstrap installer
# Downloads the verified installer over HTTPS, checks its SHA256, then runs it.
set -euo pipefail

RED='\033[0;31m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
err() { echo -e "${RED}✗ ERROR:${NC} $1" >&2; exit 1; }

[ "$EUID" -ne 0 ] && err "Please run as root: sudo bash install.sh"

echo ""
echo -e "${BOLD}  HostPanel — Modern Hosting Control Panel${NC}"
echo -e "  ${CYAN}https://host-panel.online${NC}"
echo ""

BASE="https://panel.host-panel.site/install"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

curl -fsSL "$BASE/install.sh" -o "$TMP/install.sh" || err "Failed to download installer."
curl -fsSL "$BASE/install.sh.sha256" -o "$TMP/install.sh.sha256" || err "Failed to download checksum."
(cd "$TMP" && sha256sum -c install.sh.sha256 >/dev/null) || err "Checksum verification failed — aborting."

chmod +x "$TMP/install.sh"
bash "$TMP/install.sh" install
