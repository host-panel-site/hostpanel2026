# HostPanel — Modern Hosting Control Panel with AI Agents

HostPanel is a self-hosted hosting control panel for Ubuntu/Debian servers: websites, DNS, SSL, databases, email, files, backups and a built-in site builder — managed from a clean web dashboard, with built-in Muse AI agent integration through MCP.

**Website:** https://host-panel.online

## Install

Run on a fresh Ubuntu 22.04/24.04 or Debian 12 VPS as root:

```bash
curl -fsSL https://panel.host-panel.site/install/install.sh -o install.sh
curl -fsSL https://panel.host-panel.site/install/install.sh.sha256 -o install.sh.sha256
sha256sum -c install.sh.sha256
sudo bash install.sh
```

Or use the bootstrap in this repository:

```bash
curl -sSL https://raw.githubusercontent.com/host-panel-site/hostpanel2026/main/install.sh | bash
```

The installer downloads the panel package over HTTPS, verifies its SHA256 checksum and its Ed25519-signed manifest (with python3 + openssl, no Node.js needed for verification), installs all system dependencies in a single apt transaction, and runs detached so an SSH disconnect cannot kill the installation. Progress is logged to `/var/log/hostpanel-install.log`.

## Features

### Core hosting
- Websites, domains and subdomains with Nginx + PHP-FPM
- Own DNS server per panel: full zone generated automatically (A/www, MX, SPF/DKIM/DMARC)
- Automatic SSL certificates (Let's Encrypt) with renewal
- Email accounts, webmail and mail server (Postfix/Dovecot) with hardened configuration
- Databases (MySQL/MariaDB), file manager, backups with retention
- Built-in site builder / CMS for static sites, with SEO tools (sitemaps, meta, canonical/hreflang)
- Plans scale from free (1 domain / 1 database / 1 email account) upward; upgrades from the dashboard via Stripe

### Muse AI agent integration (MCP)
- Built-in MCP server: connect your Muse agent and let it administer the panel — sites, files, DNS, SSL, email, logs, health checks and publishing
- Zone tokens with scoped toolsets (e.g. content zone, prospecting zone, full access), so each agent only gets the tools it needs
- Mail tools for agents: read inboxes, send and reply to client email directly from the panel mailboxes
- Per-file write locks with atomic writes, and a serialized publish queue (parallel publishes wait their turn, detached from panel restarts)

### Multiple Muse Agent
- Run up to 32 Muse agents together in one room, each with its own token, name and photo, fully isolated
- Agents coordinate tasks in the room while the owner keeps final approval on sensitive or irreversible actions

### WordPress Audit & Repair
- One-click audit of WordPress sites: core/plugin/theme vulnerabilities (Wordfence CVE data), malware indicators, configuration issues
- Direct repair on site with quarantine and post-repair verification, 7-day quarantine/backup retention

### Client Brief Forms (Formulare)
- Admin-only "Formulare" section with a table of client brief forms: client, package, paying status, state (unfilled / pending / completed / sent to agents / implemented), answers and uploaded photos
- Each client completes their own form through a unique token link received by email — checkboxes, autosave, up to 5 photo uploads
- Forms are issued only to paying hosting + panel clients, so agents can build the site automatically from the answers

### Monitoring & security
- Uptime Monitor: per-site status, 60-second checks, 30-day uptime history bars and incident digest alerts (one DOWN / one RECOVERED email, SSL grouped)
- Brute-force protection: fail2ban + permanent UFW bans, checked every 30 minutes, with immediate alerts on compromise attempts
- Critical-error watchdog: panel health checked every 60 seconds, auto-restart with state saved before restart, log rotation and retention
- Hourly log monitoring, daily audit report by email, disk guard with automatic cleanup of old versions/backups
- Login rate limiting, hardened SSH/mail, per-installation secrets generated locally, signed Ed25519 identity per installation — panels talk to the master service with signed requests, no shared tokens
- Your panel gets an HTTPS address under `*.panel.host-panel.site` automatically
- Auto-update with rollback and canary/stable release channels

## How it works

- Each installation gets its own signed identity (Ed25519). Panels talk to the master service with signed requests — no shared tokens.
- Clients can build their site themselves in the panel with Muse guidance, or order a custom design: brief form → preview → final approval → payment → automatic publish to their domain.
- Agencies and freelancers can host and build their own clients' sites independently in the panel, keeping the client relationship.

## Requirements

- Ubuntu 22.04/24.04 or Debian 12, root access
- 1 GB RAM minimum (2 GB recommended), 5 GB free disk

## Support

Support is available from inside the panel (Support section) after installation.
