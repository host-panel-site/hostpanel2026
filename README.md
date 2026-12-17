# HostPanel — Modern Hosting Control Panel

HostPanel is a self-hosted hosting control panel for Ubuntu/Debian servers: websites, DNS, SSL, databases, email, files, backups and a built-in site builder — managed from a clean web dashboard.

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

The bootstrap downloads the installer over HTTPS and verifies its SHA256 checksum before running it. The installer itself verifies the panel package checksum the same way.

## How it works

- Each installation gets its own signed identity (Ed25519). Panels talk to the master service with signed requests — no shared tokens.
- Your panel gets an HTTPS address under `*.panel.host-panel.site` automatically.
- Plans scale from free (1 domain / 1 database / 1 email account) upward; upgrades happen from the dashboard via Stripe.
- Security baseline: Nginx + TLS everywhere, login rate limiting, hardened SSH/mail, per-installation secrets generated locally.

## Requirements

- Ubuntu 22.04/24.04 or Debian 12, root access
- 1 GB RAM minimum (2 GB recommended), 5 GB free disk

## Support

Support is available from inside the panel (Support section) after installation.
