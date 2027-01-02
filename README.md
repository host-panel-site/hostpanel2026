# HostPanel — Client Hosting Control Panel

HostPanel is a self-hosted client hosting control panel for Ubuntu/Debian VPS servers. From one web dashboard you manage websites, domains, DNS, SSL, email, databases, files, backups, cron jobs and FTP — with Website Builder AI, an adaptive CMS, WordPress Audit & Repair, support tools and Muse AI integration through MCP.

The panel interface is available in **Romanian and English (RO/EN)**, with an explicit language selector. The current published panel release is **2.1.1.1153 stable**. The installer in this repository is **2027-01-02.680** and downloads the current signed HostPanel package during installation or update.

**Website:** https://host-panel.online

## Install

Run on a fresh Ubuntu 22.04/24.04 or Debian 12 VPS as root:

```bash
curl -sSL https://raw.githubusercontent.com/host-panel-site/hostpanel2026/main/install.sh | bash
```

The installer:

- downloads the panel package over HTTPS;
- verifies the SHA256 checksum and the signed package manifest;
- installs and configures the required system services;
- generates installation-specific secrets on the server;
- configures Nginx descriptor/connection limits for busy panels and websites;
- runs detached so an SSH disconnect does not kill the installation;
- writes progress to `/var/log/hostpanel-install.log`;
- supports verified updates with health checks and rollback.

## Website Builder AI

Website Builder AI is the built-in route for creating a complete website from a prompt/chat workflow:

- Romanian and English panel/builder experience;
- explicit site-type choice: one-page website with admin, multipage website with admin, or online shop (portals were removed);
- prompt-first creation, with optional example/old-site links for importing real business data and photos;
- live preview while the site is being built;
- saved/resumable projects;
- preview publication before final domain publication;
- final publication to the client domain after checks and final approval;
- SEO metadata, Open Graph data, sitemap and robots handling;
- contact forms and domain mailbox creation at final publication;
- help/tooltips for the builder and panel tools.

### Template galleries

The builder includes separate galleries for:

- **presentation websites** — 365 models;
- **online shops** — 75 models.

That is **440 templates** in the current gallery. Each gallery opens only its own site type. A chosen template is cloned and personalized while preserving its design and the requested site type. Client templates are not added to the public galleries.

Template models include complete site structure rather than a single landing page: navigation, generated pages, Blog, Gallery where applicable, FAQ, legal pages, GDPR/cookie consent, contact/map/form and footer. Shops include catalog, own SEO product pages, cart, client account, checkout, order dashboard and admin/client order emails. Presentation CMS sites never include a shop catalog/cart/checkout.

> RO/EN support is built into the panel and builder. A final hardcoded sentence-by-sentence English pass for every template interior is being verified separately, so this README does not claim that every template sentence is already final in English.

## Adaptive CMS

The CMS adapts to the chosen template instead of forcing the template into a generic admin design:

- company data, logo/images, contact details and phones;
- homepage sections and slideshow;
- services, portfolio and photo gallery;
- pages, FAQ, About and legal pages;
- Blog editor with articles, images, categories/tags, metadata and publication state;
- SEO/LLM readiness, Open Graph image handling, sitemap, robots and `llms.txt`;
- design/colors and section ordering;
- visitor counter and visit statistics;
- edits saved in admin are reflected on the public website;
- admin access from the builder preview and from the published site's `/admin/` route.

### Shop dashboard

Online shops have a dedicated RO/EN administration dashboard:

- shop products, categories, orders, customers/users, coupons, delivery, pages, Blog, theme, integrations, emails, reports, settings and journal;
- dashboard cards/graphs, recent activity and operational summaries;
- seed data, colors, font and logo taken from the chosen template;
- product changes reflected on the storefront frontend; compact dashboard lists expand on click, with photo upload boxes for editable images.

## Websites, domains, DNS and SSL

- Websites, domains and subdomains served by Nginx + PHP-FPM;
- per-site settings, redirects and PHP configuration;
- built-in DNS management with automatically generated zones and editable records;
- A/www, MX, SPF, DKIM and DMARC records;
- automatic Let's Encrypt SSL certificates and renewal;
- SSL for website, `mail.` and `webmail.` hostnames where applicable;
- uptime/status checks and SSL expiry visibility;
- client DNS zones are included in the nameserver catalog sync, so secondary nameservers receive new client zones automatically.

## Email

- Email accounts on your own domains;
- Postfix/Dovecot mail stack;
- Roundcube webmail over HTTPS;
- authenticated SMTP submission on port 587 with STARTTLS;
- SPF, DKIM and DMARC authentication;
- deterministic mail hostname/HELO identity for outbound delivery;
- optional Resend or SMTP relay configuration with in-panel help;
- mailbox creation for a published website domain.

## Databases, files, backups, cron and FTP

- MySQL/MariaDB databases and database users;
- web file manager for website files;
- backups with retention and Dropbox backup help in Settings;
- cron job management;
- FTP account management;
- disk guard, log rotation and safe cleanup/retention;
- package/version retention that protects the stable release and rollback copies.

## WordPress Audit & Repair

- Audit WordPress core, plugins, themes, users, files and database indicators;
- vulnerability information through Wordfence data with your own API key;
- repair directly on the site, with quarantine and post-repair verification;
- sensitive actions, such as XML-RPC disabling and major upgrades, require separate confirmation;
- audit results grouped by severity with repair actions where safe;
- no mandatory backup before repair: direct repair with quarantine, post-repair verification and 7-day retention.

## Support in Romanian and English

- Live support and support tickets inside the panel;
- support email handling through the same assistance flow;
- answers in the client's language, Romanian or English;
- step-by-step help for Website Builder, CMS, shops and panel functions;
- escalation for prices, manual payments, negotiations, signings, security/credential matters and other decisions that need the owner.

## Muse AI integration through MCP

HostPanel includes an MCP server so a Muse agent can help administer the client's own panel:

- connect Muse to the panel MCP endpoint;
- help with websites, Website Builder, files, DNS, SSL, email, databases, logs and health checks;
- scoped/revocable access tokens, so an agent receives only the tools it needs;
- read-only monitoring scope for agents: health, incidents, logs, service status, SSL/uptime, mail queue, processes, ports and PHP-FPM status, without ban/restart/write/publish permissions;
- secure one-time claim flow for delivering a permanent scoped token to the owner for entry into the agent's secure connection form;
- mail tools for reading inboxes and sending/replying from panel mailboxes where the token scope allows it;
- per-file write locks, atomic writes and a serialized publish queue for safer concurrent work;
- MCP rate limiting configured for normal multi-agent panel use;
- 244 owner-level MCP tools, isolated per installation, including Ranking Checker, SEO Audit GSC + Bing and AEO/GEO tools for the owner's own Muse.

Secrets are generated and stored server-side. They are not included in this repository or in the public installer.

## Google Search Console, Bing, Ranking, SEO Audit, AEO/GEO and uptime

- Combined Google Search Console & Bing Webmaster Tools card, plus dedicated Ranking Checker, SEO Audit GSC + Bing and AEO/GEO + Monthly Report Tools cards;
- clicks, impressions, CTR, position, queries, pages, sitemaps, crawl and indexing information;
- connect your own Google/Bing accounts from Settings by OAuth or Bing API key; Settings and Help show the personalized Bing OAuth Redirect URI for your own panel domain, with a copy button; credentials stay server-side and each installation sees only its own properties;
- Ranking Checker uses official GSC/Bing average position first and a Muse SERP top 50 snapshot only when official data is missing or competitors are requested; the server calculates position from submitted evidence, with history, trends, weekly scheduling and email reports;
- SEO Audit GSC + Bing scans one site or all hosted sites in the background with live progress, isolated per-site errors, safe automatic repairs, weekly internal scheduling and a monthly found/repaired/remaining report inside the Audit Ranking email;
- AEO/GEO scans `llms.txt`, schema, direct answers, AI robots policy, canonical and sitemap first, then applies safe repairs from real site data; editorial, prices and testimonials need owner acceptance; AI visibility is observed by the owner's Muse without position/citation promises;
- Owner AEO/GEO data in Settings (name, company, area, hours, social profiles and official websites) is isolated per installation and used for sameAs, author, area/hours and `llms.txt`; a fresh client installation starts empty;
- hosted-site scanning for technical SEO, sitemap/robots, canonical, SSL and broken-link problems;
- safe technical SEO repairs with backup, live verification, sitemap/IndexNow update and an admin email report;
- impactful changes ask for acceptance first;
- Uptime Monitor with per-site status, frequent checks and history.

## Monitoring and security

- Health watchdog with automatic restart and rollback that preserves local client data;
- brute-force protection, login rate limiting and anti-bot/scanner limits;
- permanent IP banning for confirmed attackers where the owner/admin scope allows it;
- log analysis for panel, Nginx, mail, authentication, MySQL and system services;
- automatic signed updates with staged rollout and rollback;
- Nginx file-descriptor and connection limits configured by the installer;
- trial anti-abuse protection: one trial per email, domain, IP and card; unpaid activation/registration is a restricted trial for a maximum of 24 hours, with no permanent free plan.

## Plans

The panel shows clear plan pricing, including bring-your-own-server and server-included variants where offered. Website design/package payments that are agreed manually remain owner decisions; the panel workflow does not block a final approved website publication on a separate design-payment confirmation gate.

## Requirements

- Ubuntu 22.04/24.04 or Debian 12;
- root access;
- 1 GB RAM minimum, 2 GB recommended;
- 5 GB free disk minimum.

## Support

Support is available from inside the panel after installation.
