#!/usr/bin/env bash
# HostPanel v3 installer — Ubuntu 22.04/24.04, Debian 12 (root, on the client VPS)
#
# What HostPanel is:
#   A self-hosted client hosting control panel (Romanian/English) for websites,
#   domains/subdomains, DNS zones and records, Let's Encrypt SSL, email accounts
#   and webmail, MySQL/MariaDB databases, files, backups, cron jobs and FTP.
#   It includes Website Builder AI (one-page with admin, multipage with admin,
#   or online shop — no portals), an adaptive presentation CMS, a dedicated
#   online-shop dashboard, WordPress Audit & Repair, support tickets/live help,
#   Google Search Console/Bing (OAuth/API key, personalized Redirect URI help),
#   Ranking Checker (official GSC/Bing first, Muse SERP top 50 snapshot),
#   SEO Audit GSC + Bing and AEO/GEO + monthly report Tools cards with
#   background scans, live progress, safe automatic repairs and owner data
#   settings, site scanning, uptime monitoring and Muse AI integration
#   through scoped, revocable MCP tokens (244 owner-level tools).
#   Current panel release: 2.1.1.1153 stable. Template gallery: 440 models
#   (75 online shops + 365 presentation/fixed websites). A chosen template
#   is cloned and personalized; client
#   templates are not added to the public galleries.
#
# What this installer does:
#   - downloads the current signed HostPanel package over HTTPS;
#   - verifies SHA256 and the signed Ed25519 package manifest before installing;
#   - installs/configures Nginx, PHP-FPM, MySQL/MariaDB, Postfix/Dovecot,
#     Roundcube, BIND DNS, firewall, watchdog and the panel service as needed
#     for the selected profile (full, lb, ns, lbns or clone);
#   - generates every secret locally on this VPS (files mode 600);
#   - registers the installation with the master using a signed Ed25519
#     identity; the client sets their own password through the activation
#     email — no password is received by, or sent to, the master;
#   - runs detached so an SSH disconnect does not kill the installation;
#   - supports verified updates with health checks and automatic rollback.
#
# Security rules baked in:
#   - HTTPS-only downloads with SHA256 + signed-manifest verification
#     (installation aborts on any mismatch);
#   - no eval of remote code, no cron jobs that download code;
#   - no hardcoded secrets and no master-only functions in this installer;
#   - panel bound to 127.0.0.1:3000 behind Nginx; restrictive firewall;
#   - the MySQL password is NEVER sent to the master.
#
# Usage:
#   install.sh            full installation
#   install.sh update     verified update with automatic rollback
#   install.sh uninstall  remove HostPanel (with confirmation)
# Environment (optional): HOSTPANEL_EMAIL, HOSTPANEL_PANEL_DOMAIN,
#   HOSTPANEL_PROFILE=full|lb|ns|lbns|clone, HOSTPANEL_MAIL/BIND/PHP=0|1,
#   HOSTPANEL_NONINTERACTIVE=1 for automated installs.
set -euo pipefail

INSTALLER_VERSION="2027-01-02.680" # HostPanel 2.1.1.1153: Bing/Ranking/SEO Audit/AEO-GEO/Date proprietar/MCP, galerie 440

# ---------------- configuration ----------------
PACKAGE_URL="${HOSTPANEL_PACKAGE_URL:-https://panel.host-panel.site/install/hostpanel-v3.tar.gz}"
SHA256_URL="${HOSTPANEL_SHA256_URL:-${PACKAGE_URL}.sha256}"
MASTER_URL="${HOSTPANEL_MASTER_URL:-https://panel.host-panel.site:8443}"
INSTALL_DIR="/opt/hostpanel"
CONFIG_DIR="/etc/hostpanel"
LOG_FILE="/var/log/hostpanel-install.log"
SERVICE_NAME="hostpanel"
PANEL_PORT="3000"
CLIENT_EMAIL="${HOSTPANEL_EMAIL:-}"
PANEL_DOMAIN="${HOSTPANEL_PANEL_DOMAIN:-}"
ENABLE_MAIL="${HOSTPANEL_MAIL:-1}"
ENABLE_BIND="${HOSTPANEL_BIND:-1}"
ENABLE_PHP="${HOSTPANEL_PHP:-1}"
# Install profile by server role (chosen in the panel wizard):
#   full  - main panel server (everything)
#   lb    - load balancer node (nginx+PHP+panel agent, no mail/BIND)
#   ns    - nameserver node (BIND+panel agent, no mail/PHP)
#   lbns  - load balancer + nameserver (no mail)
#   clone - full backup clone (complete stack, like full)
PROFILE="${HOSTPANEL_PROFILE:-full}"
case "$PROFILE" in
  ns) ENABLE_MAIL=0; ENABLE_PHP=0 ;;
  lb) ENABLE_MAIL=0; ENABLE_BIND=0 ;;
  lbns) ENABLE_MAIL=0 ;;
  full|clone) ;;
  *) echo "Invalid HOSTPANEL_PROFILE: $PROFILE" >&2; exit 2 ;;
esac
ACTIVATION_WAIT_SEC="${HOSTPANEL_ACTIVATION_WAIT:-900}"

mkdir -p "$(dirname "$LOG_FILE")"
if [ -n "${HP_DETACHED:-}" ]; then
  # Detached child: stdout is already redirected to $LOG_FILE by the parent,
  # which tails it. tee here would write every line twice (the duplicated
  # log lines / apparent install loop seen 2026-12-23).
  exec >>"$LOG_FILE" 2>&1
else
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

log()  { printf '[hostpanel] %s\n' "$*"; }
warn() { printf '[hostpanel] WARNING: %s\n' "$*" >&2; }
die()  { printf '[hostpanel] ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------- helpers ----------------
require_root() { [ "$(id -u)" -eq 0 ] || die "Run as root: sudo bash install.sh"; }

detect_os() {
  [ -r /etc/os-release ] || die "Cannot detect OS (/etc/os-release missing)"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:22.04|ubuntu:24.04|debian:12) log "Detected ${PRETTY_NAME:-$ID $VERSION_ID}" ;;
    *) die "Unsupported OS: ${PRETTY_NAME:-unknown}. Supported: Ubuntu 22.04/24.04, Debian 12" ;;
  esac
  OS_ID="$ID"
}

rand_secret() { openssl rand -hex "${1:-24}"; }

https_download() { # url dest — HTTPS only, TLS 1.2+, fail on HTTP errors
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$2" "$1" \
    || die "Download failed: $1"
}

# HP_MASTER_PUBKEY_BEGIN
HP_MASTER_PUBKEY="-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAwJWBEgbNsZ+IJsD7tJcFU0UAMxjkzDYSPss/uCa6F8o=
-----END PUBLIC KEY-----"
# HP_MASTER_PUBKEY_END

verify_signed_manifest() { # tarball
  # Verifica manifestul semnat Ed25519 al pachetului (daca exista):
  # semnatura peste JSON canonic + sha256/size din manifest == fisierul local.
  # Fara manifest (server vechi) se continua pe HTTPS+SHA256 cu avertisment.
  local dest="$1" man="${1}.manifest.json"
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$man" "${PACKAGE_URL}.manifest.json" 2>/dev/null; then
    warn "No signed manifest published; relying on HTTPS + SHA256"
    return 0
  fi
  if [ -z "$HP_MASTER_PUBKEY" ]; then
    warn "Signed manifest present but no embedded master key in installer; relying on HTTPS + SHA256"
    return 0
  fi
  # Verify WITHOUT Node.js when possible: a fresh VPS often has no node and
  # apt may be locked (unattended-upgrades) or its mirrors unreachable, which
  # used to abort the whole install here ("Node.js installation failed").
  # python3 + openssl (Ed25519 raw verify) are present on Ubuntu/Debian base
  # images; Node is only a fallback, installed with apt lock-wait + retries.
  if ! command -v node >/dev/null 2>&1 \
     && command -v python3 >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
    local hp_tmp; hp_tmp="$(mktemp -d)"
    HP_MANIFEST="$man" HP_TARBALL="$dest" HP_TMP="$hp_tmp" python3 - <<'PYEOF' || { rm -rf "$hp_tmp"; die "Signed manifest verification FAILED — aborting"; }
import base64, hashlib, json, os, sys
doc = json.load(open(os.environ["HP_MANIFEST"]))
m, sig = doc.get("manifest"), doc.get("signature")
if not m or not sig:
    print("manifest incomplet", file=sys.stderr); sys.exit(1)
canon = json.dumps(m, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
open(os.path.join(os.environ["HP_TMP"], "canon.json"), "wb").write(canon)
open(os.path.join(os.environ["HP_TMP"], "sig.bin"), "wb").write(base64.b64decode(sig))
data = open(os.environ["HP_TARBALL"], "rb").read()
if hashlib.sha256(data).hexdigest() != m.get("sha256") or len(data) != m.get("size"):
    print("manifest sha256/size nu corespunde pachetului", file=sys.stderr); sys.exit(1)
print("manifest semnat OK v" + str(m.get("version")))
PYEOF
    printf '%s\n' "$HP_MASTER_PUBKEY" > "$hp_tmp/pub.pem"
    if openssl pkeyutl -verify -pubin -inkey "$hp_tmp/pub.pem" -rawin \
         -in "$hp_tmp/canon.json" -sigfile "$hp_tmp/sig.bin" >/dev/null 2>&1; then
      rm -rf "$hp_tmp"
      log "Signed manifest verification OK"
      return 0
    fi
    rm -rf "$hp_tmp"
    die "Signed manifest verification FAILED — aborting"
  fi
  if ! command -v node >/dev/null 2>&1; then
    log "Installing Node.js (needed for signed manifest verification)"
    ensure_universe || true
    hp_apt_update && hp_apt_install nodejs \
      || die "Node.js installation failed (required for manifest verification) — see apt errors above in $LOG_FILE"
  fi
  HP_MANIFEST="$man" HP_TARBALL="$dest" HP_PUBKEY="$HP_MASTER_PUBKEY" node -e '
const fs = require("fs"), crypto = require("crypto");
const canon = (v) => Array.isArray(v) ? v.map(canon) : (v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map(k => [k, canon(v[k])])) : v);
const doc = JSON.parse(fs.readFileSync(process.env.HP_MANIFEST, "utf8"));
const m = doc.manifest, sig = doc.signature;
if (!m || !sig) { console.error("manifest incomplet"); process.exit(1); }
const ok = crypto.verify(null, Buffer.from(JSON.stringify(canon(m))), crypto.createPublicKey(process.env.HP_PUBKEY), Buffer.from(sig, "base64"));
if (!ok) { console.error("semnatura manifest invalida"); process.exit(1); }
const buf = fs.readFileSync(process.env.HP_TARBALL);
const sha = crypto.createHash("sha256").update(buf).digest("hex");
if (sha !== m.sha256 || buf.length !== m.size) { console.error("manifest sha256/size nu corespunde pachetului"); process.exit(1); }
console.log("manifest semnat OK v" + m.version);
' || die "Signed manifest verification FAILED — aborting"
  log "Signed manifest verification OK"
}

configure_watchdog() {
  # Watchdog independent de panou (revenire automata la update stricat).
  local wd="$INSTALL_DIR/tools/safe-update/install-watchdog.sh"
  if [ -f "$wd" ]; then
    bash "$wd" || warn "Watchdog installation failed (panel still works; updates lose auto-rollback)"
  else
    warn "Watchdog installer not in package (old package); skipping"
  fi
}

download_and_verify_package() { # dest_tarball
  local dest="$1" sha_file="${1}.sha256"
  log "Downloading package over HTTPS: $PACKAGE_URL"
  https_download "$PACKAGE_URL" "$dest"
  log "Downloading checksum: $SHA256_URL"
  https_download "$SHA256_URL" "$sha_file"
  # The .sha256 file is published over the same HTTPS origin; if a detached
  # signature is present next to it, verify it too when gpg is available.
  if curl -fsSL --proto '=https' --tlsv1.2 -o "${sha_file}.sig" "${SHA256_URL}.sig" 2>/dev/null; then
    if command -v gpg >/dev/null 2>&1; then
      gpg --verify "${sha_file}.sig" "$sha_file" || die "Checksum signature verification FAILED — aborting"
      log "Checksum signature OK"
    else
      warn "Signature file present but gpg missing; relying on HTTPS + SHA256"
    fi
  fi
  # Compare hashes directly: the published .sha256 names the release file
  # (hostpanel-v3.tar.gz), which may differ from the local dest name (update
  # downloads to hostpanel-v3-update.tar.gz) — sha256sum -c would check the
  # wrong file.
  local expected actual
  expected="$(awk '{print $1}' "$sha_file")"
  actual="$(sha256sum "$dest" | awk '{print $1}')"
  [ -n "$expected" ] && [ "$expected" = "$actual" ] \
    || die "SHA256 verification FAILED — aborting installation"
  log "SHA256 verification OK"
  verify_signed_manifest "$dest"
}

ask_email() {
  if [ -n "$CLIENT_EMAIL" ]; then
    case "$CLIENT_EMAIL" in
      *@*.*) return 0 ;;
      *) die "Invalid email: $CLIENT_EMAIL" ;;
    esac
  fi
  # Support `curl ... | bash`: stdin is the pipe, so read the email from
  # the terminal directly when one is available.
  if [ "${HOSTPANEL_NONINTERACTIVE:-}" = "1" ]; then
    die "HOSTPANEL_EMAIL is required in non-interactive mode (set HOSTPANEL_EMAIL or use an enrollment token)"
  fi
  local read_src="/dev/stdin"
  if [ ! -t 0 ]; then
    if { exec 3</dev/tty; } 2>/dev/null; then
      exec 3<&-
      read_src="/dev/tty"
    else
      die "Set HOSTPANEL_EMAIL or run interactively (no terminal available)"
    fi
  fi
  local tries=0
  while [ "$tries" -lt 3 ]; do
    read -r -p "Input your email address: " CLIENT_EMAIL <"$read_src"
    CLIENT_EMAIL="$(printf '%s' "$CLIENT_EMAIL" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    case "$CLIENT_EMAIL" in
      *@*.*) return 0 ;;
      *) echo "Invalid email address, please try again." ;;
    esac
    tries=$((tries + 1))
  done
  die "Invalid email: $CLIENT_EMAIL"
}

# ---------------- dependencies ----------------
# Minimal VPS images often ship without the universe repository, which
# makes apt fail with "has no installation candidate" for common
# packages (fail2ban, certbot, clamav, mc, php-*). Enable it first.
ensure_universe() {
  [ "${OS_ID:-}" = "ubuntu" ] || return 0
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    if ! grep -qE '^Components:.*\buniverse\b' /etc/apt/sources.list.d/ubuntu.sources; then
      log "Enabling Ubuntu universe repository…"
      sed -i -E 's/^Components:(.*)$/Components:\1 universe/' /etc/apt/sources.list.d/ubuntu.sources
    fi
  elif [ -f /etc/apt/sources.list ]; then
    if ! grep -qE '\buniverse\b' /etc/apt/sources.list; then
      log "Enabling Ubuntu universe repository…"
      sed -i -E 's/^(deb .* (main|restricted))$/\1 universe/' /etc/apt/sources.list || true
      grep -qE '\buniverse\b' /etc/apt/sources.list || echo "deb http://archive.ubuntu.com/ubuntu ${VERSION_CODENAME:-noble} universe" >> /etc/apt/sources.list
    fi
  fi
}


# --- Robustete apt (2026-12-19): DNS/mirror temporar cazut nu mai opreste instalarea ---
hp_apt_hosts() {
  # Hostnames from apt sources. One-line format may carry options before the
  # URI ("deb [trusted=yes] http://host/...") — taking $2 there yields the
  # literal "[trusted=yes]" and DNS wait then loops on a non-hostname
  # (bug seen 2026-12-23). Also read deb822 *.sources (Ubuntu 24.04).
  local f
  {
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [ -f "$f" ] || continue
    awk '/^[[:space:]]*deb(-src)?[[:space:]]/ {
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^\[/) { while (i <= NF && $i !~ /\]$/) i++; continue }
        if ($i ~ /^https?:\/\//) { print $i; break }
      }
    }' "$f" 2>/dev/null
  done
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk '/^[[:space:]]*URIs:/ { for (i = 2; i <= NF; i++) print $i }' "$f" 2>/dev/null
  done
  } | sed -E 's#https?://([^/@]+@)?([^/:]+).*#\2#' \
       | grep -E '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' | sort -u
}
hp_wait_dns() {
  local i host hosts
  hosts="$(hp_apt_hosts)"
  [ -z "$hosts" ] && hosts="deb.debian.org"
  for i in $(seq 1 12); do
    # Proceed as soon as ANY configured mirror resolves; apt itself reports
    # per-mirror failures and hp_apt_update retries / fixes the mirror.
    for host in $hosts; do
      if getent hosts "$host" >/dev/null 2>&1; then return 0; fi
    done
    log "Astept DNS pentru $(printf '%s' "$hosts" | tr '\n' ' ')($i/12)…"
    sleep 5
  done
  return 1
}
hp_fix_mirror() {
  # Daca mirrorul configurat nu se rezolva, trecem pe mirrorul oficial Debian.
  if [ "${OS_ID:-}" = "debian" ]; then
    local f
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
      [ -f "$f" ] || continue
      if grep -qE 'repos\.clouding\.io|clouding\.io' "$f"; then
        log "Mirror Clouding inlocuit cu deb.debian.org in $f"
        sed -i -E 's#https?://debian\.repos\.clouding\.io/debian-security#http://deb.debian.org/debian-security#g; s#https?://debian\.repos\.clouding\.io/debian#http://deb.debian.org/debian#g' "$f"
      fi
    done
  fi
}
hp_apt_update() {
  # O singura data per rulare: update-urile repetate (fiecare cu
  # "Reading package lists...") aratau ca o bucla nesfarsita (2026-12-23).
  [ -n "${HP_APT_UPDATED:-}" ] && return 0
  hp_wait_dns || hp_fix_mirror
  local i
  for i in 1 2 3; do
    log "apt-get update (incercarea $i/3)..."
    if apt-get -o DPkg::Lock::Timeout=300 update; then HP_APT_UPDATED=1; return 0; fi
    log "apt-get update a esuat (incercarea $i/3)"
    hp_fix_mirror
    sleep 5
  done
  return 1
}
hp_apt_install() {
  # O incercare + o reparare dpkg + o reincercare. FARA update imbricat:
  # inainte fiecare esec declansa hp_apt_update (5x update) in bucla de
  # 3 instalari = zeci de "Reading package lists..." la nesfarsit.
  log "apt-get install: $*"
  if DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
      -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
      install -y "$@"; then return 0; fi
  log "apt-get install a esuat — repar dpkg o data si reincerc o data..."
  dpkg --configure -a || true
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
    -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    install -f -y || true
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
    -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    install -y "$@"
}

ensure_sshpass() {
  command -v sshpass >/dev/null 2>&1 && return 0
  log "Installing sshpass (required to add further servers from the panel)…"
  ensure_universe
  hp_apt_update || true
  hp_apt_install sshpass || warn "sshpass install failed — the panel will retry at startup"
}
install_dependencies() {
  log "Installing system dependencies (Nginx, Node.js 20, PHP-FPM, database, mail, firewall)…"
  export DEBIAN_FRONTEND=noninteractive
  ensure_universe

  # NodeSource repo BEFORE the single apt update, so nodejs goes into the
  # same install transaction (no second update + install round).
  local need_node=0
  if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)" -lt 20 ]; then
    need_node=1
    if command -v curl >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1; then
      log "Adding NodeSource repository for Node.js 20…"
      install -d -m 0755 /etc/apt/keyrings
      curl -fsSL --proto '=https' --tlsv1.2 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
      echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" \
        > /etc/apt/sources.list.d/nodesource.list
    else
      warn "curl/gpg missing — Node.js 20 repo added after core packages"
    fi
  fi

  hp_apt_update

  # ONE install transaction for everything. Separate apt-get install calls
  # per package/group (core, 5 optional one by one, nodejs, mysql, mail,
  # bind, php) each re-read the package lists and looked like an endless
  # loop on a fresh VPS (2026-12-23).
  local pkgs="ca-certificates curl gnupg openssl ufw nginx dnsutils unzip zip rsync sshpass"
  # Optional: include only if the mirror actually has a candidate, so one
  # missing optional package cannot abort the whole transaction.
  local opt_pkgs="fail2ban certbot python3-certbot-nginx"
  if [ "$PROFILE" = "full" ] || [ "$PROFILE" = "clone" ]; then opt_pkgs="$opt_pkgs clamav mc"; fi
  local p cand
  for p in $opt_pkgs; do
    cand="$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then pkgs="$pkgs $p"; else warn "Optional package $p has no candidate — skipping"; fi
  done
  if [ "$OS_ID" = "debian" ]; then pkgs="$pkgs mariadb-server"; else pkgs="$pkgs mysql-server"; fi
  if [ "$ENABLE_MAIL" = "1" ]; then
    pkgs="$pkgs postfix dovecot-core dovecot-imapd dovecot-pop3d"
    # Roundcube webmail pentru clienti (configurat de panou la primul start:
    # DB locala + IMAP/SMTP localhost + nginx /roundcube/ pe domeniile client)
    cand="$(apt-cache policy roundcube-core 2>/dev/null | awk '/Candidate:/{print $2}')"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      pkgs="$pkgs roundcube-core roundcube-mysql roundcube-sqlite3 php-sqlite3"
      if command -v debconf-set-selections >/dev/null 2>&1; then
        printf '%s\n' \
          'roundcube-core roundcube/dbconfig-install boolean false' \
          'roundcube-core roundcube/dbconfig-reinstall boolean false' \
          'roundcube-core roundcube/restart-webserver boolean false' \
          | debconf-set-selections 2>/dev/null || true
      fi
    else
      warn "Optional package roundcube-core has no candidate — panel will retry at startup"
    fi
    # OpenDKIM independent de Roundcube: fara opendkim-tools nu se poate
    # genera cheia DKIM (hostpanel-outbound-mail-v4).
    cand="$(apt-cache policy opendkim-tools 2>/dev/null | awk '/Candidate:/{print $2}')"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      pkgs="$pkgs opendkim opendkim-tools"
    else
      warn "Optional package opendkim-tools has no candidate — panel will retry at startup"
    fi
  fi
  if [ "$ENABLE_BIND" = "1" ]; then
    cand="$(apt-cache policy bind9-utils 2>/dev/null | awk '/Candidate:/{print $2}')"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then pkgs="$pkgs bind9 bind9-utils"; else pkgs="$pkgs bind9 bind9utils"; fi
  fi
  if [ "$ENABLE_PHP" = "1" ] && ! ls /run/php/php*-fpm.sock >/dev/null 2>&1; then
    pkgs="$pkgs php-fpm php-mysql php-gd php-curl php-mbstring php-xml php-zip php-intl php-bcmath"
  fi
  if [ "$need_node" = "1" ] && [ -f /etc/apt/sources.list.d/nodesource.list ]; then pkgs="$pkgs nodejs"; fi

  log "Installing all packages in one transaction (this takes a few minutes)…"
  # shellcheck disable=SC2086
  hp_apt_install $pkgs

  # Node fallback only if curl/gpg were missing above (rare minimal image).
  if [ "$need_node" = "1" ] && ! command -v node >/dev/null 2>&1; then
    log "Adding NodeSource repository for Node.js 20 (fallback)…"
    install -d -m 0755 /etc/apt/keyrings
    curl -fsSL --proto '=https' --tlsv1.2 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" \
      > /etc/apt/sources.list.d/nodesource.list
    HP_APT_UPDATED=""
    hp_apt_update
    hp_apt_install nodejs
  fi
  log "Node.js $(node --version)"

  if command -v freshclam >/dev/null 2>&1; then
    log "Updating ClamAV signatures (max 120s)…"
    timeout 120 freshclam --quiet >/dev/null 2>&1 || true
  fi

  ensure_bind
  if [ "$ENABLE_PHP" = "1" ]; then ensure_php_fpm; fi
  configure_firewall
  log "System dependencies done."
}

# DNS autoritativ (BIND9): instalat, pornit la boot, fara conflict cu
# stub-ul systemd-resolved (127.0.0.53:53), port 53 deschis in firewall.
# Rulat la instalare si la update — auto-reparare pentru slave-uri vechi.
ensure_bind() {
  [ "$ENABLE_BIND" = "1" ] || return 0
  if ! command -v named >/dev/null 2>&1; then
    log "Installing BIND9 (authoritative DNS)…"
    hp_apt_update || true
    hp_apt_install bind9 bind9-utils || hp_apt_install bind9 bind9utils || warn "BIND9 install failed — panel will retry at startup"
  fi
  mkdir -p /etc/bind /var/cache/bind /etc/bind/zones
  # systemd-resolved stub listener occupies 127.0.0.53:53; BIND must own :53.
  if ss -H -lunpt 'sport = :53' 2>/dev/null | grep -q '127.0.0.53:53' || { [ -L /etc/resolv.conf ] && readlink /etc/resolv.conf | grep -q stub-resolv; }; then
    log "Disabling systemd-resolved stub listener (BIND owns port 53)…"
    mkdir -p /etc/systemd/resolved.conf.d
    printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/hostpanel-resolved.conf
    rm -f /etc/systemd/resolved.conf.d/hostpanel-dns.conf
    systemctl restart systemd-resolved >/dev/null 2>&1 || true
    if [ -L /etc/resolv.conf ] && readlink /etc/resolv.conf | grep -q stub-resolv; then
      cp /etc/resolv.conf "/etc/resolv.conf.bak-$(date +%s)" 2>/dev/null || true
      rm -f /etc/resolv.conf
      if [ -f /run/systemd/resolve/resolv.conf ]; then ln -s /run/systemd/resolve/resolv.conf /etc/resolv.conf; else printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf; fi
    fi
  fi
  if command -v ufw >/dev/null 2>&1; then
    ufw allow 53/tcp comment 'HostPanel DNS' >/dev/null 2>&1 || true
    ufw allow 53/udp comment 'HostPanel DNS' >/dev/null 2>&1 || true
  fi
  if ! ufw status 2>/dev/null | grep -q 'Status: active'; then
    for p in udp tcp; do
      iptables -C INPUT -p $p --dport 53 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p $p --dport 53 -m comment --comment HostPanel-DNS -j ACCEPT 2>/dev/null || true
      ip6tables -C INPUT -p $p --dport 53 -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -p $p --dport 53 -m comment --comment HostPanel-DNS -j ACCEPT 2>/dev/null || true
    done
  fi
  chown root:bind /etc/bind/hostpanel-tsig.key /etc/bind/hostpanel-tsig-*.key 2>/dev/null || true
  chmod 640 /etc/bind/hostpanel-tsig.key /etc/bind/hostpanel-tsig-*.key 2>/dev/null || true
  chown root:bind /etc/bind/named.conf.local 2>/dev/null || true
  chmod 644 /etc/bind/named.conf.local 2>/dev/null || true
  chgrp bind /etc/bind/zones 2>/dev/null || true
  chmod 2775 /etc/bind/zones 2>/dev/null || true
  chgrp bind /etc/bind/zones/db.* 2>/dev/null || true
  chmod 664 /etc/bind/zones/db.* 2>/dev/null || true
  chown bind:bind /var/cache/bind 2>/dev/null || true
  chmod 775 /var/cache/bind 2>/dev/null || true
  systemctl enable bind9 >/dev/null 2>&1 || systemctl enable named >/dev/null 2>&1 || true
  systemctl reset-failed bind9 >/dev/null 2>&1 || true
  systemctl reset-failed named >/dev/null 2>&1 || true
  log "BIND9 ensured (installed, enabled, port 53 open)"
}

# Firewall (ufw): default-deny incoming with the panel's public ports
# allowed. Keeps SSH (incl. the port of the current session), web,
# panel, DNS and mail reachable; everything else stays closed.
configure_firewall() {
  if ! command -v ufw >/dev/null 2>&1; then
    warn "ufw not available — skipping firewall setup"
    return 0
  fi
  log "Configuring firewall (ufw, deny by default)…"
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true
  ufw allow 22/tcp >/dev/null 2>&1 || true
  if [ -n "${SSH_CONNECTION:-}" ]; then
    local ssh_port
    ssh_port="$(echo "$SSH_CONNECTION" | awk '{print $4}')"
    if [ -n "$ssh_port" ] && [ "$ssh_port" != "22" ]; then
      ufw allow "$ssh_port/tcp" >/dev/null 2>&1 || true
    fi
  fi
  ufw allow 80/tcp >/dev/null 2>&1 || true
  ufw allow 443/tcp >/dev/null 2>&1 || true
  # Panel tools (token-protected; installed locally by the panel for paid plans)
  for tp in 4000 4001 4002 5000 5500 6002 6003 6004; do ufw allow $tp/tcp >/dev/null 2>&1 || true; done
  # hpRanking2027: Ranking Checker date per instalatie, in afara pachetului
  # (6003 asculta doar pe 127.0.0.1; fara search-proxy 6010, fara extensie).
  mkdir -p /var/lib/hostpanel/ranking /var/lib/hostpanel/seo-audit /var/lib/hostpanel/aeo-geo
  chmod 700 /var/lib/hostpanel/ranking /var/lib/hostpanel/seo-audit /var/lib/hostpanel/aeo-geo 2>/dev/null || true
  if [ "$ENABLE_BIND" = "1" ]; then
    ufw allow 53/tcp >/dev/null 2>&1 || true
    ufw allow 53/udp >/dev/null 2>&1 || true
  fi
  if [ "$ENABLE_MAIL" = "1" ]; then
    for p in 25 110 143 465 587 2525 993 995; do
      ufw allow "$p/tcp" >/dev/null 2>&1 || true
    done
  fi
  # NOTE: panel port 3000 binds 127.0.0.1 behind Nginx; 8443 is reserved for the control service.
  ufw --force enable >/dev/null 2>&1 || warn "ufw enable failed"
  bash /lib/ufw/ufw-init force-reload >/dev/null 2>&1 || true
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban || true
  if ufw status 2>/dev/null | head -1 | grep -q "active"; then
    log "Firewall active (ufw)"
  else
    warn "Firewall status could not be confirmed — check: ufw status"
  fi
}

# PHP-FPM for client sites (WordPress/PHP) — distro default version
# (Ubuntu 24.04 -> 8.3, Debian 12 -> 8.2). The panel detects the FPM
# socket at /run/php/php*-fpm.sock when generating Nginx vhosts.
# Called on install and on update (existing slaves may predate PHP support).
ensure_php_fpm() {
  if ! ls /run/php/php*-fpm.sock >/dev/null 2>&1 && ! dpkg -s php-fpm >/dev/null 2>&1; then
    log "Installing PHP-FPM…"
    hp_apt_install php-fpm php-mysql php-gd php-curl php-mbstring php-xml php-zip php-intl php-bcmath
  fi
  local php_fpm_unit
  php_fpm_unit="$(systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null | awk '{print $1}' | head -1)"
  if [ -n "$php_fpm_unit" ]; then
    systemctl enable --now "$php_fpm_unit" || warn "PHP-FPM unit $php_fpm_unit could not be started"
    log "PHP-FPM active ($php_fpm_unit, $(php -v 2>/dev/null | head -1))"
  else
    warn "PHP-FPM unit not found — PHP sites will not run until php-fpm is installed"
  fi
}

# ---------------- secrets & config ----------------
generate_secrets() {
  install -d -m 0700 "$CONFIG_DIR"
  local mysql_pass internal_token
  # Resume after an interrupted install: reuse existing secrets so the
  # database password and panel config stay in sync.
  if [ -f "$CONFIG_DIR/secrets.env" ]; then
    mysql_pass="$(sed -n 's/^MYSQL_ROOT_PASSWORD=//p' "$CONFIG_DIR/secrets.env" | head -n1)"
    internal_token="$(sed -n 's/^HOSTPANEL_INTERNAL_TOKEN=//p' "$CONFIG_DIR/secrets.env" | head -n1)"
    if [ -n "$mysql_pass" ] && [ -n "$internal_token" ]; then
      log "Reusing existing installation secrets (resume after interrupted install)"
      if mysql -u root -p"$mysql_pass" -e "SELECT 1" >/dev/null 2>&1; then
        log "Database root password already matches secrets.env"
      elif mysql -u root -e "SELECT 1" >/dev/null 2>&1; then
        mysql -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '$mysql_pass';
FLUSH PRIVILEGES;
SQL
        log "Database root password re-applied from secrets.env"
      else
        warn "Could not verify database root password automatically — set it manually"
      fi
      unset mysql_pass internal_token
      install -d -m 0755 "$INSTALL_DIR"
      if [ ! -s "$INSTALL_DIR/mcp_service_token.txt" ]; then
        printf '%s' "$(rand_secret 32)" > "$INSTALL_DIR/mcp_service_token.txt"
        chmod 600 "$INSTALL_DIR/mcp_service_token.txt"
        chown www-data:www-data "$INSTALL_DIR/mcp_service_token.txt" 2>/dev/null || true
      fi
      [ -f "$INSTALL_DIR/installs.json" ] || printf '[]\n' > "$INSTALL_DIR/installs.json"
      chmod 644 "$INSTALL_DIR/installs.json" 2>/dev/null || true
      chown www-data:www-data "$INSTALL_DIR/installs.json" 2>/dev/null || true
      return 0
    fi
  fi
  log "Generating per-installation secrets (stored 600, never sent anywhere)…"
  mysql_pass="$(rand_secret 24)"
  internal_token="$(rand_secret 32)"
  umask 077
  cat > "$CONFIG_DIR/secrets.env" <<EOF
MYSQL_ROOT_PASSWORD=$mysql_pass
HOSTPANEL_INTERNAL_TOKEN=$internal_token
EOF
  chmod 600 "$CONFIG_DIR/secrets.env"

  # Apply the MySQL/MariaDB root password via socket auth (local only)
  if mysql -u root -e "SELECT 1" >/dev/null 2>&1; then
    mysql -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '$mysql_pass';
FLUSH PRIVILEGES;
SQL
    log "Database root password set"
  else
    warn "Could not set database root password automatically — set it manually"
  fi
  unset mysql_pass internal_token

  # Per-installation MCP service token (never shipped in the package) and a
  # clean Auto Installer history for this panel.
  install -d -m 0755 "$INSTALL_DIR"
  if [ ! -s "$INSTALL_DIR/mcp_service_token.txt" ]; then
    printf '%s' "$(rand_secret 32)" > "$INSTALL_DIR/mcp_service_token.txt"
    chmod 600 "$INSTALL_DIR/mcp_service_token.txt"
    chown www-data:www-data "$INSTALL_DIR/mcp_service_token.txt" 2>/dev/null || true
  fi
  [ -f "$INSTALL_DIR/installs.json" ] || printf '[]\n' > "$INSTALL_DIR/installs.json"
  chmod 644 "$INSTALL_DIR/installs.json"
  chown www-data:www-data "$INSTALL_DIR/installs.json" 2>/dev/null || true
}

write_panel_config() {
  umask 077
  # The panel authenticates to MySQL with config.mysql_root_pass; without
  # it, sql() falls back to socket auth, which fails once the installer
  # has set a root password. Carry the generated password (hex, JSON-safe)
  # from secrets.env into config.json (both files stay 600).
  local mysql_pass=""
  if [ -f "$CONFIG_DIR/secrets.env" ]; then
    mysql_pass="$(sed -n 's/^MYSQL_ROOT_PASSWORD=//p' "$CONFIG_DIR/secrets.env" | head -n1)"
  fi
  [ -f "$CONFIG_DIR/config.json" ] && cp "$CONFIG_DIR/config.json" "$CONFIG_DIR/config.json.hp-preserve" || true
  # q82-client-defaults: IP real server + IP master + email intern implicit
  local server_ip_detected="" master_ip_detected=""
  server_ip_detected="$(hostname -I 2>/dev/null | tr ' ' '\n' | python3 -c 'import sys,ipaddress; ips=[l.strip() for l in sys.stdin if l.strip()]; print(next((i for i in ips if ipaddress.ip_address(i).is_global), ips[0] if ips else ""))' 2>/dev/null || true)"
  master_ip_detected="$(getent ahostsv4 panel.host-panel.site 2>/dev/null | awk '{print $1; exit}' || true)"
  [ -n "$master_ip_detected" ] || master_ip_detected="62.171.157.100"
  cat > "$CONFIG_DIR/config.json" <<EOF
{
  "panel_domain": "$PANEL_DOMAIN",
  "master_url": "$MASTER_URL",
  "owner_email": "$CLIENT_EMAIL",
  "notification_email": "$CLIENT_EMAIL",
  "audit_report": {"enabled": true, "hour": 8, "email": "$CLIENT_EMAIL", "timezone": "Europe/Bucharest", "last_sent": ""},
  "server_ip": "$server_ip_detected",
  "master_ip": "$master_ip_detected",
  "email_transport": "internal",
  "internal_email": true,
  "resend_optional": true,
  "is_slave": true,
  "bind_host": "127.0.0.1",
  "bind_port": $PANEL_PORT,
  "mysql_root_pass": "$mysql_pass",
  "node_profile": "$PROFILE",
  "node_roles": "${HOSTPANEL_ROLES:-}"
}
EOF
  chmod 600 "$CONFIG_DIR/config.json"
  # Preserve ALL local config (GSC/SMTP/branding/audit/NS/future fields);
  # installer values only fill gaps, mysql_root_pass syncs from secrets.env.
  if [ -f "$CONFIG_DIR/config.json.hp-preserve" ]; then
    HP_PROFILE_EXPLICIT="${HOSTPANEL_PROFILE:-}" python3 - "$CONFIG_DIR/config.json" "$CONFIG_DIR/config.json.hp-preserve" <<'PY' || true
import json,os,sys
new=json.load(open(sys.argv[1])); old=json.load(open(sys.argv[2]))
merged=dict(old)
for k,v in new.items():
    if merged.get(k) in (None,"",False): merged[k]=v
if new.get("mysql_root_pass"): merged["mysql_root_pass"]=new["mysql_root_pass"]
if os.environ.get("HP_PROFILE_EXPLICIT"): merged["node_profile"]=new["node_profile"]
# q82: completeaza IP/email implicit fara sa suprascrie setari reale existente
import ipaddress as _ipa
def _pub(v):
    try: return _ipa.ip_address(str(v)).is_global
    except Exception: return False
if new.get('server_ip') and not _pub(merged.get('server_ip')): merged['server_ip']=new['server_ip']
if new.get('master_ip') and not merged.get('master_ip'): merged['master_ip']=new['master_ip']
merged.setdefault('email_transport','internal'); merged.setdefault('internal_email',True); merged.setdefault('resend_optional',True)
json.dump(merged,open(sys.argv[1],"w"),indent=2)
PY
    rm -f "$CONFIG_DIR/config.json.hp-preserve"
    chmod 600 "$CONFIG_DIR/config.json"
  fi
  # Keep /root/.my.cnf in sync with the same password: panel tools and
  # mysqldump fall back to it, and a stale copy silently breaks backups.
  if [ -n "$mysql_pass" ]; then
    printf '[client]\nuser=root\npassword=%s\n' "$mysql_pass" > /root/.my.cnf
    chmod 600 /root/.my.cnf
  fi
}

# Existing slaves installed before mysql_root_pass was written to
# config.json: backfill it from secrets.env on update (other fields and
# an already-set password are preserved; file stays 600).
backfill_mysql_pass() {
  [ -f "$CONFIG_DIR/config.json" ] && [ -f "$CONFIG_DIR/secrets.env" ] || return 0
  python3 - "$CONFIG_DIR/config.json" "$CONFIG_DIR/secrets.env" <<'PY'
import json, os, sys
cfg_path, secrets_path = sys.argv[1], sys.argv[2]
try:
    with open(cfg_path, encoding='utf-8') as f:
        cfg = json.load(f)
except Exception:
    sys.exit(0)
if cfg.get('mysql_root_pass'):
    sys.exit(0)
password = ''
try:
    with open(secrets_path, encoding='utf-8') as f:
        for line in f:
            if line.startswith('MYSQL_ROOT_PASSWORD='):
                password = line.split('=', 1)[1].strip().strip('\'"')
                break
except Exception:
    sys.exit(0)
if not password:
    sys.exit(0)
cfg['mysql_root_pass'] = password
tmp = cfg_path + '.tmp'
with open(tmp, 'w', encoding='utf-8') as f:
    json.dump(cfg, f, indent=2)
    f.write('\n')
os.chmod(tmp, 0o600)
os.replace(tmp, cfg_path)
print('[hostpanel] mysql_root_pass backfilled into config.json from secrets.env')
PY
}

# Generic local client state hold/restore (same definition as safe-update):
# data/, server/data, tools/*/data, uploads/avatars/quarantine/reports/
# backups/sessions/storage, token/secret/db/log files, installs.json,
# mcp_service_token.txt and local config/state JSON names. Package = code
# only; fresh install has no hold and starts empty.
hp_local_state() { # action target hold_dir
  python3 - "$1" "$2" "$3" <<'PYEOF_STATE'
import json, os, re, shutil, sys
action, target, hold = sys.argv[1], sys.argv[2], sys.argv[3]
SEG = {'data','uploads','avatars','quarantine','reports','backups','panel-backups','backup','cache','.cache','tmp','__pycache__','su-staging','sessions','storage','local-data','user-data'}
NAMES = {'state.json','internal-secret','sessions.json','site-scan.json','seo-notify.json','zone-tokens.json','cloud-backups.json','installs.json','mcp_service_token.txt','.env','users.json','tickets.json','installations.json','installation-requests.json','servers.json','identity.json','stripe-config.json','wordfence.json','db_mapping.json','dns-state.json','clone.json','site-scan-secret','tools_token.txt'}
RE = re.compile(r'(\.db|\.sqlite3?|\.log|\.jsonl|\.private|\.pem|\.key|\.b64)$|token|secret', re.I)
def is_local(rel):
    parts = [x for x in rel.split(os.sep) if x]
    if not parts: return False
    if '/'.join(parts).startswith('client/phpmyadmin/'):
        return any(x in {'data','cache','.cache','tmp','__pycache__'} for x in parts)
    if any(x in SEG for x in parts): return True
    return parts[-1] in NAMES or bool(RE.search(parts[-1]))
if action == 'hold':
    held = []
    if os.path.isdir(target):
        for dirpath, dirnames, filenames in os.walk(target):
            dirnames[:] = [d for d in dirnames if d != 'node_modules' and not d.startswith('.local-state-hold-') and not d.endswith('.pre-update')]
            for d in list(dirnames):
                rel = os.path.relpath(os.path.join(dirpath, d), target)
                if is_local(rel):
                    dst = os.path.join(hold, rel)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.move(os.path.join(dirpath, d), dst); held.append(rel); dirnames.remove(d)
            for f in filenames:
                rel = os.path.relpath(os.path.join(dirpath, f), target)
                if is_local(rel):
                    dst = os.path.join(hold, rel)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.move(os.path.join(dirpath, f), dst); held.append(rel)
    os.makedirs(hold, exist_ok=True)
    json.dump({'held': held}, open(os.path.join(hold, '.hp-hold-manifest.json'), 'w'))
    print(len(held))
elif action == 'restore':
    held = []
    try: held = json.load(open(os.path.join(hold, '.hp-hold-manifest.json')))['held']
    except Exception:
        for dirpath, dirnames, filenames in os.walk(hold):
            for f in filenames:
                rel = os.path.relpath(os.path.join(dirpath, f), hold)
                if rel != '.hp-hold-manifest.json': held.append(rel)
    missing = []
    for rel in held:
        src, dst = os.path.join(hold, rel), os.path.join(target, rel)
        if not os.path.exists(src):
            if not os.path.exists(dst): missing.append(rel)
            continue
        if os.path.isdir(dst) and not os.path.islink(dst): shutil.rmtree(dst)
        elif os.path.lexists(dst): os.remove(dst)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.move(src, dst)
        for dirpath, dirnames, filenames in os.walk(dst):
            for f in filenames:
                if f in ('internal-secret', '.env') or re.search(r'token|secret', f, re.I):
                    try: os.chmod(os.path.join(dirpath, f), 0o600)
                    except Exception: pass
        if os.path.isfile(dst) and re.search(r'token|secret', os.path.basename(dst), re.I):
            try: os.chmod(dst, 0o600)
            except Exception: pass
    if missing:
        print('MISSING ' + ','.join(missing)); sys.exit(1)
    print(len(held))
PYEOF_STATE
}

# ---------------- package deployment ----------------
deploy_package() { # tarball target_dir
  local tarball="$1" target="$2" staging state_hold=""
  # Poarta zero date master: respinge pachetul inainte de extract/deploy daca
  # listarea contine stare locala/secrete (codul phpMyAdmin Upload este exceptat).
  if tar -tzf "$tarball" | grep -vE '^hostpanel/client/phpmyadmin/' | grep -qE '(^|/)(data|uploads|avatars|quarantine|reports|backups|panel-backups|backup|cache|\.cache|tmp|__pycache__|su-staging)(/|$)|(^|/)(state\.json|internal-secret|sessions\.json|site-scan\.json|seo-notify\.json|zone-tokens\.json|cloud-backups\.json|installs\.json|mcp_service_token\.txt|\.env)$|\.(db|sqlite3?|log|jsonl|private|pem|key|b64)$|[^/]*(token|secret)[^/]*$'; then
    die "Package contaminated with local/master state — refusing to deploy; current installation untouched"
  fi
  staging="$(mktemp -d /tmp/hostpanel-deploy.XXXXXX)"
  tar -xzf "$tarball" -C "$staging"
  # The tarball contains a single top-level directory "hostpanel/"
  local src="$staging/hostpanel"
  [ -d "$src" ] || src="$staging"
  [ -f "$src/server/server.js" ] || die "Package layout unexpected: server/server.js missing"
  # Version files are code, not state: the package must carry them and the
  # deploy below replaces the whole tree, so an update always overwrites
  # version.txt + package.json. Verify BEFORE touching the current install.
  [ -f "$src/server/version.txt" ] || die "Package layout unexpected: server/version.txt missing (refusing to deploy; current installation untouched)"
  [ -f "$src/server/package.json" ] || die "Package layout unexpected: server/package.json missing (refusing to deploy; current installation untouched)"
  local pkg_version
  pkg_version="$(tr -d '[:space:]' < "$src/server/version.txt")"
  # Pastreaza TOATA starea locala a clientului; pachetul aduce doar cod.
  # Instalare noua: nu exista state_hold, deci clientul porneste gol ca date
  # (GSC Nu implicit in cod, scanare goala, date locale de client goale).
  # Hold-ul e pe acelasi filesystem ca target-ul (mv atomic, nu /tmp).
  if [ -d "$target" ]; then
    state_hold="$(mktemp -d "$(dirname "$target")/.hostpanel-state.XXXXXX")"
    local held_count; held_count="$(hp_local_state hold "$target" "$state_hold")"
    log "Local client state held for update: ${held_count} item(s)"
  fi
  rm -rf "$target"
  if ! mv "$src" "$target"; then
    mkdir -p "$target"
    [ -n "$state_hold" ] && hp_local_state restore "$target" "$state_hold" || true
    die "Package deploy failed - local client state restored to $target"
  fi
  if [ -n "$state_hold" ] && [ -d "$state_hold" ]; then
    local restored_count
    restored_count="$(hp_local_state restore "$target" "$state_hold")" || die "Local client state restore incomplete - hold kept at $state_hold"
    rm -rf "$state_hold"
    log "Local client state restored after update: ${restored_count} item(s) verified"
  fi
  rm -rf "$staging"
  log "Deployed panel version: $pkg_version"
  log "Installing Node dependencies…"
  if [ -f "$target/server/package-lock.json" ]; then
    ( cd "$target/server" && npm ci --omit=dev --no-audit --no-fund )
  else
    ( cd "$target/server" && npm install --omit=dev --no-audit --no-fund )
  fi
}

# ---------------- hardened service configuration ----------------
configure_logrotate_journald() {
  # hpLogrotateCanonical2027: single canonical logrotate file (master+client).
  # Legacy duplicates (hostpanel-pm2, hostpanel-www-logs, www-logs and backup
  # copies inside /etc/logrotate.d, e.g. *.bak-*) made logrotate.service fail
  # with "duplicate log entry"; move them out (kept in backups for rollback).
  local lr_backup_dir=""
  local lr_f lr_name
  for lr_f in /etc/logrotate.d/hostpanel /etc/logrotate.d/hostpanel-pm2 /etc/logrotate.d/hostpanel-www-logs /etc/logrotate.d/www-logs /etc/logrotate.d/*.bak /etc/logrotate.d/*.bak-* /etc/logrotate.d/*.backup /etc/logrotate.d/*.backup-*; do
    [ -f "$lr_f" ] || continue
    lr_name=$(basename "$lr_f")
    case "$lr_name" in
      hostpanel|hostpanel-pm2|hostpanel-www-logs|www-logs) ;;
      *) grep -qE '/root/\.pm2|/var/www/\*/logs|/var/log/hostpanel' "$lr_f" 2>/dev/null || continue ;;
    esac
    if [ -z "$lr_backup_dir" ]; then
      lr_backup_dir="/opt/hostpanel/backups/logrotate-legacy-$(date +%Y%m%d%H%M%S)"
      mkdir -p "$lr_backup_dir" 2>/dev/null || lr_backup_dir=""
    fi
    [ -n "$lr_backup_dir" ] && mv "$lr_f" "$lr_backup_dir/$lr_name" 2>/dev/null || true
  done
  cat > /etc/logrotate.d/hostpanel <<'LR'
# HostPanel log rotation (managed; single canonical file - do not duplicate)
# hpLogrotateCanonical2027
/root/.pm2/logs/*.log /root/.pm2/pm2.log /var/log/hostpanel/*.log /var/log/hostpanel-system-logs.log {
    daily
    maxsize 20M
    rotate 7
    compress
    missingok
    notifempty
    copytruncate
    su root root
}
/var/www/*/logs/*.log {
    daily
    maxsize 100M
    rotate 7
    compress
    missingok
    notifempty
    copytruncate
    su root root
}
LR
  chmod 644 /etc/logrotate.d/hostpanel 2>/dev/null || true
  if command -v logrotate >/dev/null 2>&1; then
    logrotate --debug /etc/logrotate.conf > /var/log/hostpanel-logrotate-debug.log 2>&1 || true
  fi
  printf '#!/bin/sh\n/usr/sbin/logrotate /etc/logrotate.conf >/dev/null 2>&1\n' > /etc/cron.hourly/logrotate-hostpanel
  chmod +x /etc/cron.hourly/logrotate-hostpanel
  mkdir -p /etc/systemd/journald.conf.d
  printf '[Journal]\nSystemMaxUse=200M\nSystemKeepFree=2G\nMaxRetentionSec=7day\n' > /etc/systemd/journald.conf.d/hostpanel.conf
  systemctl restart systemd-journald >/dev/null 2>&1 || true
  log "Logrotate maxsize + jurnal plafonat (200M) configurate"
}
configure_systemd() {
  cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=HostPanel
After=network.target mysql.service mariadb.service

[Service]
Type=simple
WorkingDirectory=$INSTALL_DIR/server
Environment=NODE_ENV=production
Environment=HOST=127.0.0.1
Environment=PORT=$PANEL_PORT
Environment=HOSTPANEL_CONFIG_DIR=$CONFIG_DIR
ExecStart=/usr/bin/node $INSTALL_DIR/server/server.js
Restart=always
RestartSec=2
RestartSec=5
# The panel manages system services (Nginx, mail, DNS) and therefore runs
# as root; exposure is limited by the localhost bind + Nginx reverse proxy.
User=root

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME"
}

# Snippet nginx Roundcube (acelasi continut managed ca in panou/scriptul
# tools/roundcube-ensure.sh, care il actualizeaza la pornire/update).
ensure_roundcube_nginx_snippet() {
  local docroot="/var/lib/roundcube/public_html" sock
  [ -f /usr/share/roundcube/index.php ] && [ ! -f /var/lib/roundcube/public_html/index.php ] && docroot="/usr/share/roundcube"
  sock="$(ls /run/php/php*-fpm.sock 2>/dev/null | sort -V | tail -1)"
  [ -n "$sock" ] && sock="unix:$sock" || sock="unix:/run/php/php8.3-fpm.sock"
  mkdir -p /etc/nginx/snippets /etc/nginx/conf.d
  cat > /etc/nginx/conf.d/hostpanel-roundcube.conf <<'EOF'
# HostPanel Roundcube login rate-limit (managed by panel)
limit_req_zone $binary_remote_addr zone=hp_roundcube:10m rate=30r/m;
EOF
  cat > /etc/nginx/snippets/hostpanel-roundcube.conf <<EOF
# HostPanel Roundcube (managed by panel, do not edit manually)
location = /roundcube { return 301 /roundcube/; }
location /roundcube/ {
    alias $docroot/;
    index index.php;
    client_max_body_size 25m;
    location ~ ^/roundcube/(installer|config|SQL|temp|logs|bin)/ {
        deny all;
        return 404;
    }
    location ~ ^/roundcube/(.+\\.php)\$ {
        alias $docroot/\$1;
        limit_req zone=hp_roundcube burst=10 nodelay;
        fastcgi_pass $sock;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME \$request_filename;
        include fastcgi_params;
        fastcgi_param HTTPS \$https;
    }
    location ~* ^/roundcube/(.+\\.(jpg|jpeg|gif|css|png|js|ico|html|xml|txt|woff|woff2|ttf|svg|map))\$ {
        alias $docroot/\$1;
        expires 30d;
        access_log off;
    }
}
EOF
}

configure_nginx_limits() {
  # Verified on the production master (2026-12-26): prevent nginx
  # "Too many open files" failures under panel/site load. Idempotent and
  # conservative: only these three directives are normalized, with a
  # timestamped backup and nginx -t validation/rollback on failure.
  [ -f /etc/nginx/nginx.conf ] || return 0
  python3 - <<'PYEOF_NGINX_LIMITS'
import os, re, shutil, subprocess, sys, time
path = '/etc/nginx/nginx.conf'
cur = open(path).read()
new = cur
# Top-level worker file-descriptor limit.
if re.search(r'(?m)^\s*worker_rlimit_nofile\s+\d+\s*;', new):
    new = re.sub(r'(?m)^\s*worker_rlimit_nofile\s+\d+\s*;', 'worker_rlimit_nofile 65535;', new, count=1)
else:
    new = re.sub(r'(?m)^(worker_processes\s+[^;]+;\s*)$', r'\1\nworker_rlimit_nofile 65535;', new, count=1)
    if 'worker_rlimit_nofile 65535;' not in new:
        new = 'worker_rlimit_nofile 65535;\n' + new
# Events block connection capacity and accept behavior.
if re.search(r'worker_connections\s+\d+\s*;', new):
    new = re.sub(r'worker_connections\s+\d+\s*;', 'worker_connections 4096;', new, count=1)
elif re.search(r'(?m)^events\s*\{', new):
    new = re.sub(r'(?m)^(events\s*\{\s*)$', r'\1\n\tworker_connections 4096;', new, count=1)
if re.search(r'multi_accept\s+(on|off)\s*;', new):
    new = re.sub(r'multi_accept\s+(on|off)\s*;', 'multi_accept on;', new, count=1)
elif re.search(r'worker_connections\s+4096\s*;', new):
    new = re.sub(r'(worker_connections\s+4096\s*;)', r'\1 multi_accept on;', new, count=1)
if new == cur:
    print('nginx descriptor limits already configured')
    sys.exit(0)
backup = path + '.hostpanel-backup-' + time.strftime('%Y%m%d%H%M%S')
shutil.copy2(path, backup)
tmp = path + '.hostpanel-tmp'
with open(tmp, 'w') as f:
    f.write(new)
os.replace(tmp, path)
test = subprocess.run(['nginx', '-t'], capture_output=True, text=True)
if test.returncode != 0:
    shutil.copy2(backup, path)
    print('nginx -t failed; restored backup ' + backup, file=sys.stderr)
    print((test.stderr or test.stdout)[-1000:], file=sys.stderr)
    sys.exit(1)
print('nginx descriptor limits configured (worker_rlimit_nofile 65535, worker_connections 4096, multi_accept on); backup ' + backup)
PYEOF_NGINX_LIMITS
}

configure_nginx() {
  local _prof="${PROFILE:-full}"
  if [ "$_prof" = "full" ] && [ -f /etc/hostpanel/config.json ]; then _prof="$(python3 -c 'import json;print(json.load(open("/etc/hostpanel/config.json")).get("node_profile","full"))' 2>/dev/null || echo full)"; fi
  if [ "$_prof" != "full" ]; then
    log "Profil nod ($_prof): fara panou public — vhost implicit 404 (nodul se administreaza din panoul principal)"
    cat > /etc/nginx/sites-available/hostpanel <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    access_log /var/log/nginx/hostpanel-access.log;
    error_log  /var/log/nginx/hostpanel-error.log;
    location / { return 404; }
}
EOF
    ln -sf /etc/nginx/sites-available/hostpanel /etc/nginx/sites-enabled/hostpanel
    rm -f /etc/nginx/sites-enabled/default
    if nginx -t; then systemctl reload nginx || warn "nginx reload failed"; else warn "nginx -t failed"; fi
    return 0
  fi
  # Local reverse proxy: panel stays on 127.0.0.1:$PANEL_PORT.
  # Public HTTPS: the master allocates <username>.panel.host-panel.site
  # with an A record pointing at THIS VPS; certbot issues a local
  # certificate for it (see configure_panel_domain after registration).
  # If the client uses their own domain, certbot issues a local certificate.
  local server_name="${PANEL_DOMAIN:-_}"
  ensure_roundcube_nginx_snippet
  cat > /etc/nginx/sites-available/hostpanel <<EOF
server {
    include /etc/nginx/snippets/hostpanel-roundcube.conf; # hostpanel-roundcube
    listen 80;
    server_name $server_name;
    access_log /var/log/nginx/hostpanel-access.log;
    error_log  /var/log/nginx/hostpanel-error.log;

    # Security headers (CSP without unsafe-eval, matching the hardened master)
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    # Never serve configuration or secret files
    location ~* (_live_config\.json|_users\.json|config\.json|users\.json|\.env|\.pem|\.key)$ {
        deny all;
        return 404;
    }

    location / {
        proxy_pass http://127.0.0.1:$PANEL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
  ln -sf /etc/nginx/sites-available/hostpanel /etc/nginx/sites-enabled/hostpanel
  rm -f /etc/nginx/sites-enabled/default
  if nginx -t; then systemctl reload nginx || warn "nginx reload failed — panel stays on 127.0.0.1:$PANEL_PORT"; else warn "nginx -t failed — panel stays on 127.0.0.1:$PANEL_PORT"; fi
  if [ -n "$PANEL_DOMAIN" ]; then
    log "Requesting Let's Encrypt certificate for $PANEL_DOMAIN…"
    certbot --nginx -d "$PANEL_DOMAIN" --non-interactive --agree-tos \
      -m "$CLIENT_EMAIL" --redirect \
      || warn "certbot failed for $PANEL_DOMAIN — panel reachable over HTTP meanwhile; re-run: certbot --nginx -d $PANEL_DOMAIN"
  fi
}


harden_ssh_and_mail() {
  # Optional: install a public key passed via HOSTPANEL_SSH_KEY so key-only
  # hardening never locks the owner out.
  if [ -n "${HOSTPANEL_SSH_KEY:-}" ]; then
    install -d -m 0700 /root/.ssh
    touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
    grep -qxF "$HOSTPANEL_SSH_KEY" /root/.ssh/authorized_keys \
      || echo "$HOSTPANEL_SSH_KEY" >> /root/.ssh/authorized_keys
    log "SSH public key installed from HOSTPANEL_SSH_KEY"
  fi
  install -d -m 0755 /etc/ssh/sshd_config.d
  if [ -s /root/.ssh/authorized_keys ]; then
    log "Hardening SSH (key-only root, MaxAuthTries 3)…"
    warn "Password SSH login will be disabled NOW (an SSH key exists in /root/.ssh/authorized_keys). Your current session stays connected; reconnect with the key or use the panel. To re-enable password login: set PasswordAuthentication yes in /etc/ssh/sshd_config.d/99-hostpanel.conf and reload ssh."
    cat > /etc/ssh/sshd_config.d/99-hostpanel.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
MaxAuthTries 3
EOF
  else
    # No key on the box: disabling password auth would lock the owner out.
    # Keep password login, limit attempts, and tell the owner to add a key.
    warn "No SSH key found in /root/.ssh/authorized_keys — keeping password login (MaxAuthTries 3, fail2ban active). Add a key and set PasswordAuthentication no in /etc/ssh/sshd_config.d/99-hostpanel.conf, or reinstall with HOSTPANEL_SSH_KEY."
    cat > /etc/ssh/sshd_config.d/99-hostpanel.conf <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
MaxAuthTries 3
EOF
  fi
  sshd -t && systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true


# SMTP submission v3 (2026-12-25): Roundcube trimite prin
# tls://127.0.0.1:587, dar serviciul "submission" din master.cf e implicit
# comentat in Ubuntu -> "SMTP Error: Connection to server failed".
# Asiguram idempotent submission 587 + submissions 465, cu backup,
# postfix check si rollback la esec. Acelasi bloc ca in panou (server.js).
ensure_postfix_submission() {
  [ -f /etc/postfix/master.cf ] || return 0
  python3 - <<'PYEOF_SUB'
import os, shutil, subprocess, sys, time
path = '/etc/postfix/master.cf'
cur = open(path).read()
block = """# hostpanel-submission-v3 (managed by panel, do not edit manually)
submission inet n       -       y       -       -       smtpd
  -o syslog_name=postfix/submission
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_tls_auth_only=yes
  -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING
submissions inet n       -       y       -       -       smtpd
  -o syslog_name=postfix/submissions
  -o smtpd_tls_wrappermode=yes
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING
2525 inet n       -       y       -       -       smtpd
  -o syslog_name=postfix/submission2525
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_tls_auth_only=yes
  -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING
"""
lines = cur.split('\n'); out = []; i = 0
import re
while i < len(lines):
    line = lines[i]
    if line.startswith('# hostpanel-submission-v3'):
        i += 1; continue
    if re.match(r'\s*#?\s*(submissions?|2525)\s+inet\s', line):
        i += 1
        while i < len(lines) and re.match(r'\s*#?\s*-o\s', lines[i]):
            i += 1
        continue
    out.append(line); i += 1
base = re.sub(r'\n{3,}', '\n\n', '\n'.join(out)).rstrip('\n')
nxt = base + '\n\n' + block
if nxt == cur:
    print('submission deja asigurat'); sys.exit(0)
os.makedirs('/opt/hostpanel/backups', exist_ok=True)
bak = '/opt/hostpanel/backups/postfix-master.cf.bak-' + str(int(time.time()))
shutil.copy2(path, bak)
open(path, 'w').write(nxt)
r = subprocess.run(['postfix', 'check'], capture_output=True, text=True)
if r.returncode != 0:
    shutil.copy2(bak, path)
    print('postfix check esuat, rollback:', (r.stdout + r.stderr)[:300]); sys.exit(1)
print('submission 587 + submissions 465 + alternativ 2525 asigurate')
PYEOF_SUB
  # Certificat TLS pentru STARTTLS (snakeoil sau generat local)
  local cert key
  cert="$(postconf -h smtpd_tls_cert_file 2>/dev/null || true)"
  key="$(postconf -h smtpd_tls_key_file 2>/dev/null || true)"
  if [ -z "$cert" ] || [ ! -f "$cert" ] || [ -z "$key" ] || [ ! -f "$key" ]; then
    if [ -f /etc/ssl/certs/ssl-cert-snakeoil.pem ] && [ -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
      postconf -e "smtpd_tls_cert_file=/etc/ssl/certs/ssl-cert-snakeoil.pem" "smtpd_tls_key_file=/etc/ssl/private/ssl-cert-snakeoil.key" || true
    else
      openssl req -x509 -nodes -days 3650 -newkey rsa:2048 -keyout /etc/postfix/hostpanel-smtp.key -out /etc/postfix/hostpanel-smtp.pem -subj "/CN=localhost" >/dev/null 2>&1 || true
      chmod 600 /etc/postfix/hostpanel-smtp.key 2>/dev/null || true
      postconf -e "smtpd_tls_cert_file=/etc/postfix/hostpanel-smtp.pem" "smtpd_tls_key_file=/etc/postfix/hostpanel-smtp.key" || true
    fi
  fi
  # Config Roundcube SMTP v3 (bloc final, castiga peste valorile vechi)
  local rc_f
  for rc_f in /etc/roundcube/hostpanel.inc.php /etc/roundcube/config.inc.php; do
    if [ -f "$rc_f" ] && ! grep -q 'hostpanel-webmail-smtp-v3' "$rc_f" 2>/dev/null; then
      mkdir -p /opt/hostpanel/backups
      cp -a "$rc_f" "/opt/hostpanel/backups/roundcube-smtp-v3-$(basename "$rc_f").bak-$(date +%s)" 2>/dev/null || true
      cat >> "$rc_f" <<'EOF_RC3'

// hostpanel-webmail-smtp-v3: SMTP submission local 587 STARTTLS
$config['imap_host'] = 'ssl://127.0.0.1:993';
$config['imap_conn_options'] = array('ssl' => array('verify_peer' => false, 'verify_peer_name' => false));
$config['smtp_host'] = 'tls://127.0.0.1:587';
$config['smtp_user'] = '%u';
$config['smtp_pass'] = '%p';
$config['smtp_conn_options'] = array('ssl' => array('verify_peer' => false, 'verify_peer_name' => false));
$config['force_https'] = true;
$config['use_https'] = true;
EOF_RC3
      chown root:www-data "$rc_f" 2>/dev/null || true
      chmod 640 "$rc_f" 2>/dev/null || true
    fi
  done
}

# Outbound mail v4 (2026-12-25, hostpanel-outbound-mail-v4): identitate
# Postfix FQDN determinista (myhostname/smtp_helo_name/mailname), altfel
# Postfix mosteneste hostname-ul VPS-ului (ex. "test") si Gmail respinge
# mailul. Acelasi algoritm ca hpEnsurePostfixIdentity din panou (server.js):
# master cu FQDN valid existent nu se schimba; clientul primeste
# mail.<domeniu mailbox primar>, altfel hostname-ul panoului. Backup,
# postfix check, rollback, restart doar daca s-a schimbat ceva.
ensure_postfix_identity() {
  [ -f /etc/postfix/main.cf ] || return 0
  HP_PANEL_DOMAIN="${PANEL_DOMAIN:-}" python3 - <<'PYEOF_ID'
import json, os, re, shutil, subprocess, sys, time
DOMAIN_RE = re.compile(r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$')
def valid_fqdn(h):
    h = (h or '').strip().lower().rstrip('.')
    return bool(DOMAIN_RE.match(h)) and not re.search(r'\.(invalid|local|example|test|localhost)$', h)
def postconf(names):
    try:
        out = subprocess.run(['postconf', '-h'] + names, capture_output=True, text=True, timeout=15).stdout.split('\n')
    except Exception:
        out = []
    return {n: (out[i].strip() if i < len(out) else '') for i, n in enumerate(names)}
cfg = {}
try:
    cfg = json.load(open('/etc/hostpanel/config.json'))
except Exception:
    pass
is_master = not (cfg.get('is_slave') is True or (cfg.get('master_url') and cfg.get('owner_username')))
panel_host = (os.environ.get('HP_PANEL_DOMAIN') or cfg.get('panel_domain') or '').strip().lower().rstrip('.')
counts = {}
try:
    for line in open('/etc/dovecot/users'):
        em = line.split(':')[0].strip().lower()
        if '@' in em:
            d = em.split('@', 1)[1]
            if DOMAIN_RE.match(d):
                counts[d] = counts.get(d, 0) + 1
except Exception:
    pass
primary = sorted(counts, key=lambda d: (-counts[d], d))[0] if counts else ''
if not primary:
    try:
        zones = sorted(f[3:] for f in os.listdir('/etc/bind/zones')
                       if f.startswith('db.') and DOMAIN_RE.match(f[3:])
                       and f[3:] != panel_host and not re.match(r'^(mail|webmail|ns\d+)\.', f[3:]))
        primary = zones[0] if zones else ''
    except Exception:
        pass
cur = postconf(['myhostname', 'smtp_helo_name', 'mydomain', 'myorigin', 'mydestination', 'smtpd_banner', 'inet_protocols'])
existing = cur['myhostname'].strip().lower().rstrip('.')
if is_master and valid_fqdn(existing):
    hostname = existing
elif primary:
    hostname = 'mail.' + primary
elif valid_fqdn(panel_host):
    hostname = panel_host
elif valid_fqdn(existing):
    hostname = existing
else:
    print('identitate outbound: niciun hostname FQDN determinabil, nu schimb nimic')
    sys.exit(1)
domain = hostname[5:] if hostname.startswith('mail.') and DOMAIN_RE.match(hostname[5:]) else \
    (cur['mydomain'].lower() if valid_fqdn(cur['mydomain']) else '.'.join(hostname.split('.')[1:]))
desired = {
    'myhostname': hostname,
    'smtp_helo_name': hostname,
    'mydomain': domain,
    'myorigin': domain,
    'mydestination': '$myhostname, localhost.$mydomain, localhost',
    'smtpd_banner': '$myhostname ESMTP $mail_name (Ubuntu)',
    'inet_protocols': 'ipv4',
}
expanded = dict(desired)
expanded['mydestination'] = hostname + ', localhost.' + domain + ', localhost'
changed = []
for k, v in desired.items():
    # postconf -h intoarce $referintele neexpandate: acceptam sablonul sau forma expandata
    if k == 'smtpd_banner':
        if not (cur[k].startswith(hostname + ' ESMTP ') or cur[k].startswith('$myhostname ESMTP')):
            changed.append(k)
    elif cur[k] != v and cur[k] != expanded[k]:
        changed.append(k)
try:
    mailname = open('/etc/mailname').read().strip().lower()
except Exception:
    mailname = ''
if not changed and mailname == hostname:
    print('identitate outbound deja asigurata: ' + hostname)
    sys.exit(0)
os.makedirs('/opt/hostpanel/backups', exist_ok=True)
stamp = str(int(time.time()))
bak = '/opt/hostpanel/backups/postfix-main.cf.bak-' + stamp
shutil.copy2('/etc/postfix/main.cf', bak)
if mailname:
    open('/opt/hostpanel/backups/mailname.bak-' + stamp, 'w').write(mailname + '\n')
if changed:
    subprocess.run(['postconf', '-e'] + [k + '=' + desired[k] for k in changed], capture_output=True, text=True)
open('/etc/mailname', 'w').write(hostname + '\n')
r = subprocess.run(['postfix', 'check'], capture_output=True, text=True)
if r.returncode != 0:
    shutil.copy2(bak, '/etc/postfix/main.cf')
    if mailname:
        open('/etc/mailname', 'w').write(mailname + '\n')
    print('postfix check esuat, rollback identitate:', (r.stdout + r.stderr)[:300])
    sys.exit(1)
after = postconf(['myhostname', 'smtp_helo_name'])
if after['myhostname'] != hostname or after['smtp_helo_name'] != hostname:
    print('verificare identitate esuata:', after)
    sys.exit(1)
subprocess.run(['systemctl', 'restart', 'postfix'], capture_output=True, text=True)
print('identitate outbound asigurata: myhostname/smtp_helo_name/mailname=' + hostname)
PYEOF_ID
}

  if [ "$ENABLE_MAIL" = "1" ]; then
    log "Hardening mail (Dovecot: no plaintext auth; Postfix: TLS)…"
    install -d -m 0755 /etc/dovecot/conf.d
    cat > /etc/dovecot/conf.d/99-hostpanel.conf <<'EOF'
disable_plaintext_auth = yes
ssl = required
EOF
    postconf -e "smtpd_tls_security_level=may" "smtp_tls_security_level=may" "smtpd_tls_auth_only=yes" || true
    ensure_postfix_submission || warn "SMTP submission ensure failed"
    ensure_postfix_identity || warn "Postfix outbound identity ensure failed (panel retries at startup)"
    systemctl restart dovecot postfix || true
  fi
}

# ---------------- registration with the master ----------------
# Flow (design 1b, new): the installer generates the signed identity and
# sends a signed installation request with the client email. The MASTER
# creates the account in "pending" state and emails the activation link
# itself (master Resend key, domain-restricted). The client sets their own
# password via that link; the master then activates the account, allocates
# the HTTPS subdomain and accepts the installation registration.
# The MySQL password is never sent; no password is ever received.
register_with_master() {
  log "Generating the signed installation identity (Ed25519)…"
  install -d -m 0700 "$CONFIG_DIR"
  cat > "$INSTALL_DIR/server/identity/register-installation.mjs" <<'MJS'
// register-installation.mjs — runs on the slave at install time.
// Sends a signed installation request to the master, waits for the client
// to activate the account via the email link, then completes the signed
// registration. Prints JSON: { install_id, panel_url, username }.
import crypto from 'node:crypto';
import { ensureIdentity, createSlaveClient } from './slave-client.js';
import { canonicalRegistration } from './master-auth.js';

const masterUrl = process.env.HOSTPANEL_MASTER_URL;
const email = process.env.HOSTPANEL_EMAIL;
const waitSec = Number(process.env.HOSTPANEL_ACTIVATION_WAIT || 900);
const enrollToken = process.env.HOSTPANEL_ENROLL_TOKEN || '';
const dir = process.env.HOSTPANEL_CONFIG_DIR || '/etc/hostpanel';
if (!masterUrl || !email) { console.error('missing env'); process.exit(2); }

const state = ensureIdentity(dir);
const sign = (msg) => crypto.sign(null, Buffer.from(msg, 'utf8'),
  crypto.createPrivateKey(state.privateKeyPem)).toString('base64');

// 1. Signed installation request (proof of key possession; email only —
//    no passwords, no database credentials ever leave this server).
let r = null, req = {}; /* hp686-ratelimit: la 429 asteapta retry_after si reia cererea, fara reinstalare */
for (let attempt = 0; attempt < 12; attempt++) {
  const ts = Date.now(), nonce = crypto.randomUUID();
  const proof = sign(canonicalRegistration('pending', email, ts, nonce));
  r = await fetch(masterUrl + '/api/installations/request', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      email, public_key: state.publicKeyPem,
      timestamp: ts, nonce, proof,
    ...(enrollToken ? { enroll_token: enrollToken } : {}),
  }),
});
req = await r.json().catch(() => ({}));
  if (r.ok) break;
  if (r.status === 429) { const waitS = Math.min(120, Math.max(10, Number(req.retry_after_sec) || 60)); console.error('request_failed: prea_multe_incercari — astept ' + waitS + 's si reiau cererea de activare'); await new Promise(res => setTimeout(res, waitS * 1000)); continue; }
  break;
}
if (!r.ok) { console.error('request_failed: ' + (req.error || r.status) + ' — checking activation status anyway (resume)'); }
else console.error('Activation email sent by the master to ' + email);
console.error('Waiting for activation (up to ' + waitSec + 's)…');

// 2. Poll the signed status endpoint until the account is activated.
const deadline = Date.now() + waitSec * 1000;
let status = null;
while (Date.now() < deadline) {
  const t2 = Date.now(), n2 = crypto.randomUUID();
  const p2 = sign(canonicalRegistration('status', email, t2, n2));
  const s = await fetch(masterUrl + '/api/installations/request/status', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, public_key: state.publicKeyPem, timestamp: t2, nonce: n2, proof: p2 }),
  });
  status = await s.json().catch(() => ({}));
  if (s.ok && status.state === 'active') break;
  await new Promise(res => setTimeout(res, 15000));
}
if (!status || status.state !== 'active') {
  console.error('activation_timeout: re-run "install.sh" after activating, or finish later from the panel');
  process.exit(3);
}

// 3. Complete the signed registration with the activated owner + subdomain.
const slave = createSlaveClient({
  dir, masterUrl,
  panelDomain: status.panel_domain,
  ownerUsername: status.username,
});
const identity = await slave.register();
console.log(JSON.stringify({
  install_id: identity.install_id,
  username: status.username,
  panel_url: status.panel_url || ('https://' + status.panel_domain),
}));
MJS

  local out
  out="$(HOSTPANEL_MASTER_URL="$MASTER_URL" HOSTPANEL_EMAIL="$CLIENT_EMAIL" \
    HOSTPANEL_ACTIVATION_WAIT="$ACTIVATION_WAIT_SEC" HOSTPANEL_ENROLL_TOKEN="${HOSTPANEL_ENROLL_TOKEN:-}" HOSTPANEL_CONFIG_DIR="$CONFIG_DIR" \
    node "$INSTALL_DIR/server/identity/register-installation.mjs")" || { log "Inregistrarea a esuat temporar — reiau doar pasul de inregistrare dupa 60s (fara reinstalare)"; sleep 60; out="$(HOSTPANEL_MASTER_URL="$MASTER_URL" HOSTPANEL_EMAIL="$CLIENT_EMAIL" HOSTPANEL_ACTIVATION_WAIT="$ACTIVATION_WAIT_SEC" HOSTPANEL_ENROLL_TOKEN="${HOSTPANEL_ENROLL_TOKEN:-}" HOSTPANEL_CONFIG_DIR="$CONFIG_DIR" node "$INSTALL_DIR/server/identity/register-installation.mjs")" || die "Registration with the master failed (see log above). The panel is installed locally and activation is pending on the master — re-run only the registration step after activating, no reinstall needed."; } # hp686-modal
  PANEL_URL="$(printf '%s' "$out" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{console.log(JSON.parse(d).panel_url||"")}catch{console.log("")}})')"
  OWNER_USERNAME="$(printf '%s' "$out" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{console.log(JSON.parse(d).username||"")}catch{console.log("")}})')"
  # Persist the owner username for the panel's slave client
  node -e 'const fs=require("fs");const p=process.argv[1];const c=JSON.parse(fs.readFileSync(p,"utf8"));c.owner_username=process.argv[2];c.panel_domain=process.argv[3];fs.writeFileSync(p,JSON.stringify(c,null,2),{mode:0o600});' \
    "$CONFIG_DIR/config.json" "$OWNER_USERNAME" "${PANEL_URL#https://}"
  log "Registered with the master. Panel URL: $PANEL_URL"
}

# After registration, the master has allocated the panel subdomain with an
# A record pointing at this VPS. Wait for DNS to become visible, then set
# the Nginx server_name and issue the local Let's Encrypt certificate.
configure_panel_domain() {
  local _prof2="${PROFILE:-full}"
  if [ "$_prof2" = "full" ] && [ -f /etc/hostpanel/config.json ]; then _prof2="$(python3 -c 'import json;print(json.load(open("/etc/hostpanel/config.json")).get("node_profile","full"))' 2>/dev/null || echo full)"; fi
  if [ "$_prof2" != "full" ]; then
    log "Profil nod ($_prof2): fara domeniu public de panou (fara vhost/certificat) — nodul se administreaza din panoul principal"
    return 0
  fi
  if [ -z "${PANEL_URL:-}" ]; then
    warn "No panel URL from the master — skipping panel domain HTTPS setup (panel stays reachable via this server's IP on port 80)"
    return 0
  fi
  if [ -n "$PANEL_DOMAIN" ]; then
    log "Panel domain already configured: $PANEL_DOMAIN"
    return 0
  fi
  PANEL_DOMAIN="${PANEL_URL#https://}"
  PANEL_DOMAIN="${PANEL_DOMAIN%%/*}"
  log "Panel domain allocated by master: $PANEL_DOMAIN — waiting for DNS…"
  local i resolved=""
  for i in $(seq 1 12); do
    resolved="$(dig +short @8.8.8.8 "$PANEL_DOMAIN" A 2>/dev/null | head -n1 || true)"
    [ -n "$resolved" ] && break
    sleep 15
  done
  if [ -n "$resolved" ]; then
    log "DNS resolves: $PANEL_DOMAIN -> $resolved"
  else
    warn "DNS for $PANEL_DOMAIN not visible yet after ~3 min — trying certbot anyway"
  fi
  configure_nginx || warn "Panel domain HTTPS setup incomplete — panel reachable via this server's IP meanwhile"
}

health_check() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PANEL_PORT/api/health" 2>/dev/null || echo 000)
    if [ "$code" = "200" ]; then
      local lcode
      lcode=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:$PANEL_PORT/api/login" 2>/dev/null || echo 000)
      case "$lcode" in 400|401|429) log "Health check OK (health 200 + login $lcode)"; return 0 ;; esac
    fi
    # Panou vechi (fara /api/health) la rollback: raspunsul pe / ajunge.
    if [ "$code" = "404" ] && curl -fsS "http://127.0.0.1:$PANEL_PORT/" >/dev/null 2>&1; then
      log "Health check OK (legacy panel responding on 127.0.0.1:$PANEL_PORT)"
      return 0
    fi
    sleep 3
  done
  return 1
}

# ---------------- commands ----------------
# Swap + filesystem rule (proprietarul panoului 2026-12-24): Trial client disk is
# enlarged to 10GB, RAM ~2GB -> swap target 2GB when the disk safely allows.
# Very small disk (<6GB): never force 2GB (that filled a 4.84GB Trial VPS to
# 100%); use 512MB or warn lightweight. Larger/master machines: swap scales
# with resources separately and is never shrunk here.
hp_swap_target_mb() { # ram_kb disk_total_kb disk_free_kb -> target MB (0 = none safe)
  python3 - "$1" "$2" "$3" <<'PYEOF_SWAP'
import sys
ram, total, free = (int(x) for x in sys.argv[1:4])
GB = 1024 * 1024
if total < 6 * GB:
    target = 512
elif total < 9 * GB:
    target = 1024
else:
    target = 2048
if ram >= 8 * GB and total >= 80 * GB:
    target = 4096
# Never fill the disk at boot: keep >=1.5GB and >=15% free after swap
# (>=1GB free for the 512MB lightweight case), stepping down as needed.
while target > 0:
    need_free = max(1024 * 1024, int(total * 0.15)) if target > 512 else 1024 * 1024
    if free - target * 1024 >= need_free:
        break
    target = {4096: 2048, 2048: 1024, 1024: 512, 512: 0}[target]
print(target)
PYEOF_SWAP
}
check_filesystem_expand() {
  # After a VPS disk enlargement (e.g. Trial -> 10GB) the filesystem may not
  # have grown yet. Compare block device vs filesystem; online-grow ext/xfs
  # only when the device is already bigger. Never repartition, never shrink.
  local src fs_kb dev_bytes fstype
  src="$(findmnt -no SOURCE / 2>/dev/null || true)"
  fs_kb="$(df -Pk / 2>/dev/null | awk 'NR==2{print $2+0}')"
  local free_kb; free_kb="$(df -Pk / 2>/dev/null | awk 'NR==2{print $4+0}')"
  log "Disk check: filesystem $((fs_kb/1024))MB total, $((free_kb/1024))MB free, source ${src:-unknown}"
  [ -n "$src" ] && [ -b "$src" ] || return 0
  dev_bytes="$(lsblk -bno SIZE "$src" 2>/dev/null | head -n1 || true)"
  [ -n "$dev_bytes" ] || return 0
  local dev_kb=$((dev_bytes/1024))
  if [ "$dev_kb" -gt $((fs_kb + 524288)) ]; then
    fstype="$(findmnt -no FSTYPE / 2>/dev/null || true)"
    warn "Filesystem not yet expanded after disk enlargement: device $((dev_kb/1024))MB vs filesystem $((fs_kb/1024))MB ($fstype) - attempting online resize"
    case "$fstype" in
      ext2|ext3|ext4) resize2fs "$src" >/dev/null 2>&1 && log "Filesystem expanded online (resize2fs): now $(df -Pk / | awk 'NR==2{print int($2/1024)}')MB total, $(df -Pk / | awk 'NR==2{print int($4/1024)}')MB free" || warn "resize2fs failed - filesystem resize still needed (growpart/resize2fs by provider or admin); continuing without forcing" ;;
      xfs) xfs_growfs / >/dev/null 2>&1 && log "Filesystem expanded online (xfs_growfs)" || warn "xfs_growfs failed - filesystem resize still needed; continuing" ;;
      *) warn "Filesystem type $fstype needs manual resize after disk enlargement; continuing" ;;
    esac
  else
    log "Filesystem already expanded to device size (no resize needed)"
  fi
  return 0
}
configure_disk_guard() {
  # Client disk-guard: safe cleanup/retention, swap/fs checks, SMTP alert.
  local src="$INSTALL_DIR/tools/hostpanel-disk-guard.sh"
  if [ -f "$src" ]; then
    install -m 0755 "$src" /usr/local/bin/hostpanel-disk-guard.sh 2>/dev/null || cp "$src" /usr/local/bin/hostpanel-disk-guard.sh
    chmod 755 /usr/local/bin/hostpanel-disk-guard.sh 2>/dev/null || true
    printf '30 6 * * * root /usr/local/bin/hostpanel-disk-guard.sh
' > /etc/cron.d/hostpanel-disk-guard
    chmod 644 /etc/cron.d/hostpanel-disk-guard 2>/dev/null || true
    log "Disk-guard installed (daily 06:30, retention + swap/fs check + alert)"
  else
    warn "Disk-guard script not in package; skipping (old package)"
  fi
}
ensure_swap() {
  check_filesystem_expand
  local ram_kb disk_kb free_kb swap_kb target_mb
  ram_kb=$(awk '/MemTotal/{print $2+0}' /proc/meminfo)
  disk_kb=$(df -Pk / | awk 'NR==2{print $2+0}')
  free_kb=$(df -Pk / | awk 'NR==2{print $4+0}')
  swap_kb=$(awk '/SwapTotal/{print $2+0}' /proc/meminfo)
  target_mb="$(hp_swap_target_mb "$ram_kb" "$disk_kb" "$free_kb")"
  log "Swap check: RAM $((ram_kb/1024))MB, disk $((disk_kb/1024))MB, free $((free_kb/1024))MB, swap now $((swap_kb/1024))MB, target ${target_mb}MB"
  if [ "$disk_kb" -lt 6291456 ]; then
    warn "Very small disk (<6GB): lightweight mode, swap capped at 512MB - enlarge disk to 10GB for the 2GB swap target"
  fi
  if [ "${target_mb:-0}" -eq 0 ]; then
    warn "No safe room for swap without filling the disk - continuing lightweight, no swap forced"
    return 0
  fi
  if [ "$swap_kb" -ge $((target_mb * 1024 * 9 / 10)) ]; then
    log "Swap already at/above target - keeping existing swap"
    return 0
  fi
  # Grow/create /swapfile only when safe: if an active smaller swapfile is
  # heavily used and RAM headroom is low, keep it and let disk-guard retry.
  if [ -f /swapfile ] && grep -q '^/swapfile ' /proc/swaps 2>/dev/null; then
    local used_kb avail_kb
    used_kb=$(awk '/SwapTotal/{t=$2} /SwapFree/{f=$2} END{print (t-f)+0}' /proc/meminfo)
    avail_kb=$(awk '/MemAvailable/{print $2+0}' /proc/meminfo)
    if [ "$used_kb" -gt 262144 ] && [ "$avail_kb" -lt $((used_kb + 524288)) ]; then
      warn "Swap below target but in use with low RAM headroom - keeping current swap, disk-guard will retry"
      return 0
    fi
    swapoff /swapfile 2>/dev/null || { warn "Could not swapoff existing swapfile - keeping current swap"; return 0; }
  fi
  log "Creating/resizing swap file to ${target_mb}MB"
  if ! fallocate -l "${target_mb}M" /swapfile 2>/dev/null; then
    dd if=/dev/zero of=/swapfile bs=1M count="$target_mb" status=none 2>/dev/null || true
  fi
  if chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
    grep -q '^/swapfile ' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    log "Swap active: $(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo)MB (target ${target_mb}MB)"
  else
    warn "Could not activate swap (common on containerized VPS) - continuing without forcing"
    grep -q '^/swapfile ' /proc/swaps 2>/dev/null || rm -f /swapfile
  fi
  return 0
}

cmd_install() {
  require_root; ask_email; detect_os
  # Survive SSH disconnects: re-exec detached (nohup) and follow the log
  # in the foreground. If the session drops, the installation keeps
  # running; reconnect and watch: tail -f /var/log/hostpanel-install.log
  if [ -t 0 ] && [ -z "${HP_DETACHED:-}" ]; then
    log "Installation will run detached so an SSH disconnect cannot kill it."
    log "Progress: tail -f $LOG_FILE"
    local hp_start_line
    hp_start_line=$(( $(wc -l < "$LOG_FILE" 2>/dev/null || echo 0) + 1 ))
    HP_DETACHED=1 HOSTPANEL_EMAIL="$CLIENT_EMAIL" nohup bash "$0" install >>"$LOG_FILE" 2>&1 < /dev/null &
    local hp_pid=$!
    tail -n +"$hp_start_line" -f "$LOG_FILE" &
    local hp_tail=$!
    wait "$hp_pid"; local hp_rc=$?
    kill "$hp_tail" 2>/dev/null || true
    if [ "$hp_rc" -ne 0 ]; then die "Installation failed (exit $hp_rc) — see $LOG_FILE"; fi
    exit 0
  fi
  # One installer at a time: a second concurrent run only fights the first
  # over the apt/dpkg lock and interleaves the log.
  if command -v flock >/dev/null 2>&1; then
    exec 9>/var/lock/hostpanel-install.lock
    if ! flock -n 9; then
      die "Another HostPanel installation is already running — follow it with: tail -f $LOG_FILE"
    fi
  fi
  log "HostPanel installer $INSTALLER_VERSION"
  log "Install profile: $PROFILE (mail=$ENABLE_MAIL bind=$ENABLE_BIND php=$ENABLE_PHP)"
  ensure_swap
  local tarball="/tmp/hostpanel-v3.tar.gz"
  download_and_verify_package "$tarball"
  install_dependencies
  generate_secrets
  write_panel_config
  deploy_package "$tarball" "$INSTALL_DIR"
  configure_systemd
  configure_logrotate_journald
  configure_nginx_limits
  configure_nginx
  configure_firewall
  systemctl start "$SERVICE_NAME"
  health_check || die "Panel failed the health check — see: journalctl -u $SERVICE_NAME"
  configure_watchdog
  configure_disk_guard
  log "Panel tools: downloaded automatically by the panel for paid plans (boot sync + in-panel modal); unpaid trial is restricted to max 24h" # hpAccountExpiryGuard866
  register_with_master
  # SSH/mail hardening runs AFTER registration: disabling password SSH
  # login must never interrupt the installation session before the
  # server is registered with the master.
  harden_ssh_and_mail
  configure_panel_domain
  systemctl restart "$SERVICE_NAME"
  health_check || die "Panel failed the health check after registration — see: journalctl -u $SERVICE_NAME"
  log "INSTALL_COMPLETE profile=$PROFILE panel=${PANEL_URL:-}"

  cat <<EOF

======================================================================
 HostPanel v3 installed successfully / HostPanel v3 instalat cu succes
----------------------------------------------------------------------
 Panel URL / URL panou : ${PANEL_URL:-https://<subdomain>.panel.host-panel.site}
 Username              : ${OWNER_USERNAME:-<see activation email>}
 Login: use the password you set through the activation email link. Unpaid activation is a restricted trial for max 24 hours; choose a paid plan to continue.
        / Autentificare: parola setată prin linkul din emailul de activare.

 Next steps / Pași următori:
  1. Log in and change nothing else — your plan starts as a restricted trial (max 24 hours, no permanent free plan)
     (1 domain / 1 database / 1 email). Upgrade anytime via Stripe.
  2. Add your first domain and issue its SSL certificate from the panel.
  3. Optional: add your own Resend API key in Settings for panel emails.
  4. Keep this VPS updated:  install.sh update

 Log: $LOG_FILE
======================================================================
EOF
}

cmd_update() {
  require_root; detect_os
  [ -d "$INSTALL_DIR" ] || die "HostPanel is not installed ($INSTALL_DIR missing)"
  local tarball="/tmp/hostpanel-v3-update.tar.gz"
  download_and_verify_package "$tarball"
  # Watchdog: snapshot + update pending INAINTE de aplicare (revenire
  # automata daca panoul nou nu porneste sanatos). Instalat din pachetul
  # curent daca lipseste, ca tranzitia sa fie protejata.
  local wd_cli="/usr/local/lib/hostpanel-watchdog/watchdog.js"
  if [ ! -f "$wd_cli" ] && [ -f "$INSTALL_DIR/tools/safe-update/install-watchdog.sh" ]; then
    bash "$INSTALL_DIR/tools/safe-update/install-watchdog.sh" --no-start || warn "Watchdog install failed; continuing with plain backup rollback"
  fi
  local new_ver=""
  new_ver=$(tar -xzOf "$tarball" hostpanel/version.txt 2>/dev/null | tr -d '[:space:]' || echo "")
  if [ -f "$wd_cli" ] && [ -n "$new_ver" ]; then
    node "$wd_cli" begin-update --to "$new_ver" >/dev/null 2>&1 || warn "Watchdog snapshot failed; continuing with plain backup rollback"
  fi
  local backup="/opt/hostpanel-backup-$(date +%Y%m%d%H%M%S)"
  log "Backing up current installation to $backup"
  cp -a "$INSTALL_DIR" "$backup"
  deploy_package "$tarball" "$INSTALL_DIR"
  configure_watchdog
  configure_disk_guard
  configure_nginx_limits
  ensure_swap
  local saved_profile; saved_profile="$(python3 -c 'import json;print(json.load(open("/etc/hostpanel/config.json")).get("node_profile","full"))' 2>/dev/null || echo full)"
  case "$saved_profile" in ns) ENABLE_PHP=0 ;; esac
  if [ "$ENABLE_PHP" = "1" ]; then ensure_php_fpm; fi
  ensure_bind
  ensure_sshpass
  backfill_mysql_pass
  systemctl restart "$SERVICE_NAME"
  if [ -f "$wd_cli" ]; then node "$wd_cli" mark-verifying >/dev/null 2>&1 || true; fi
  if health_check; then
    log "Update OK. Previous version kept at $backup"
  else
    warn "Health check failed after update — rolling back"
    if [ -f "$wd_cli" ] && node "$wd_cli" rollback >/dev/null 2>&1; then
      health_check && log "Rollback OK (watchdog snapshot) — previous version restored" \
        || die "Rollback also failed — manual intervention needed (backup: $backup)"
    else
      # Rollback pastreaza starea locala curenta peste backup-ul vechi.
      local rb_hold; rb_hold="$(mktemp -d "$(dirname "$INSTALL_DIR")/.hostpanel-state.XXXXXX")"
      hp_local_state hold "$INSTALL_DIR" "$rb_hold" >/dev/null || true
      rm -rf "$INSTALL_DIR"
      mv "$backup" "$INSTALL_DIR"
      hp_local_state restore "$INSTALL_DIR" "$rb_hold" >/dev/null && rm -rf "$rb_hold" || warn "Rollback local-state restore incomplete - hold kept at $rb_hold"
      systemctl restart "$SERVICE_NAME"
      health_check && log "Rollback OK — previous version restored" \
        || die "Rollback also failed — manual intervention needed (backup: $backup)"
    fi
  fi
}

cmd_uninstall() {
  require_root
  if [ -t 0 ]; then
    read -r -p "Remove HostPanel from this server? Type 'yes' to confirm: " ans
    [ "$ans" = "yes" ] || die "Aborted"
  else
    die "Uninstall requires interactive confirmation"
  fi
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  pkill -f "/opt/hostpanel/tools/wp-audit/server.js" 2>/dev/null || true # hostpanel-wp-audit pornit de panou
  systemctl disable "$SERVICE_NAME" 2>/dev/null || true
  rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
  rm -f /etc/nginx/sites-enabled/hostpanel /etc/nginx/sites-available/hostpanel
  nginx -t && systemctl reload nginx || true
  rm -rf "$INSTALL_DIR"
  if [ -t 0 ]; then
    read -r -p "Also delete configuration and secrets in $CONFIG_DIR? Type 'yes': " ans2
    if [ "$ans2" = "yes" ]; then rm -rf "$CONFIG_DIR"; log "Configuration deleted"; fi
  fi
  systemctl daemon-reload
  log "HostPanel removed. Database, mail and websites under /var/www were kept."
  log "Note: revoke this installation on the master (admin → Installations)."
}

case "${1:-install}" in
  install)   cmd_install ;;
  update)    cmd_update ;;
  uninstall) cmd_uninstall ;;
  *) echo "Usage: $0 [install|update|uninstall]" >&2; exit 2 ;;
esac
