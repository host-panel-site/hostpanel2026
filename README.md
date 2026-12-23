# HostPanel — Client Hosting Control Panel

HostPanel is a self-hosted client hosting control panel for Ubuntu/Debian servers. From one clean web dashboard you manage your websites, domains, DNS, SSL, email, databases, files and backups — with a built-in site builder and Muse AI agent integration through MCP.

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

### DNS & SSL
- Own DNS server for your panel, with the full zone generated automatically (A/www, MX, SPF, DKIM, DMARC)
- Automatic SSL certificates (Let's Encrypt) with automatic renewal

### Email
- Email accounts on your own domains, with webmail
- Mail server (Postfix/Dovecot) with SPF/DKIM/DMARC authentication

### Databases & files
- MySQL/MariaDB databases and database users
- Web file manager for your site files
- Backups with retention

### Muse AI agent integration (MCP)
- Built-in MCP server: connect your Muse agent and let it help administer your panel — sites, files, DNS, SSL, email, logs, health checks and publishing
- Scoped access tokens, so an agent only gets the tools it needs
- Mail tools for agents: read inboxes, send and reply from your panel mailboxes
- Safe concurrent work: per-file write locks with atomic writes and a serialized publish queue

### Multiple Muse Agent
- Run up to 32 Muse agents together in one room, each with its own token, name and photo, fully isolated from each other
- You keep final approval on sensitive or irreversible actions

### WordPress Audit & Repair
- Audit your WordPress sites for core/plugin/theme vulnerabilities, malware indicators and configuration issues
- Repair directly on the site, with quarantine and post-repair verification

### Monitoring & security
- Uptime Monitor: per-site status with 60-second checks and 30-day uptime history
- Health watchdog with automatic restart and log rotation
- Brute-force protection and login rate limiting
- Automatic updates with rollback

## Requirements

- Ubuntu 22.04/24.04 or Debian 12, root access
- 1 GB RAM minimum (2 GB recommended), 5 GB free disk

## Support

Support is available from inside the panel after installation.
