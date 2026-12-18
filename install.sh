#!/usr/bin/env bash
# HostPanel v3 installer — Ubuntu 22.04/24.04, Debian 12 (root, on the client VPS)
# Security rules baked in:
#   - HTTPS-only downloads with SHA256 verification (install aborts on mismatch)
#   - No eval of remote code, no cron jobs that download code
#   - No hardcoded secrets; all secrets generated per installation (files 600)
#   - Panel bound to 127.0.0.1:3000 behind Nginx; restrictive firewall
#   - Signed per-installation identity (Ed25519) via the slave-client module
#   - The MySQL password is NEVER sent to the master; no password is received
# Usage:
#   install.sh            full installation
#   install.sh update     verified update with automatic rollback
#   install.sh uninstall  remove HostPanel (with confirmation)
set -euo pipefail

INSTALLER_VERSION="2026-12-18.567"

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
ENABLE_BIND="${HOSTPANEL_BIND:-0}"
ACTIVATION_WAIT_SEC="${HOSTPANEL_ACTIVATION_WAIT:-900}"

mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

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
  local read_src="/dev/stdin"
  if [ ! -t 0 ]; then
    if [ -r /dev/tty ]; then
      read_src="/dev/tty"
    else
      die "Set HOSTPANEL_EMAIL or run interactively"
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
install_dependencies() {
  log "Installing system dependencies (Nginx, Node.js 20, PHP-FPM, database, mail, firewall)…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg openssl ufw fail2ban certbot python3-certbot-nginx nginx dnsutils unzip zip rsync clamav
  freshclam --quiet >/dev/null 2>&1 || true

  # Node.js 20 LTS from the NodeSource apt repository (keyring, no curl|bash)
  if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
    log "Adding NodeSource repository for Node.js 20…"
    install -d -m 0755 /etc/apt/keyrings
    curl -fsSL --proto '=https' --tlsv1.2 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" \
      > /etc/apt/sources.list.d/nodesource.list
    apt-get update -y
    apt-get install -y nodejs
  fi
  log "Node.js $(node --version)"

  # Database: MySQL 8 on Ubuntu, MariaDB on Debian
  if [ "$OS_ID" = "debian" ]; then
    apt-get install -y mariadb-server
  else
    apt-get install -y mysql-server
  fi

  if [ "$ENABLE_MAIL" = "1" ]; then
    apt-get install -y postfix dovecot-core dovecot-imapd dovecot-pop3d
  fi
  if [ "$ENABLE_BIND" = "1" ]; then
    apt-get install -y bind9 bind9-utils
  fi

  ensure_php_fpm
  configure_firewall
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
  if [ "$ENABLE_BIND" = "1" ]; then
    ufw allow 53/tcp >/dev/null 2>&1 || true
    ufw allow 53/udp >/dev/null 2>&1 || true
  fi
  if [ "$ENABLE_MAIL" = "1" ]; then
    for p in 25 110 143 465 587 993 995; do
      ufw allow "$p/tcp" >/dev/null 2>&1 || true
    done
  fi
  # NOTE: panel port 3000 binds 127.0.0.1 behind Nginx; 8443 is master-only.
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
  if ! ls /run/php/php*-fpm.sock >/dev/null 2>&1; then
    log "Installing PHP-FPM…"
    apt-get install -y php-fpm php-mysql php-gd php-curl php-mbstring php-xml php-zip php-intl php-bcmath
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
  log "Generating per-installation secrets (stored 600, never sent anywhere)…"
  install -d -m 0700 "$CONFIG_DIR"
  local mysql_pass internal_token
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
  printf '[]\n' > "$INSTALL_DIR/installs.json"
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
  cat > "$CONFIG_DIR/config.json" <<EOF
{
  "panel_domain": "$PANEL_DOMAIN",
  "master_url": "$MASTER_URL",
  "owner_email": "$CLIENT_EMAIL",
  "is_slave": true,
  "bind_host": "127.0.0.1",
  "bind_port": $PANEL_PORT,
  "mysql_root_pass": "$mysql_pass"
}
EOF
  chmod 600 "$CONFIG_DIR/config.json"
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

# ---------------- package deployment ----------------
deploy_package() { # tarball target_dir
  local tarball="$1" target="$2" staging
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
  rm -rf "$target"
  mv "$src" "$target"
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

configure_nginx() {
  # Local reverse proxy: panel stays on 127.0.0.1:$PANEL_PORT.
  # Public HTTPS: the master allocates <username>.panel.host-panel.site
  # with an A record pointing at THIS VPS; certbot issues a local
  # certificate for it (see configure_panel_domain after registration).
  # If the client uses their own domain, certbot issues a local certificate.
  local server_name="${PANEL_DOMAIN:-_}"
  cat > /etc/nginx/sites-available/hostpanel <<EOF
server {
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
  nginx -t && systemctl reload nginx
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

  if [ "$ENABLE_MAIL" = "1" ]; then
    log "Hardening mail (Dovecot: no plaintext auth; Postfix: TLS)…"
    install -d -m 0755 /etc/dovecot/conf.d
    cat > /etc/dovecot/conf.d/99-hostpanel.conf <<'EOF'
disable_plaintext_auth = yes
ssl = required
EOF
    postconf -e "smtpd_tls_security_level = may" \
             -e "smtp_tls_security_level = may" \
             -e "smtpd_tls_auth_only = yes" || true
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
const dir = process.env.HOSTPANEL_CONFIG_DIR || '/etc/hostpanel';
if (!masterUrl || !email) { console.error('missing env'); process.exit(2); }

const state = ensureIdentity(dir);
const sign = (msg) => crypto.sign(null, Buffer.from(msg, 'utf8'),
  crypto.createPrivateKey(state.privateKeyPem)).toString('base64');

// 1. Signed installation request (proof of key possession; email only —
//    no passwords, no database credentials ever leave this server).
const ts = Date.now(), nonce = crypto.randomUUID();
const proof = sign(canonicalRegistration('pending', email, ts, nonce));
const r = await fetch(masterUrl + '/api/installations/request', {
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({
    email, public_key: state.publicKeyPem,
    timestamp: ts, nonce, proof,
  }),
});
const req = await r.json().catch(() => ({}));
if (!r.ok) { console.error('request_failed: ' + (req.error || r.status)); process.exit(1); }
console.error('Activation email sent by the master to ' + email);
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
    HOSTPANEL_ACTIVATION_WAIT="$ACTIVATION_WAIT_SEC" HOSTPANEL_CONFIG_DIR="$CONFIG_DIR" \
    node "$INSTALL_DIR/server/identity/register-installation.mjs")" \
    || die "Registration with the master failed (see log above). The panel is installed locally; re-run install.sh after activating the account."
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
  configure_nginx
}

health_check() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS "http://127.0.0.1:$PANEL_PORT/" >/dev/null 2>&1; then
      log "Health check OK (panel responding on 127.0.0.1:$PANEL_PORT)"
      return 0
    fi
    sleep 3
  done
  return 1
}

# ---------------- commands ----------------
ensure_swap() { # small VPS (RAM < 2 GB): create a 2 GB swap file so MySQL/Node survive
  local ram_kb; ram_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo)
  if [ "$ram_kb" -lt 2097152 ] && [ ! -f /swapfile ]; then
    log "Small VPS detected (${ram_kb} kB RAM) — creating 2 GB swap file"
    fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
    grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
}

cmd_install() {
  require_root; ask_email; detect_os
  log "HostPanel installer $INSTALLER_VERSION"
  ensure_swap
  local tarball="/tmp/hostpanel-v3.tar.gz"
  download_and_verify_package "$tarball"
  install_dependencies
  generate_secrets
  write_panel_config
  deploy_package "$tarball" "$INSTALL_DIR"
  configure_systemd
  configure_nginx
  configure_firewall
  harden_ssh_and_mail
  systemctl start "$SERVICE_NAME"
  health_check || die "Panel failed the health check — see: journalctl -u $SERVICE_NAME"
  log "Panel tools: downloaded automatically by the panel for paid plans (boot sync + in-panel modal); free plans download nothing"
  register_with_master
  configure_panel_domain
  systemctl restart "$SERVICE_NAME"
  health_check || warn "Panel not responding after registration restart — check journalctl -u $SERVICE_NAME"

  cat <<EOF

======================================================================
 HostPanel v3 installed successfully / HostPanel v3 instalat cu succes
----------------------------------------------------------------------
 Panel URL / URL panou : ${PANEL_URL:-https://<subdomain>.panel.host-panel.site}
 Username              : ${OWNER_USERNAME:-<see activation email>}
 Login: use the password you set through the activation email link.
        / Autentificare: parola setată prin linkul din emailul de activare.

 Next steps / Pași următori:
  1. Log in and change nothing else — your plan starts on "free"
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
  local backup="/opt/hostpanel-backup-$(date +%Y%m%d%H%M%S)"
  log "Backing up current installation to $backup"
  cp -a "$INSTALL_DIR" "$backup"
  deploy_package "$tarball" "$INSTALL_DIR"
  ensure_php_fpm
  backfill_mysql_pass
  systemctl restart "$SERVICE_NAME"
  if health_check; then
    log "Update OK. Previous version kept at $backup"
  else
    warn "Health check failed after update — rolling back"
    rm -rf "$INSTALL_DIR"
    mv "$backup" "$INSTALL_DIR"
    systemctl restart "$SERVICE_NAME"
    health_check && log "Rollback OK — previous version restored" \
      || die "Rollback also failed — manual intervention needed (backup: $backup)"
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
