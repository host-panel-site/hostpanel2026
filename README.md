# HostPanel — Client Hosting Control Panel

HostPanel is a self-hosted client hosting control panel for Ubuntu/Debian servers. From one clean web dashboard you manage your websites, domains, DNS, SSL, email, databases, files and backups — with a built-in site builder and Muse AI agent integration through MCP. The panel interface is available in Romanian and English.

**Website:** https://host-panel.online

## Install

Run on a fresh Ubuntu 22.04/24.04 or Debian 12 VPS as root:

```bash
curl -sSL https://raw.githubusercontent.com/host-panel-site/hostpanel2026/main/install.sh | bash
```

The installer downloads the panel package over HTTPS, verifies its SHA256 checksum and signed manifest, installs the system dependencies, and runs detached so an SSH disconnect cannot kill the installation. Progress is logged to `/var/log/hostpanel-install.log`.

## What the client panel includes

### Websites & domains
- Websites, domains and subdomains served by Nginx + PHP-FPM
- Per-site settings, redirects and PHP configuration from the dashboard
- Built-in site builder / CMS for static sites
- SEO tools: sitemaps, meta tags, canonical and hreflang handling
- Automatic clean sitemap regeneration and IndexNow notification after site repairs and publications

### DNS & SSL
- Own DNS server for your panel, with editable records and the full zone generated automatically (A/www, MX, SPF, DKIM, DMARC)
- Automatic SSL certificates (Let's Encrypt) with automatic renewal, including `mail.` and `webmail.` hostnames

### Email
- Email accounts on your own domains, with Roundcube webmail over HTTPS
- Mail server (Postfix/Dovecot) with SPF/DKIM/DMARC authentication
- Roundcube sending through authenticated SMTP submission (587 STARTTLS), with a deterministic mail hostname/HELO identity for outbound delivery
- Optional Resend or SMTP relay configuration, with step-by-step help cards in Settings

### Databases & files
- MySQL/MariaDB databases and database users
- Web file manager for your site files
- Backups with retention, including Dropbox backup help in Settings

### Muse AI agent integration (MCP)
- Built-in MCP server: connect your Muse agent and let it help administer your panel — sites, files, DNS, SSL, email, logs and health checks
- Scoped access tokens, so an agent only gets the tools it needs
- Mail tools for agents: read inboxes, send and reply from your panel mailboxes
- Safe concurrent work: per-file write locks with atomic writes and a serialized publish queue

### Google Search Console & Bing Webmaster Tools
- Dedicated Tools cards for Google Search Console and Bing Webmaster Tools, opening statistics pages with clicks, impressions, CTR, position, queries, pages, sitemaps, indexing errors and recommendations
- Connect your own Google/Bing accounts from Settings; credentials stay server-side and each installation only sees its own properties
- Safe technical SEO repairs can run automatically, with backup, live verification, sitemap/IndexNow update and an admin email report

### Hosted-site scanning
- Periodic scanning of your hosted websites for technical SEO, sitemap/robots, canonical, SSL and broken-link problems
- Safe technical issues are repaired automatically and reported by email; impactful changes ask for your acceptance first

### WordPress Audit & Repair
- Audit your WordPress sites for core/plugin/theme vulnerabilities, malware indicators and configuration issues
- Repair directly on the site, with quarantine and post-repair verification
- Wordfence vulnerability data with your own free API key, configured from Settings

### Plans & billing
- Clear plan pricing in the panel, with bring-your-own-server and server-included variants
- Trial anti-abuse protection: one trial per email, domain, IP and card; unpaid activation/registration is a restricted trial for a maximum of 24 hours (no permanent free plan), then continuing means upgrading to a paid plan

### Monitoring & security
- Uptime Monitor: per-site status with 60-second checks and 30-day uptime history
- Health watchdog with automatic restart, rollback that preserves your local client data, and log rotation
- Anti-bot and scanner rate limits, brute-force protection and login rate limiting
- Automatic updates with signed packages, staged rollout and rollback

## Requirements

- Ubuntu 22.04/24.04 or Debian 12, root access
- 1 GB RAM minimum (2 GB recommended), 5 GB free disk

## Support

Support is available from inside the panel after installation.
