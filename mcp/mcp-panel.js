// mcp-panel.js — HostPanel MCP v2 (per-panel, integrated)
// Endpoint: POST /mcp (JSON-RPC 2.0, MCP streamable HTTP subset)
// Auth: Bearer token generated from the "Integrare Muse" panel page.
// Tools call the panel's own REST API over loopback with a short-lived
// session minted for the token's user, so all ownership/permission
// rules of the panel apply unchanged.
import fs from 'fs'
import crypto from 'crypto'

const TOKENS_FILE = '/etc/hostpanel/mcp_tokens.json'
const AUDIT_FILE = '/var/log/hostpanel-mcp.log'
const MCP_VERSION = '2.6.0'
function genPassword() {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789'
  let p = ''
  const bytes = crypto.randomBytes(20)
  for (let i = 0; i < 20; i++) p += chars[bytes[i] % chars.length]
  return p + '!'
}
const RATE_LIMIT_PER_MIN = 120

function sha256(s) { return crypto.createHash('sha256').update(String(s)).digest('hex') }

function loadTokens() {
  try { const d = JSON.parse(fs.readFileSync(TOKENS_FILE, 'utf8')); return Array.isArray(d.tokens) ? d.tokens : [] } catch (e) { return [] }
}
function saveTokens(tokens) {
  const tmp = TOKENS_FILE + '.tmp'
  fs.writeFileSync(tmp, JSON.stringify({ tokens }, null, 2), { mode: 0o600 })
  fs.renameSync(tmp, TOKENS_FILE)
  try { fs.chmodSync(TOKENS_FILE, 0o600) } catch (e) {}
}
function audit(entry) {
  try { fs.appendFileSync(AUDIT_FILE, JSON.stringify({ ts: new Date().toISOString(), ...entry }) + '\n') } catch (e) {}
}

export function registerMcp(app, deps) {
  const { auth, tokens, genToken, getUsers, hpIsMaster, hpOwnerPlan, run, SVCS, config } = deps
  const PANEL_PORT = (config && config.bind_port) || 3000
  const rateMap = new Map()

  function rateOk(hash) {
    const now = Date.now()
    const arr = (rateMap.get(hash) || []).filter(t => now - t < 60000)
    if (arr.length >= RATE_LIMIT_PER_MIN) { rateMap.set(hash, arr); return false }
    arr.push(now); rateMap.set(hash, arr); return true
  }

  let planCache = { plan: null, at: 0 }
  async function planOf(username, isAdmin) {
    if (isAdmin) return 'admin'
    if (hpIsMaster()) {
      const u = (getUsers() || []).find(x => x.username === username)
      return u ? (u.plan || 'free') : 'free'
    }
    try {
      const p = await hpOwnerPlan()
      if (p) { planCache = { plan: p, at: Date.now() }; return p }
    } catch (e) {}
    // Tranzitoriu (ex. imediat dupa update): folosim ultimul plan cunoscut max 10 min
    if (planCache.plan && Date.now() - planCache.at < 600000) return planCache.plan
    return 'free'
  }

  async function resolveBearer(req) {
    const h = String(req.headers['authorization'] || '')
    const m = h.match(/^Bearer\s+(.+)$/i)
    if (!m) return null
    const hash = sha256(m[1].trim())
    const entry = loadTokens().find(t => t.hash === hash && !t.revoked)
    if (!entry) return null
    if (!rateOk(hash)) return { error: 'rate_limited' }
    const plan = await planOf(entry.username, entry.is_admin)
    if (!entry.is_admin && plan === 'free') return { error: 'plan_free' }
    // last_used (throttled write)
    const now = Date.now()
    if (!entry._luAt || now - entry._luAt > 60000) {
      entry._luAt = now
      const all = loadTokens(); const e2 = all.find(t => t.hash === hash)
      if (e2) { e2.last_used_at = new Date().toISOString(); saveTokens(all) }
    }
    return { entry, plan }
  }

  function mintSession(entry) {
    const tok = genToken()
    if (entry.is_admin) {
      tokens.set(tok, { createdAt: Date.now(), lastUsed: Date.now(), role: 'admin', username: 'admin', mcp: true })
    } else if (hpIsMaster()) {
      const u = (getUsers() || []).find(x => x.username === entry.username)
      tokens.set(tok, { createdAt: Date.now(), lastUsed: Date.now(), role: 'user', userId: u ? u.id : undefined, username: entry.username, permissions: u ? (u.permissions || {}) : {}, limits: u ? (u.limits || {}) : {}, is_demo: false, mcp: true })
    } else {
      tokens.set(tok, { createdAt: Date.now(), lastUsed: Date.now(), role: 'user', username: entry.username, permissions: {}, limits: {}, is_demo: false, mcp: true })
    }
    return tok
  }

  async function api(entry, method, path, body) {
    const tok = mintSession(entry)
    try {
      const r = await fetch('http://127.0.0.1:' + PANEL_PORT + path, {
        method,
        headers: { 'x-auth-token': tok, 'Content-Type': 'application/json' },
        body: body !== undefined ? JSON.stringify(body) : undefined
      })
      const text = await r.text()
      let data; try { data = JSON.parse(text) } catch (e) { data = { raw: text.slice(0, 4000) } }
      return { status: r.status, data }
    } finally { tokens.delete(tok) }
  }

  const LOG_TYPES = { panel: 'panel', nginx: 'nginx', apache: 'nginx', access: 'access', mysql: 'mysql', mariadb: 'mysql', mail: 'mail', auth: 'auth', syslog: 'syslog', system: 'syslog' }
  const SVC_ALLOW = () => {
    const base = Array.isArray(SVCS) ? SVCS.slice() : []
    return base.concat(['nginx', 'mysql', 'mariadb', 'php8.3-fpm', 'php8.2-fpm', 'postfix', 'dovecot', 'fail2ban', 'bind9', 'hostpanel-dns', 'hostpanel-tool-dns-checker', 'hostpanel-tool-speed-test', 'hostpanel-tool-geo-tester', 'hostpanel-tool-site-extractor', 'hostpanel-tool-ranking-checker', 'hostpanel-tool-seo-analyzer', 'hostpanel-tool-uptime-monitor', 'hostpanel-tool-search-proxy', 'hostpanel-tool-site-cloner'])
  }

  const TOOLS = [
    { name: 'server_status', level: 'read', description: 'Server overview: CPU, RAM, disk, uptime, OS (from panel stats).', inputSchema: { type: 'object', properties: {} } },
    { name: 'health_check_all', level: 'read', description: 'Full health check: panel, web server, database, disk space, SSL expiries, core services.', inputSchema: { type: 'object', properties: {} } },
    { name: 'service_status', level: 'read', description: 'Status of core services (active/inactive/failed). Optional single service name.', inputSchema: { type: 'object', properties: { service: { type: 'string' } } } },
    { name: 'logs_tail', level: 'read', description: 'Tail a log: panel, nginx, access, mysql, mail, auth, system. lines max 1000.', inputSchema: { type: 'object', properties: { type: { type: 'string' }, lines: { type: 'number' } }, required: ['type'] } },
    { name: 'site_list', level: 'read', description: 'List domains/sites owned by the panel user, with SSL and PHP info.', inputSchema: { type: 'object', properties: {} } },
    { name: 'site_get', level: 'read', description: 'Details for one domain.', inputSchema: { type: 'object', properties: { domain: { type: 'string' } }, required: ['domain'] } },
    { name: 'ssl_status', level: 'read', description: 'SSL status and expiry per domain.', inputSchema: { type: 'object', properties: {} } },
    { name: 'dns_records', level: 'read', description: 'DNS records for a domain zone.', inputSchema: { type: 'object', properties: { domain: { type: 'string' } }, required: ['domain'] } },
    { name: 'dns_check', level: 'read', description: 'Live DNS lookup for a domain (A/AAAA/MX/NS/TXT/CNAME).', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, type: { type: 'string' } }, required: ['domain'] } },
    { name: 'file_list', level: 'read', description: 'List files in a directory under the user web root.', inputSchema: { type: 'object', properties: { path: { type: 'string' } } } },
    { name: 'file_read', level: 'read', description: 'Read a text file (max 100 KB returned).', inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
    { name: 'backup_list', level: 'read', description: 'List available backups.', inputSchema: { type: 'object', properties: {} } },
    { name: 'stats_overview', level: 'read', description: 'Panel statistics overview.', inputSchema: { type: 'object', properties: {} } },
    { name: 'speed_check', level: 'read', description: 'Measure a URL: HTTP status, time to first byte, total load time, page size, redirects.', inputSchema: { type: 'object', properties: { url: { type: 'string' } }, required: ['url'] } },
    { name: 'seo_check', level: 'read', description: 'Basic on-page SEO check for a URL: title, meta description, headings, image alt coverage, canonical, robots meta, score.', inputSchema: { type: 'object', properties: { url: { type: 'string' } }, required: ['url'] } },
    { name: 'uptime_status', level: 'read', description: 'Uptime Monitor status: monitored sites, up/down state, last check, uptime percent.', inputSchema: { type: 'object', properties: {} } },
    { name: 'service_restart', level: 'write', description: 'Restart a core service from the allowlist (never the panel itself). Requires confirm=true.', inputSchema: { type: 'object', properties: { service: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['service', 'confirm'] } },
    { name: 'file_write', level: 'write', description: 'Write a text file under the user web root. Requires confirm=true.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, content: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['path', 'content', 'confirm'] } },
    { name: 'backup_create', level: 'write', description: 'Create a backup for a domain. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'ssl_renew', level: 'write', description: 'Renew the SSL certificate for a domain. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'domain_stats', level: 'read', description: 'Traffic/usage statistics for one domain.', inputSchema: { type: 'object', properties: { domain: { type: 'string' } }, required: ['domain'] } },
    { name: 'dns_zones', level: 'read', description: 'List DNS zones on this server.', inputSchema: { type: 'object', properties: {} } },
    { name: 'domain_create', level: 'write', description: 'Create a new domain/site on this server (web root, vhost, placeholder page). Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, php: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'subdomain_create', level: 'write', description: 'Create a subdomain (subdomain label + parent domain). Requires confirm=true.', inputSchema: { type: 'object', properties: { subdomain: { type: 'string' }, domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['subdomain', 'domain', 'confirm'] } },
    { name: 'domain_php_set', level: 'write', description: 'Set the PHP-FPM version for a domain (e.g. 8.3). Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, version: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'version', 'confirm'] } },
    { name: 'ssl_issue', level: 'write', description: 'Issue a Let\'s Encrypt SSL certificate for a domain (DNS must point to this server). Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, email: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'ssl_renew_all', level: 'write', description: 'Renew all SSL certificates on this server (certbot renew). Requires confirm=true.', inputSchema: { type: 'object', properties: { confirm: { type: 'boolean' } }, required: ['confirm'] } },
    { name: 'dns_zone_create', level: 'write', description: 'Create a DNS zone for a domain (with DKIM). ip defaults to the server IP. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, ip: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'dns_record_add', level: 'write', description: 'Add one DNS record to a domain zone (A, AAAA, CNAME, MX, TXT, NS...). Creates the zone automatically if missing. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, name: { type: 'string' }, type: { type: 'string' }, value: { type: 'string' }, ttl: { type: 'number' }, confirm: { type: 'boolean' } }, required: ['domain', 'name', 'type', 'value', 'confirm'] } },
    { name: 'dns_record_delete', level: 'write', description: 'Delete DNS record(s) matching name+type (and value if given) from a domain zone. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, name: { type: 'string' }, type: { type: 'string' }, value: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'name', 'type', 'confirm'] } },
    { name: 'dns_records_set', level: 'write', description: 'Replace ALL DNS records of a domain zone with the given list. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, records: { type: 'array', items: { type: 'object' } }, confirm: { type: 'boolean' } }, required: ['domain', 'records', 'confirm'] } },
    { name: 'domain_delete', level: 'destructive', description: 'DESTRUCTIVE: delete a domain, its files and DNS zone. An automatic backup is created first. Requires confirm=true.', inputSchema: { type: 'object', properties: { domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['domain', 'confirm'] } },
    { name: 'db_list', level: 'read', description: 'List MySQL databases.', inputSchema: { type: 'object', properties: {} } },
    { name: 'db_create', level: 'write', description: 'Create a MySQL database and user. A strong password is generated and returned ONCE in the result. Requires confirm=true.', inputSchema: { type: 'object', properties: { name: { type: 'string' }, user: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['name', 'confirm'] } },
    { name: 'db_password_reset', level: 'write', description: 'Reset a database user password (user from db_list). The new password is returned ONCE. Requires confirm=true.', inputSchema: { type: 'object', properties: { user: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['user', 'confirm'] } },
    { name: 'db_delete', level: 'destructive', description: 'Delete a database. A mysqldump backup is saved automatically first. Requires confirm=true.', inputSchema: { type: 'object', properties: { name: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['name', 'confirm'] } },
    { name: 'email_list', level: 'read', description: 'List email accounts.', inputSchema: { type: 'object', properties: {} } },
    { name: 'email_create', level: 'write', description: 'Create an email account on an owned domain. A strong password is generated and returned ONCE. Requires confirm=true.', inputSchema: { type: 'object', properties: { email: { type: 'string' }, quota: { type: 'number' }, confirm: { type: 'boolean' } }, required: ['email', 'confirm'] } },
    { name: 'email_password_reset', level: 'write', description: 'Reset an email account password. The new password is returned ONCE. Requires confirm=true.', inputSchema: { type: 'object', properties: { email: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['email', 'confirm'] } },
    { name: 'email_delete', level: 'destructive', description: 'Delete an email account. Requires confirm=true.', inputSchema: { type: 'object', properties: { email: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['email', 'confirm'] } },
    { name: 'cron_list', level: 'read', description: 'List cron jobs (index, schedule, command). System jobs are marked.', inputSchema: { type: 'object', properties: {} } },
    { name: 'cron_create', level: 'write', description: 'Create a cron job. Commands are restricted to safe forms (php/curl/wp on /var/www paths, no shell operators). Requires confirm=true.', inputSchema: { type: 'object', properties: { schedule: { type: 'string' }, command: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['schedule', 'command', 'confirm'] } },
    { name: 'cron_delete', level: 'destructive', description: 'Delete a cron job by its index from cron_list. System jobs cannot be deleted. Requires confirm=true.', inputSchema: { type: 'object', properties: { index: { type: 'number' }, confirm: { type: 'boolean' } }, required: ['index', 'confirm'] } },
    { name: 'file_mkdir', level: 'write', description: 'Create a directory inside an owned domain under /var/www. Requires confirm=true.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['path', 'confirm'] } },
    { name: 'file_rename', level: 'write', description: 'Rename or move a file/directory within owned domains under /var/www. Requires confirm=true.', inputSchema: { type: 'object', properties: { from: { type: 'string' }, to: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['from', 'to', 'confirm'] } },
    { name: 'file_copy', level: 'write', description: 'Copy a file/directory within owned domains under /var/www. Requires confirm=true.', inputSchema: { type: 'object', properties: { from: { type: 'string' }, to: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['from', 'to', 'confirm'] } },
    { name: 'file_delete', level: 'destructive', description: 'Delete a file/directory inside an owned domain. A copy is saved to the trash backup first. Requires confirm=true.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['path', 'confirm'] } },
    { name: 'backup_restore', level: 'destructive', description: 'Restore a domain from a backup file (from backup_list). A fresh backup of the current state is created first. Requires confirm=true.', inputSchema: { type: 'object', properties: { file: { type: 'string' }, domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['file', 'domain', 'confirm'] } },
    { name: 'backup_delete', level: 'destructive', description: 'Delete a backup file by name (from backup_list). Requires confirm=true.', inputSchema: { type: 'object', properties: { name: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['name', 'confirm'] } },
    { name: 'ftp_list', level: 'read', description: 'List FTP accounts.', inputSchema: { type: 'object', properties: {} } },
    { name: 'ftp_create', level: 'write', description: 'Create an FTP account for a domain. A strong password is generated and returned ONCE. Requires confirm=true.', inputSchema: { type: 'object', properties: { username: { type: 'string' }, domain: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['username', 'domain', 'confirm'] } },
    { name: 'ftp_password_reset', level: 'write', description: 'Reset an FTP account password. The new password is returned ONCE. Requires confirm=true.', inputSchema: { type: 'object', properties: { username: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['username', 'confirm'] } },
    { name: 'ftp_delete', level: 'destructive', description: 'Delete an FTP account. Requires confirm=true.', inputSchema: { type: 'object', properties: { username: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['username', 'confirm'] } },
    { name: 'admin_installations', level: 'admin', description: 'MASTER ADMIN: list panel installations (slaves).', inputSchema: { type: 'object', properties: {} } },
    { name: 'admin_installation_requests', level: 'admin', description: 'MASTER ADMIN: list pending installation activation requests.', inputSchema: { type: 'object', properties: {} } },
    { name: 'admin_installation_activate', level: 'admin', description: 'MASTER ADMIN: activate a pending installation request by id. Requires confirm=true.', inputSchema: { type: 'object', properties: { id: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['id', 'confirm'] } },
    { name: 'admin_installation_revoke', level: 'admin', description: 'MASTER ADMIN: revoke an installation by id. Requires confirm=true.', inputSchema: { type: 'object', properties: { id: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['id', 'confirm'] } },
    { name: 'admin_users', level: 'admin', description: 'MASTER ADMIN: list panel users (plans, limits, expiry). Secrets are stripped.', inputSchema: { type: 'object', properties: {} } },
    { name: 'admin_user_plan_set', level: 'admin', description: 'MASTER ADMIN: set a user plan (free, beginner, starter, advanced, business, enterprise). id from admin_users. Requires confirm=true.', inputSchema: { type: 'object', properties: { id: { type: 'string' }, plan: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['id', 'plan', 'confirm'] } },
    { name: 'admin_user_set_active', level: 'admin', description: 'MASTER ADMIN: activate or deactivate a user account. id from admin_users. Requires confirm=true.', inputSchema: { type: 'object', properties: { id: { type: 'string' }, active: { type: 'boolean' }, confirm: { type: 'boolean' } }, required: ['id', 'active', 'confirm'] } },
    { name: 'admin_publish_status', level: 'admin', description: 'MASTER ADMIN: current published version status.', inputSchema: { type: 'object', properties: {} } },
    { name: 'admin_publish_version', level: 'admin', description: 'MASTER ADMIN: publish a new panel version from the master files. Requires confirm=true.', inputSchema: { type: 'object', properties: { confirm: { type: 'boolean' } }, required: ['confirm'] } },
    { name: 'server_file_read', level: 'admin', description: 'MASTER ADMIN: read a server file from the allowlisted HostPanel/tool directories (never secrets).', inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
    { name: 'server_file_write', level: 'admin', description: 'MASTER ADMIN: write a server file in allowlisted HostPanel/tool directories. Automatic backup first; JS syntax checked before replacing. Requires confirm=true.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, content: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['path', 'content', 'confirm'] } },
    { name: 'server_file_delete', level: 'admin', description: 'MASTER ADMIN: delete a server file from allowlisted directories (trash copy kept). Requires confirm=true.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['path', 'confirm'] } },
    { name: 'pm2_restart', level: 'admin', description: 'MASTER ADMIN: restart a PM2 app by name (never the panel itself). Requires confirm=true.', inputSchema: { type: 'object', properties: { app: { type: 'string' }, confirm: { type: 'boolean' } }, required: ['app', 'confirm'] } }
  ]

  async function callTool(entry, name, args) {
    args = args || {}
    const tool = TOOLS.find(t => t.name === name)
    if (!tool) return { error: 'unknown_tool' }
    if (tool.level === 'admin' && !(entry.is_admin && hpIsMaster())) return { error: 'admin_only', hint: 'Uneltele admin merg doar pe master, cu token de administrator.' }
    if ((tool.level === 'write' || tool.level === 'destructive' || tool.level === 'admin') && tool.inputSchema.required && tool.inputSchema.required.includes('confirm') && args.confirm !== true) return { error: 'confirm_required', hint: 'Re-run with confirm=true to execute this action.' }
    switch (name) {
      case 'server_status': { const r = await api(entry, 'GET', '/api/stats'); return r.data }
      case 'stats_overview': { const r = await api(entry, 'GET', '/api/stats'); return r.data }
      case 'speed_check': {
        const url = String(args.url || '')
        if (!/^https?:\/\//i.test(url)) throw mcpError(-32602, 'url must start with http:// or https://')
        const t0 = Date.now()
        const res = await fetch(url, { redirect: 'follow', signal: AbortSignal.timeout(30000), headers: { 'User-Agent': 'HostPanel-MCP/2.5' } })
        const ttfb = Date.now() - t0
        const buf = await res.arrayBuffer()
        return { url, final_url: res.url, status: res.status, ttfb_ms: ttfb, total_ms: Date.now() - t0, size_bytes: buf.byteLength, content_type: res.headers.get('content-type') }
      }
      case 'seo_check': {
        const url = String(args.url || '')
        if (!/^https?:\/\//i.test(url)) throw mcpError(-32602, 'url must start with http:// or https://')
        const res = await fetch(url, { redirect: 'follow', signal: AbortSignal.timeout(30000), headers: { 'User-Agent': 'HostPanel-MCP/2.5' } })
        const html = await res.text()
        const pick = (re) => { const m = html.match(re); return m ? m[1].replace(/\s+/g, ' ').trim() : null }
        const title = pick(/<title[^>]*>([^<]*)<\/title>/i)
        const description = pick(/<meta[^>]+name=["']description["'][^>]+content=["']([^"']*)["']/i) || pick(/<meta[^>]+content=["']([^"']*)["'][^>]+name=["']description["']/i)
        const canonical = pick(/<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']*)["']/i)
        const robots = pick(/<meta[^>]+name=["']robots["'][^>]+content=["']([^"']*)["']/i)
        const h1 = (html.match(/<h1[\s>]/gi) || []).length
        const h2 = (html.match(/<h2[\s>]/gi) || []).length
        const imgs = html.match(/<img[^>]*>/gi) || []
        const imgsAlt = imgs.filter(i => /alt=["'][^"']+["']/i.test(i)).length
        const checks = [
          { name: 'title present', ok: !!title },
          { name: 'title length 30-60', ok: !!title && title.length >= 30 && title.length <= 60 },
          { name: 'meta description present', ok: !!description },
          { name: 'meta description length 70-160', ok: !!description && description.length >= 70 && description.length <= 160 },
          { name: 'exactly one h1', ok: h1 === 1 },
          { name: 'has h2 headings', ok: h2 > 0 },
          { name: 'images have alt text', ok: imgs.length === 0 || imgsAlt === imgs.length },
          { name: 'canonical set', ok: !!canonical },
          { name: 'https', ok: res.url.startsWith('https://') },
          { name: 'status 200', ok: res.status === 200 }
        ]
        const score = Math.round(checks.filter(c => c.ok).length / checks.length * 100)
        return { url, final_url: res.url, status: res.status, score, title, description, canonical, robots, h1_count: h1, h2_count: h2, images: imgs.length, images_with_alt: imgsAlt, checks }
      }
      case 'uptime_status': {
        const candidates = ['/etc/uptime-monitor/data.json', '/opt/uptime-monitor/data.json', '/opt/hostpanel-tools/uptime-monitor/data.json']
        for (const p of candidates) {
          try {
            const raw = fs.readFileSync(p, 'utf8')
            const data = JSON.parse(raw)
            const list = Array.isArray(data) ? data : (data.monitors || data.sites || [])
            return { source: p, monitors: list.map(m => ({ name: m.name || m.url, url: m.url, status: m.status || m.state || (m.up ? 'up' : 'down'), last_check: m.lastCheck || m.last_check || m.checkedAt || null, uptime_percent: m.uptimePercent ?? m.uptime_percent ?? null })) }
          } catch {}
        }
        const installed = ['/etc/uptime-monitor/config.json', '/opt/uptime-monitor/server.js', '/opt/hostpanel-tools/uptime-monitor/server.js'].some(f => { try { return fs.existsSync(f) } catch { return false } })
        return { monitors: [], note: installed ? 'Uptime Monitor is installed but no monitors are configured yet. Add monitors from the Tools page.' : 'Uptime Monitor data not found on this server. Install the tools package from the Tools page first.' }
      }
      case 'site_list': { const r = await api(entry, 'GET', '/api/domains'); return r.data }
      case 'site_get': {
        const r = await api(entry, 'GET', '/api/domains')
        const list = Array.isArray(r.data) ? r.data : (r.data.domains || [])
        const d = list.find(x => (x.domain || x.name) === args.domain)
        return d || { error: 'domain_not_found' }
      }
      case 'ssl_status': {
        const r = await api(entry, 'GET', '/api/domains')
        const list = Array.isArray(r.data) ? r.data : (r.data.domains || [])
        return list.map(x => {
          const exp = x.sslExpiry || x.ssl_expires || x.ssl_expiry || null
          let days = null
          if (exp) { const t = Date.parse(exp); if (!Number.isNaN(t)) days = Math.floor((t - Date.now()) / 86400000) }
          return { domain: x.domain || x.name, ssl: (x.hasSSL !== undefined ? x.hasSSL : (x.ssl || x.ssl_status || null)), ssl_expires: exp, days_left: days }
        }).sort((a, b) => (a.days_left === null ? 9999 : a.days_left) - (b.days_left === null ? 9999 : b.days_left))
      }
      case 'dns_records': { const r = await api(entry, 'GET', '/api/dns/records/' + encodeURIComponent(args.domain)); return r.data }
      case 'dns_check': { const r = await api(entry, 'GET', '/api/dns/check?domain=' + encodeURIComponent(args.domain) + '&type=' + encodeURIComponent(args.type || 'A')); return r.data }
      case 'file_list': { const r = await api(entry, 'GET', '/api/files?path=' + encodeURIComponent(args.path || '')); return r.data }
      case 'file_read': {
        const r = await api(entry, 'GET', '/api/files/read?path=' + encodeURIComponent(args.path))
        if (r.data && typeof r.data.content === 'string' && r.data.content.length > 102400) r.data.content = r.data.content.slice(0, 102400) + '\n[truncated at 100 KB]'
        return r.data
      }
      case 'backup_list': { const r = await api(entry, 'GET', '/api/backups'); return r.data }
      case 'logs_tail': {
        const t = LOG_TYPES[String(args.type || '').toLowerCase()]
        if (!t) return { error: 'unknown_log_type', allowed: Object.keys(LOG_TYPES) }
        const lines = Math.min(Math.max(parseInt(args.lines) || 100, 1), 1000)
        const r = await api(entry, 'GET', '/api/logs/' + t + '?lines=' + lines)
        return r.data
      }
      case 'service_status': {
        const allow = SVC_ALLOW()
        const list = args.service ? [String(args.service)] : allow
        const out = {}
        for (const s of list) {
          if (!allow.includes(s)) { out[s] = 'not_allowed'; continue }
          const r = await run('systemctl is-active ' + s + ' 2>/dev/null || true')
          out[s] = (r.out || 'unknown').trim()
        }
        return out
      }
      case 'health_check_all': {
        const out = { panel: 'unknown', disk: null, services: {}, ssl_expiring_30d: [] }
        try { const r = await fetch('http://127.0.0.1:' + PANEL_PORT + '/'); out.panel = r.ok ? 'ok' : ('http_' + r.status) } catch (e) { out.panel = 'unreachable' }
        const df = await run("df -h / | tail -1 | awk '{print $5}'")
        out.disk = { root_used: (df.out || '').trim() }
        for (const s of ['nginx', 'mysql', 'mariadb']) {
          const r = await run('systemctl is-active ' + s + ' 2>/dev/null || true')
          out.services[s] = (r.out || 'unknown').trim()
        }
        const r = await api(entry, 'GET', '/api/domains')
        const list = Array.isArray(r.data) ? r.data : (r.data.domains || [])
        const soon = Date.now() + 30 * 86400000
        for (const x of list) {
          const exp = x.ssl_expires || x.ssl_expiry
          if (exp && new Date(exp).getTime() < soon) out.ssl_expiring_30d.push({ domain: x.domain || x.name, ssl_expires: exp })
        }
        return out
      }
      case 'service_restart': {
        const s = String(args.service || '')
        if (!SVC_ALLOW().includes(s) || s === 'hostpanel') return { error: 'service_not_allowed' }
        const r = await api(entry, 'POST', '/api/services/' + encodeURIComponent(s) + '/restart', {})
        return r.data
      }
      case 'file_write': { const r = await api(entry, 'POST', '/api/files/write', { path: args.path, content: args.content }); return r.data }
      case 'backup_create': { const r = await api(entry, 'POST', '/api/backup', { domain: args.domain }); return r.data }
      case 'ssl_renew': { const r = await api(entry, 'POST', '/api/domains/' + encodeURIComponent(args.domain) + '/ssl/renew', {}); return r.data }
      case 'domain_stats': { const r = await api(entry, 'GET', '/api/stats/domain/' + encodeURIComponent(args.domain)); return r.data }
      case 'dns_zones': { const r = await api(entry, 'GET', '/api/dns/zones'); return r.data }
      case 'domain_create': { const r = await api(entry, 'POST', '/api/domains', { domain: args.domain, php: args.php || '8.3' }); return r.data }
      case 'subdomain_create': { const r = await api(entry, 'POST', '/api/subdomains', { subdomain: args.subdomain, domain: args.domain }); return r.data }
      case 'domain_php_set': { const r = await api(entry, 'POST', '/api/domains/' + encodeURIComponent(args.domain) + '/php', { version: args.version }); return r.data }
      case 'ssl_issue': { const r = await api(entry, 'POST', '/api/domains/' + encodeURIComponent(args.domain) + '/ssl', args.email ? { email: args.email } : {}); return r.data }
      case 'ssl_renew_all': { const r = await api(entry, 'POST', '/api/ssl/renew-all', {}); return r.data }
      case 'dns_zone_create': {
        let ip = args.ip
        if (!ip) { const r0 = await run("hostname -I | awk '{print $1}'"); ip = (r0.out || '').trim() }
        const r = await api(entry, 'POST', '/api/dns/zones', { domain: args.domain, ip })
        return r.data
      }
      case 'dns_record_add': {
        const g = await api(entry, 'GET', '/api/dns/records/' + encodeURIComponent(args.domain))
        const cur = Array.isArray(g.data) ? g.data : (g.data.records || [])
        cur.push({ name: args.name, type: String(args.type).toUpperCase(), value: args.value, ttl: args.ttl || 3600 })
        let r = await api(entry, 'POST', '/api/dns/records/' + encodeURIComponent(args.domain), { records: cur })
        if (r.data && r.data.error === 'Zona negasita') {
          const r0 = await run("hostname -I | awk '{print $1}'")
          await api(entry, 'POST', '/api/dns/zones', { domain: args.domain, ip: (r0.out || '').trim() })
          r = await api(entry, 'POST', '/api/dns/records/' + encodeURIComponent(args.domain), { records: cur })
          return { ...r.data, zone_created: true }
        }
        return r.data
      }
      case 'dns_record_delete': {
        const g = await api(entry, 'GET', '/api/dns/records/' + encodeURIComponent(args.domain))
        const cur = Array.isArray(g.data) ? g.data : (g.data.records || [])
        const kept = cur.filter(x => !(x.name === args.name && String(x.type).toUpperCase() === String(args.type).toUpperCase() && (args.value === undefined || x.value === args.value)))
        if (kept.length === cur.length) return { error: 'record_not_found' }
        const r = await api(entry, 'POST', '/api/dns/records/' + encodeURIComponent(args.domain), { records: kept })
        return { ...r.data, removed: cur.length - kept.length }
      }
      case 'dns_records_set': { const r = await api(entry, 'POST', '/api/dns/records/' + encodeURIComponent(args.domain), { records: args.records }); return r.data }
      case 'domain_delete': {
        const b = await api(entry, 'POST', '/api/backup', { domain: args.domain })
        const r = await api(entry, 'DELETE', '/api/domains/' + encodeURIComponent(args.domain))
        return { backup: b.data, delete: r.data }
      }
      case 'db_list': {
        const r = await api(entry, 'GET', '/api/databases')
        const strip = (o) => { if (Array.isArray(o)) return o.map(strip); if (o && typeof o === 'object') { const c = { ...o }; delete c.pass; delete c.password; return c } return o }
        return strip(r.data)
      }
      case 'db_create': {
        const password = genPassword()
        const user = args.user || (String(args.name).slice(0, 12) + '_u')
        const r = await api(entry, 'POST', '/api/databases', { name: args.name, user, password })
        if (r.data && r.data.ok) return { ...r.data, user, password_once: password, note: 'Parola e afisata o singura data. Salveaz-o acum.' }
        return r.data
      }
      case 'db_password_reset': {
        const password = genPassword()
        const r = await api(entry, 'POST', '/api/databases/changepass', { user: args.user, password })
        if (r.data && r.data.ok) return { ...r.data, password_once: password, note: 'Parola noua, afisata o singura data.' }
        return r.data
      }
      case 'db_delete': {
        const name = String(args.name || '')
        if (!/^[a-zA-Z0-9_]+$/.test(name)) return { error: 'invalid_name' }
        const ts = new Date().toISOString().replace(/[:.]/g, '-')
        const dump = '/opt/hostpanel/backups/db-' + name + '-' + ts + '.sql'
        const d = await run('mkdir -p /opt/hostpanel/backups && mysqldump --single-transaction `' + name + '` > ' + dump + ' 2>/dev/null; test -s ' + dump + ' && echo DUMP_OK || echo DUMP_FAIL')
        const r = await api(entry, 'DELETE', '/api/databases/' + encodeURIComponent(name))
        return { dump: (d.out || '').includes('DUMP_OK') ? dump : 'dump_esuat', delete: r.data }
      }
      case 'email_list': {
        const r = await api(entry, 'GET', '/api/email/accounts')
        return r.data
      }
      case 'email_create': {
        const password = genPassword()
        const r = await api(entry, 'POST', '/api/email/accounts', { email: args.email, password, quota: args.quota })
        if (r.data && r.data.ok) return { ...r.data, password_once: password, note: 'Parola e afisata o singura data. Salveaz-o acum.' }
        return r.data
      }
      case 'email_password_reset': {
        const password = genPassword()
        const r = await api(entry, 'POST', '/api/email/changepass', { email: args.email, password })
        if (r.data && r.data.ok) return { ...r.data, password_once: password, note: 'Parola noua, afisata o singura data.' }
        return r.data
      }
      case 'email_delete': {
        const r = await api(entry, 'DELETE', '/api/email/accounts/' + encodeURIComponent(args.email))
        return r.data
      }
      case 'cron_list': {
        const r = await api(entry, 'GET', '/api/cron')
        return r.data
      }
      case 'cron_create': {
        const schedule = String(args.schedule || '').trim()
        const command = String(args.command || '').trim()
        if (!/^[\d\*\/,\- ]+$/.test(schedule) || schedule.split(/\s+/).length !== 5) return { error: 'invalid_schedule', hint: 'Format: 5 campuri cron, ex. "0 3 * * *"' }
        if (/[;|&`$><\n\r]/.test(command)) return { error: 'command_not_allowed', hint: 'Fara operatori shell (; | & ` $ > <)' }
        const okCmd = /^node \/opt\/hostpanel\/tools\/[\w.-]+\.js$/.test(command) || /^(php|php8\.\d)\s+\/var\/www\/[^\s]+\.php(\s|$)/.test(command) || /^curl\s+(-[a-zA-Z]+\s+)*https:\/\/[^\s]+$/.test(command) || /^wp\s+.*--path=\/var\/www\//.test(command)
        if (!okCmd) return { error: 'command_not_allowed', hint: 'Forme permise: php /var/www/.../*.php, curl https://..., wp ... --path=/var/www/..., node /opt/hostpanel/tools/*.js' }
        const r = await api(entry, 'POST', '/api/cron', { schedule, command })
        return r.data
      }
      case 'cron_delete': {
        const r = await api(entry, 'DELETE', '/api/cron/' + parseInt(args.index, 10))
        return r.data
      }
      case 'file_mkdir': case 'file_rename': case 'file_copy': case 'file_delete': {
        const doms = await api(entry, 'GET', '/api/domains')
        const owned = (Array.isArray(doms.data) ? doms.data : []).map(d => d.domain)
        const jail = (p) => {
          const norm = String(p || '').replace(/\\/g, '/')
          if (norm.includes('..')) return null
          return owned.some(d => norm === '/var/www/' + d || norm.startsWith('/var/www/' + d + '/')) ? norm : null
        }
        if (name === 'file_mkdir') {
          const p = jail(args.path); if (!p) return { error: 'path_not_owned', hint: 'Calea trebuie sa fie in /var/www/<domeniu detinut>/' }
          const r = await api(entry, 'POST', '/api/files/mkdir', { path: p }); return r.data
        }
        if (name === 'file_rename' || name === 'file_copy') {
          const f = jail(args.from), t = jail(args.to)
          if (!f || !t) return { error: 'path_not_owned', hint: 'Ambele cai trebuie sa fie in domenii detinute sub /var/www/' }
          const r = await api(entry, 'POST', name === 'file_rename' ? '/api/files/rename' : '/api/files/copy', { from: f, to: t }); return r.data
        }
        const p = jail(args.path); if (!p) return { error: 'path_not_owned' }
        const ts = new Date().toISOString().replace(/[:.]/g, '-')
        const base = p.split('/').filter(Boolean).pop()
        const trash = '/opt/hostpanel/backups/trash-' + ts + '-' + base
        const cp = await run('mkdir -p /opt/hostpanel/backups && cp -a "' + p + '" "' + trash + '" 2>/dev/null; test -e "' + trash + '" && echo TRASH_OK || echo TRASH_FAIL')
        const r = await api(entry, 'DELETE', '/api/files?path=' + encodeURIComponent(p))
        return { trash_copy: (cp.out || '').includes('TRASH_OK') ? trash : 'copie_esuata', delete: r.data }
      }
      case 'backup_restore': {
        const pre = await api(entry, 'POST', '/api/backup', { domain: args.domain })
        const r = await api(entry, 'POST', '/api/backup/restore', { file: args.file, domain: args.domain })
        return { pre_backup: pre.data, restore: r.data }
      }
      case 'backup_delete': {
        const r = await api(entry, 'DELETE', '/api/backup/' + encodeURIComponent(args.name))
        return r.data
      }
      case 'ftp_list': {
        const r = await api(entry, 'GET', '/api/ftp')
        return r.data
      }
      case 'ftp_create': {
        const password = genPassword()
        const r = await api(entry, 'POST', '/api/ftp', { username: args.username, password, domain: args.domain })
        if (r.data && r.data.ok) return { ...r.data, password_once: password, note: 'Parola e afisata o singura data. Salveaz-o acum.' }
        return r.data
      }
      case 'ftp_password_reset': {
        const password = genPassword()
        const r = await api(entry, 'POST', '/api/ftp/password', { username: args.username, password })
        if (r.data && r.data.ok) return { ...r.data, password_once: password, note: 'Parola noua, afisata o singura data.' }
        return r.data
      }
      case 'ftp_delete': {
        const r = await api(entry, 'DELETE', '/api/ftp/' + encodeURIComponent(args.username))
        return r.data
      }
      case 'admin_installations': {
        const r = await api(entry, 'GET', '/api/admin/installations')
        return r.data
      }
      case 'admin_installation_requests': {
        const r = await api(entry, 'GET', '/api/admin/installation-requests')
        return r.data
      }
      case 'admin_installation_activate': {
        const r = await api(entry, 'POST', '/api/admin/installation-requests/' + encodeURIComponent(args.id) + '/activate', {})
        return r.data
      }
      case 'admin_installation_revoke': {
        const r = await api(entry, 'POST', '/api/admin/installations/' + encodeURIComponent(args.id) + '/revoke', {})
        return r.data
      }
      case 'admin_users': {
        const r = await api(entry, 'GET', '/api/users')
        const strip = (o) => { if (Array.isArray(o)) return o.map(strip); if (o && typeof o === 'object') { const c = { ...o }; delete c.password; delete c.password_hash; delete c.pass; delete c.totp_secret; delete c.twofa_secret; return c } return o }
        return strip(r.data)
      }
      case 'admin_user_plan_set': {
        const r = await api(entry, 'PUT', '/api/users/' + encodeURIComponent(args.id), { plan: args.plan })
        return r.data
      }
      case 'admin_user_set_active': {
        const r = await api(entry, 'PUT', '/api/users/' + encodeURIComponent(args.id), { active: args.active === true })
        return r.data
      }
      case 'admin_publish_status': {
        const r = await api(entry, 'GET', '/api/admin/publish-status')
        return r.data
      }
      case 'admin_publish_version': {
        const r = await api(entry, 'POST', '/api/admin/publish-version', {})
        return r.data
      }
      case 'server_file_read': case 'server_file_write': case 'server_file_delete': {
        const SERVER_DIRS = ['/opt/hostpanel/server/', '/opt/hostpanel/client/', '/opt/hostpanel/tools/', '/opt/hostpanel-dns/', '/opt/hostpanel-tools/', '/opt/dns-checker/', '/opt/speed-test/', '/opt/geo-tester/', '/opt/site-extractor/', '/opt/ranking-checker/', '/opt/seo-analyzer/', '/opt/uptime-monitor/', '/opt/search-proxy/', '/opt/site-cloner/', '/etc/cron.d/', '/usr/local/bin/']
        const DENY = /(token|secret|\.env$|identity|\.pem$|\.key$|config\.json$|users\.json$|stripe)/i
        const fp = String(args.path || '')
        const norm = fp.replace(/\/+/g, '/')
        if (!SERVER_DIRS.some(d => norm.startsWith(d)) || norm.includes('..') || DENY.test(norm)) return { error: 'path_not_allowed' }
        if (name === 'server_file_read') {
          try { const c = fs.readFileSync(norm, 'utf8'); return { path: norm, content: c.slice(0, 120000), truncated: c.length > 120000 } } catch (e) { return { error: 'read_failed', detail: e.message } }
        }
        const stamp = new Date().toISOString().replace(/[:.]/g, '-')
        const backupDir = '/opt/hostpanel/backups'
        try { fs.mkdirSync(backupDir, { recursive: true }) } catch {}
        const base = norm.split('/').pop()
        let backup = null
        if (fs.existsSync(norm)) { backup = backupDir + '/mcp-' + stamp + '-' + base; try { fs.copyFileSync(norm, backup) } catch (e) { return { error: 'backup_failed', detail: e.message } } }
        if (name === 'server_file_delete') {
          try { fs.unlinkSync(norm); return { ok: true, deleted: norm, backup } } catch (e) { return { error: 'delete_failed', detail: e.message } }
        }
        const content = String(args.content ?? '')
        if (norm.endsWith('.js')) {
          const tmp = '/tmp/mcp-check-' + stamp + '.js'
          try { fs.writeFileSync(tmp, content); await run('node --check ' + tmp, 20000) } catch (e) { try { fs.unlinkSync(tmp) } catch {} ; return { error: 'syntax_error', detail: String(e.message || e).slice(0, 400) } }
          try { fs.unlinkSync(tmp) } catch {}
        }
        if (norm.endsWith('.sh')) {
          const tmp = '/tmp/mcp-check-' + stamp + '.sh'
          try { fs.writeFileSync(tmp, content); await run('bash -n ' + tmp, 20000) } catch (e) { try { fs.unlinkSync(tmp) } catch {} ; return { error: 'syntax_error', detail: String(e.message || e).slice(0, 400) } }
          try { fs.unlinkSync(tmp) } catch {}
        }
        try { fs.writeFileSync(norm, content); return { ok: true, written: norm, bytes: content.length, backup } } catch (e) { return { error: 'write_failed', detail: e.message } }
      }
      case 'pm2_restart': {
        const app = String(args.app || '')
        if (!/^[a-zA-Z0-9_.-]+$/.test(app) || app === 'hostpanel') return { error: 'app_not_allowed' }
        try {
          const list = JSON.parse((await run('pm2 jlist', 20000)).out || '[]')
          if (!list.some(a => a.name === app)) return { error: 'app_not_found' }
          const r = await run('pm2 restart ' + app, 60000)
          return { ok: true, app, out: String(r.out || '').slice(0, 300) }
        } catch (e) { return { error: 'restart_failed', detail: String(e.message || e).slice(0, 300) } }
      }
      default: return { error: 'not_implemented' }
    }
  }

  function rpcResult(id, result) { return { jsonrpc: '2.0', id, result } }
  function rpcError(id, code, message) { return { jsonrpc: '2.0', id, error: { code, message } } }

  app.post('/mcp', async (req, res) => {
    const body = req.body || {}
    const id = body.id !== undefined ? body.id : null
    const method = body.method || ''
    if (method.startsWith('notifications/')) return res.status(202).end()
    const who = await resolveBearer(req)
    if (!who) return res.status(401).json(rpcError(id, -32001, 'Unauthorized: invalid or missing MCP token'))
    if (who.error === 'rate_limited') return res.status(429).json(rpcError(id, -32002, 'Rate limited'))
    if (who.error === 'plan_free') return res.status(403).json(rpcError(id, -32003, 'MCP is available on paid plans'))
    try {
      if (method === 'initialize') {
        return res.json(rpcResult(id, {
          protocolVersion: (body.params && body.params.protocolVersion) || '2024-11-05',
          capabilities: { tools: {} },
          serverInfo: { name: 'hostpanel-mcp', version: MCP_VERSION }
        }))
      }
      if (method === 'ping') return res.json(rpcResult(id, {}))
      if (method === 'tools/list') {
        const visible = TOOLS.filter(t => t.level !== 'admin' || (who.entry.is_admin && hpIsMaster()))
        return res.json(rpcResult(id, { tools: visible.map(t => ({ name: t.name, description: t.description, inputSchema: t.inputSchema })) }))
      }
      if (method === 'tools/call') {
        const name = body.params && body.params.name
        const args = (body.params && body.params.arguments) || {}
        const t0 = Date.now()
        const out = await callTool(who.entry, name, args)
        const isErr = !!(out && out.error)
        audit({ username: who.entry.username, tool: name, ok: !isErr, ms: Date.now() - t0 })
        return res.json(rpcResult(id, { content: [{ type: 'text', text: JSON.stringify(out, null, 2) }], isError: isErr }))
      }
      return res.json(rpcError(id, -32601, 'Method not found'))
    } catch (e) {
      audit({ username: who.entry.username, tool: method, ok: false, error: String(e && e.message || e).slice(0, 200) })
      return res.json(rpcResult(id, { content: [{ type: 'text', text: JSON.stringify({ error: 'internal_error' }) }], isError: true }))
    }
  })
  app.get('/mcp', (req, res) => res.status(405).json({ error: 'Use POST /mcp with a Bearer token' }))

  // ---- Panel page APIs (Integrare Muse) ----
  function sessionPlanOk(req) {
    if (req.session.role === 'admin') return true
    if (hpIsMaster()) {
      const u = (getUsers() || []).find(x => x.username === req.session.username)
      return u && (u.plan || 'free') !== 'free' && !u.is_demo
    }
    return (req.session.plan || 'free') !== 'free'
  }
  function myEntry(req) {
    const username = req.session.role === 'admin' ? 'admin' : req.session.username
    return loadTokens().find(t => t.username === username && !t.revoked) || null
  }
  function endpointOf(req) {
    const host = req.headers['x-forwarded-host'] || req.headers.host || ''
    return 'https://' + host + '/mcp'
  }

  app.get('/api/mcp/status', auth, async (req, res) => {
    const e = myEntry(req)
    res.json({ ok: true, endpoint: endpointOf(req), plan_ok: sessionPlanOk(req), has_token: !!e, created_at: e ? e.created_at : null, last_used_at: e ? (e.last_used_at || null) : null, version: MCP_VERSION, tools: TOOLS.length })
  })
  app.post('/api/mcp/token', auth, async (req, res) => {
    if (!sessionPlanOk(req)) return res.status(403).json({ error: 'MCP este disponibil pe planurile platite', upgrade: true })
    const username = req.session.role === 'admin' ? 'admin' : req.session.username
    const token = 'hpmcp_' + crypto.randomBytes(32).toString('hex')
    const all = loadTokens().map(t => (t.username === username ? { ...t, revoked: true } : t))
    all.push({ id: crypto.randomUUID(), hash: sha256(token), username, is_admin: req.session.role === 'admin', created_at: new Date().toISOString(), last_used_at: null, revoked: false })
    saveTokens(all)
    audit({ username, tool: 'token_generate', ok: true })
    res.json({ ok: true, token, endpoint: endpointOf(req) })
  })
  app.delete('/api/mcp/token', auth, async (req, res) => {
    const username = req.session.role === 'admin' ? 'admin' : req.session.username
    const all = loadTokens().map(t => (t.username === username ? { ...t, revoked: true } : t))
    saveTokens(all)
    audit({ username, tool: 'token_revoke', ok: true })
    res.json({ ok: true })
  })
  app.get('/api/mcp/audit', auth, async (req, res) => {
    const username = req.session.role === 'admin' ? null : req.session.username
    let lines = []
    try { lines = fs.readFileSync(AUDIT_FILE, 'utf8').split('\n').filter(Boolean).slice(-300) } catch (e) {}
    const out = []
    for (const l of lines.reverse()) {
      try { const o = JSON.parse(l); if (!username || o.username === username) out.push(o); if (out.length >= 30) break } catch (e) {}
    }
    res.json({ ok: true, entries: out })
  })

  console.log('[MCP] HostPanel MCP v' + MCP_VERSION + ' activ pe /mcp (' + TOOLS.length + ' unelte)')
}
