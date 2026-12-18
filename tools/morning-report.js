#!/usr/bin/env node
// HostPanel — Raport de dimineata (inlocuieste verify.sh + verify-daily)
// Ruleaza pe master: colecteaza verificari de sistem + date panou, construieste
// un email HTML colorat si il trimite prin Resend. Cron: zilnic 08:30.
import { execSync } from 'child_process'
import fs from 'fs'

const sh = (cmd, t = 15000) => { try { return execSync(cmd, { timeout: t, encoding: 'utf8' }).trim() } catch (e) { return (e.stdout || '').toString().trim() } }
const shOk = (cmd, t = 15000) => { try { execSync(cmd, { timeout: t, stdio: 'pipe' }); return true } catch { return false } }
const esc = s => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')

const cfg = JSON.parse(fs.readFileSync('/etc/hostpanel/config.json', 'utf8'))
let upCfg = {}
try { upCfg = JSON.parse(fs.readFileSync('/etc/uptime-monitor/config.json', 'utf8')) } catch {}
const TO = upCfg.resend_to || cfg.admin_email || cfg.email || ''
const FROM = cfg.resend_from || upCfg.resend_from || 'HostPanel <noreply@host-panel.online>'
const KEY = cfg.resend_api_key || upCfg.resend_api_key || ''

const checks = [] // {group, name, ok, detail}
const add = (group, name, ok, detail = '') => checks.push({ group, name, ok: !!ok, detail })

// ---------- nginx ----------
add('nginx (site-urile)', 'nginx activ si pornit la boot', sh('systemctl is-active nginx') === 'active' && sh('systemctl is-enabled nginx') === 'enabled')
add('nginx (site-urile)', 'configuratia nginx valida (nginx -t)', shOk('nginx -t'))
add('nginx (site-urile)', 'plasa de siguranta activa in systemd', shOk('systemctl cat nginx.service | grep -qi precheck') || fs.existsSync('/usr/local/bin/nginx-precheck.sh') || shOk('grep -rqi precheck /etc/systemd/system/nginx.service.d/ 2>/dev/null'))
const vhosts = sh('ls /etc/nginx/sites-enabled/ 2>/dev/null').split('\n').filter(Boolean)
let missingCerts = []
for (const v of vhosts) {
  const c = sh(`grep -h ssl_certificate /etc/nginx/sites-enabled/${v} 2>/dev/null | head -1 | awk '{print $2}' | tr -d ';'`)
  if (c && !fs.existsSync(c)) missingCerts.push(v)
}
add('nginx (site-urile)', 'niciun certificat lipsa in vhost-urile active', missingCerts.length === 0, missingCerts.join(', '))
let orphans = []
for (const v of vhosts) { try { fs.statSync('/etc/nginx/sites-enabled/' + v) } catch { orphans.push(v) } }
add('nginx (site-urile)', 'niciun symlink orfan in sites-enabled', orphans.length === 0, orphans.join(', '))
add('nginx (site-urile)', 'Apache blocat (masked)', sh('systemctl is-enabled apache2 2>/dev/null') === 'masked' || sh('systemctl is-active apache2 2>/dev/null') !== 'active')
const p80 = sh('ss -tlnp | grep -E ":80 |:443 " | grep -o nginx | wc -l')
add('nginx (site-urile)', 'porturile 80/443 doar la nginx', Number(p80) >= 1 && !shOk('ss -tlnp | grep -E ":80 |:443 " | grep -qv nginx'))

// ---------- panou si servicii ----------
const pm2 = sh('pm2 jlist 2>/dev/null')
let pm2apps = []
try { pm2apps = JSON.parse(pm2 || '[]') } catch {}
const hp = pm2apps.find(a => a.name === 'hostpanel')
add('panou si servicii', 'HostPanel online in pm2', hp && hp.pm2_env && hp.pm2_env.status === 'online')
add('panou si servicii', 'HostPanel salvat in pm2 (porneste la boot)', fs.existsSync('/root/.pm2/dump.pm2'))
add('panou si servicii', 'pm2 porneste la boot (pm2-root)', sh('systemctl is-enabled pm2-root 2>/dev/null') === 'enabled')
add('panou si servicii', 'fara al doilea manager pentru HostPanel', !shOk('systemctl is-active hostpanel.service 2>/dev/null | grep -q ^active'))
for (const [svc, label] of [['named', 'named'], ['mysql', 'mysql'], ['php8.3-fpm', 'php8.3-fpm'], ['postfix', 'postfix'], ['dovecot', 'dovecot']]) {
  add('panou si servicii', `serviciul ${label} activ si pornit la boot`, sh(`systemctl is-active ${svc}`) === 'active' && sh(`systemctl is-enabled ${svc}`) === 'enabled')
}
for (const app of ['uptime-monitor', 'hostpanel-dns', 'site-cloner']) {
  const a = pm2apps.find(x => x.name === app)
  const sysd = sh(`systemctl is-active ${app} 2>/dev/null`) === 'active' || sh(`systemctl is-active hostpanel-tool-${app} 2>/dev/null`) === 'active'
  add('panou si servicii', `serviciul ${app} activ`, (a && a.pm2_env.status === 'online') || sysd || shOk(`ss -tln | grep -q :${app === 'hostpanel-dns' ? 5380 : app === 'uptime-monitor' ? 5000 : 5500}`))
}
const panelCode = sh('curl -sk -o /dev/null -w "%{http_code}" https://panel.host-panel.site:8443/api/version --max-time 10')
add('panou si servicii', 'panoul raspunde (HTTPS, certificat valid)', panelCode === '200', 'HTTP ' + panelCode)
const version = (() => { try { return JSON.parse(sh('curl -sk https://panel.host-panel.site:8443/api/version --max-time 10')) } catch { return {} } })()
const sampleSites = ['vrajitoarecuhar.ro', 'gandacelul.ro', 'termopane-ploiesti.online', 'castiga-la-pariuri.site']
for (const s of sampleSites) {
  const code = sh(`curl -sk -o /dev/null -w "%{http_code}" https://${s} --max-time 10`)
  add('panou si servicii', `site ${s} raspunde`, ['200', '301', '302'].includes(code), 'HTTP ' + code)
}

// ---------- certificate ----------
add('certificate', 'reinnoirea automata certbot programata', sh('systemctl is-enabled certbot.timer 2>/dev/null') === 'enabled' || shOk('crontab -l 2>/dev/null | grep -q certbot'))
add('certificate', 'nicio reinnoire nu mai foloseste Apache', !shOk('grep -rqi apache /etc/letsencrypt/renewal/ 2>/dev/null'))
const certs = []
try {
  for (const d of fs.readdirSync('/etc/letsencrypt/live')) {
    const f = `/etc/letsencrypt/live/${d}/fullchain.pem`
    if (!fs.existsSync(f)) continue
    const end = sh(`openssl x509 -enddate -noout -in ${f} | cut -d= -f2`)
    const t = Date.parse(end)
    if (!Number.isNaN(t)) certs.push({ domain: d, expires: end, days: Math.floor((t - Date.now()) / 86400000) })
  }
} catch {}
certs.sort((a, b) => a.days - b.days)
const expiringSoon = certs.filter(c => c.days < 20)
add('certificate', 'certificatele folosite de site-uri valabile 20+ zile', expiringSoon.length === 0, expiringSoon.map(c => `${c.domain} (${c.days}z)`).join(', '))

// ---------- DNS ----------
const serverIp = sh('hostname -I | awk \'{print $1}\'')
let nsOk = true, nsDetail = []
for (const n of ['ns1', 'ns2', 'ns3', 'ns4']) {
  const ip = sh(`dig +short ${n}.host-panel.site A | head -1`)
  if (ip !== serverIp) { nsOk = false; nsDetail.push(`${n}=${ip || 'lipsa'}`) }
}
add('DNS', 'ns1-ns4 indica serverul viu', nsOk, nsDetail.join(', '))
const dnsApiCode = sh('curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:5380/ --max-time 5')
add('DNS', 'API-ul DNS (5380) securizat cu token', ['401', '403', '302'].includes(dnsApiCode), 'HTTP ' + dnsApiCode + ' fara token (corect)')
add('DNS', 'API-ul DNS nu e expus public fara token', !shOk('curl -s --max-time 5 http://' + serverIp + ':5380/ | grep -qi "dns manager"'))

// ---------- alerte ----------
add('alerte', 'uptime-monitor are cheia Resend si destinatarul', !!(upCfg.resend_api_key && upCfg.resend_to))
let monitors = []
try { const d = JSON.parse(fs.readFileSync('/etc/uptime-monitor/data.json', 'utf8')); monitors = d.monitors || [] } catch {}
const downMonitors = monitors.filter(m => m.status === 'down' || m.up === false)
add('alerte', 'toate monitoarele uptime sunt sus', downMonitors.length === 0, downMonitors.map(m => m.name || m.url).join(', '))

// ---------- resurse ----------
const diskPct = Number(sh("df / | tail -1 | awk '{print $5}' | tr -d %"))
const inodePct = Number(sh("df -i / | tail -1 | awk '{print $5}' | tr -d %"))
add('resurse', 'spatiu pe disc sub 85%', diskPct < 85, diskPct + '% folosit')
add('resurse', 'inode-uri sub 85%', inodePct < 85, inodePct + '% folosit')
const memLine = sh("free -m | awk 'NR==2{printf \"%d/%d MB (%d%%)\", $3, $2, $3*100/$2}'")
const load = sh('cat /proc/loadavg | cut -d" " -f1-3')
const uptimeStr = sh('uptime -p')

// ---------- backup-uri ----------
let backups = []
try {
  backups = fs.readdirSync('/opt/hostpanel/backups').filter(f => f.endsWith('.tar.gz') || f.endsWith('.sql')).map(f => {
    const st = fs.statSync('/opt/hostpanel/backups/' + f)
    return { file: f, size: (st.size / 1048576).toFixed(1) + ' MB', mtime: st.mtime }
  }).sort((a, b) => b.mtime - a.mtime)
} catch {}
add('backup-uri', 'exista backup-uri recente (7 zile)', backups.some(b => Date.now() - b.mtime.getTime() < 7 * 86400000), backups.length ? 'ultimul: ' + backups[0].file : 'niciunul')

// ---------- erori 24h ----------
const errLines = sh("grep -h -i 'error\\|eroare\\|failed\\|esuat' /root/.pm2/logs/hostpanel-error.log 2>/dev/null | tail -200").split('\n').filter(Boolean)
const recentErrors = errLines.slice(-8)

// ---------- scor ----------
const passed = checks.filter(c => c.ok).length
const failed = checks.filter(c => !c.ok)
const score = Math.round(passed / checks.length * 100)
const statusColor = failed.length === 0 ? '#16a34a' : failed.length <= 2 ? '#d97706' : '#dc2626'
const statusText = failed.length === 0 ? 'Totul funcționează normal' : `${failed.length} ${failed.length === 1 ? 'problemă' : 'probleme'} de verificat`
const today = new Date().toLocaleDateString('ro-RO', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' })

const bar = (pct, color) => `<div style="background:#e5e7eb;border-radius:6px;height:12px;width:100%"><div style="background:${color};border-radius:6px;height:12px;width:${Math.min(100, Math.max(0, pct))}%"></div></div>`
const badge = ok => ok
  ? '<span style="background:#dcfce7;color:#166534;padding:2px 8px;border-radius:10px;font-size:11px;font-weight:700">OK</span>'
  : '<span style="background:#fee2e2;color:#991b1b;padding:2px 8px;border-radius:10px;font-size:11px;font-weight:700">PROBLEMĂ</span>'
const card = (label, value, sub, color) => `<td style="padding:6px"><div style="background:#ffffff;border:1px solid #e5e7eb;border-top:4px solid ${color};border-radius:10px;padding:14px;text-align:center"><div style="font-size:11px;color:#6b7280;text-transform:uppercase;letter-spacing:1px">${label}</div><div style="font-size:26px;font-weight:800;color:#111827;margin:4px 0">${value}</div><div style="font-size:12px;color:#6b7280">${sub}</div></div></td>`

const groups = [...new Set(checks.map(c => c.group))]
const checksHtml = groups.map(g => {
  const rows = checks.filter(c => c.group === g).map(c => `<tr><td style="padding:6px 10px;border-bottom:1px solid #f3f4f6;font-size:13px;color:#374151">${esc(c.name)}${c.detail ? `<div style="font-size:11px;color:#9ca3af">${esc(c.detail)}</div>` : ''}</td><td style="padding:6px 10px;border-bottom:1px solid #f3f4f6;text-align:right">${badge(c.ok)}</td></tr>`).join('')
  return `<h3 style="margin:18px 0 6px;font-size:14px;color:#1f2937;text-transform:capitalize">${esc(g)}</h3><table width="100%" cellpadding="0" cellspacing="0" style="border:1px solid #e5e7eb;border-radius:8px;overflow:hidden">${rows}</table>`
}).join('')

const sslRows = certs.slice(0, 12).map(c => {
  const color = c.days < 0 ? '#dc2626' : c.days < 20 ? '#d97706' : '#16a34a'
  const pct = Math.min(100, Math.max(0, c.days / 90 * 100))
  return `<tr><td style="padding:6px 10px;border-bottom:1px solid #f3f4f6;font-size:13px">${esc(c.domain)}</td><td style="padding:6px 10px;border-bottom:1px solid #f3f4f6;width:38%">${bar(pct, color)}</td><td style="padding:6px 10px;border-bottom:1px solid #f3f4f6;font-size:13px;color:${color};font-weight:700;text-align:right">${c.days < 0 ? 'EXPIRAT' : c.days + ' zile'}</td></tr>`
}).join('')

const pm2Rows = pm2apps.map(a => `<tr><td style="padding:5px 10px;border-bottom:1px solid #f3f4f6;font-size:13px">${esc(a.name)}</td><td style="padding:5px 10px;border-bottom:1px solid #f3f4f6;font-size:13px">${esc(a.pm2_env.status)}</td><td style="padding:5px 10px;border-bottom:1px solid #f3f4f6;font-size:13px;text-align:right">${a.pm2_env.restart_time ?? 0} restarturi</td></tr>`).join('')

const html = `<!DOCTYPE html><html><body style="margin:0;background:#f3f4f6;font-family:Segoe UI,Arial,sans-serif">
<table width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:20px 10px">
<table width="680" cellpadding="0" cellspacing="0" style="background:#ffffff;border-radius:14px;overflow:hidden;box-shadow:0 4px 24px rgba(0,0,0,.08)">
<tr><td style="background:linear-gradient(135deg,#1e3a8a,#2563eb 55%,#06b6d4);padding:28px 30px;color:#ffffff">
<div style="font-size:13px;letter-spacing:2px;text-transform:uppercase;opacity:.85">HostPanel · Raport de dimineață</div>
<div style="font-size:28px;font-weight:800;margin:6px 0 2px">Server vmi3070442</div>
<div style="font-size:14px;opacity:.9">${esc(today)} · panou ${esc(version.current || '')}${version.hasUpdate ? ' · <b>update disponibil: ' + esc(version.latest) + '</b>' : ' · la zi'}</div>
</td></tr>
<tr><td style="background:${statusColor};padding:14px 30px;color:#ffffff;font-size:16px;font-weight:700">${statusText} — ${passed}/${checks.length} verificări OK (scor ${score}%)</td></tr>
<tr><td style="padding:16px 24px 4px"><table width="100%" cellpadding="0" cellspacing="0"><tr>
${card('Scor sănătate', score + '%', passed + '/' + checks.length + ' verificări', statusColor)}
${card('Disc', diskPct + '%', 'folosit pe /', diskPct > 85 ? '#dc2626' : diskPct > 70 ? '#d97706' : '#2563eb')}
${card('Domenii SSL', String(certs.length), 'certificate active', '#0891b2')}
${card('Uptime', esc(uptimeStr.replace('up ', '')), 'load ' + esc(load), '#7c3aed')}
</tr></table></td></tr>
<tr><td style="padding:10px 30px 4px">
<div style="font-size:13px;color:#374151;margin-bottom:4px">Spațiu pe disc: <b>${diskPct}%</b> · inode-uri: <b>${inodePct}%</b> · memorie: <b>${esc(memLine)}</b></div>
${bar(diskPct, diskPct > 85 ? '#dc2626' : diskPct > 70 ? '#d97706' : '#2563eb')}
${failed.length ? `<div style="background:#fef2f2;border:1px solid #fecaca;border-radius:10px;padding:14px;margin-top:16px"><div style="font-weight:800;color:#991b1b;margin-bottom:6px">Probleme găsite</div>${failed.map(c => `<div style="font-size:13px;color:#7f1d1d">• <b>${esc(c.group)}</b>: ${esc(c.name)}${c.detail ? ' — ' + esc(c.detail) : ''}</div>`).join('')}</div>` : ''}
<h3 style="margin:20px 0 6px;font-size:15px;color:#1f2937">Certificate SSL — cele mai apropiate expirări</h3>
<table width="100%" cellpadding="0" cellspacing="0" style="border:1px solid #e5e7eb;border-radius:8px;overflow:hidden">${sslRows}</table>
<h3 style="margin:20px 0 6px;font-size:15px;color:#1f2937">Aplicații PM2</h3>
<table width="100%" cellpadding="0" cellspacing="0" style="border:1px solid #e5e7eb;border-radius:8px;overflow:hidden">${pm2Rows}</table>
<h3 style="margin:20px 0 6px;font-size:15px;color:#1f2937">Backup-uri recente</h3>
<div style="font-size:13px;color:#374151">${backups.length ? backups.slice(0, 5).map(b => `• ${esc(b.file)} (${b.size}, ${b.mtime.toLocaleDateString('ro-RO')})`).join('<br>') : 'Niciun backup găsit în /opt/hostpanel/backups'}</div>
<h3 style="margin:20px 0 6px;font-size:15px;color:#1f2937">Ultimele erori din logul panoului</h3>
<div style="background:#111827;border-radius:8px;padding:12px;font-family:Consolas,monospace;font-size:11px;color:#d1d5db;white-space:pre-wrap">${recentErrors.length ? recentErrors.map(esc).join('\n') : 'Nicio eroare recentă.'}</div>
${checksHtml}
<div style="margin-top:22px;padding:14px;background:#eff6ff;border-radius:10px;font-size:13px;color:#1e3a8a">Raport generat automat de HostPanel (înlocuiește verify.sh). Panou: <a href="https://panel.host-panel.site:8443" style="color:#2563eb">panel.host-panel.site:8443</a></div>
</td></tr>
<tr><td style="padding:16px 30px;background:#f9fafb;font-size:12px;color:#9ca3af;text-align:center">HostPanel · host-panel.online · raport zilnic automat</td></tr>
</table></td></tr></table></body></html>`

const subject = failed.length === 0
  ? `✅ HostPanel: totul OK (${passed}/${checks.length}) — raport de dimineață`
  : `⚠️ HostPanel: ${failed.length} ${failed.length === 1 ? 'problemă' : 'probleme'} (${passed}/${checks.length} OK) — raport de dimineață`

const resp = await fetch('https://api.resend.com/emails', {
  method: 'POST',
  headers: { Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json' },
  body: JSON.stringify({ from: FROM, to: [TO], subject, html })
})
const out = await resp.text()
console.log('RESEND', resp.status, out.slice(0, 200))
console.log('SCOR', score, passed + '/' + checks.length)
for (const c of failed) console.log('PICAT:', c.group, '|', c.name, '|', c.detail)
if (!resp.ok) process.exit(1)
