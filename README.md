# S-UI-Panel-For-Filtered-VPS

**A self-hosted VPN for a VPS whose IP is filtered.**

If your VPS IP is blocked on some (or all) networks, pointing any VPN
protocol straight at it fails — the block is at the IP level, so the IP
itself has to disappear behind Cloudflare. This setup does exactly that,
with no Iranian server, no custom domain, and no public port:

- **s-ui panel** on the VPS to create users with per-user traffic volume
  and expiry dates (localhost only, never exposed directly).
- **Two Cloudflare quick tunnels** (`trycloudflare.com`): one in front of
  the VLESS inbound, one in front of the panel. The tunnel hostnames
  change on every restart — nothing below depends on them staying fixed.
- **A Cloudflare Worker** (`workers.dev`) as the one fixed address your
  clients ever need: it serves each user's subscription and always points
  at the *current* tunnel hostname, and it proxies the panel at a fixed
  URL too. A sync timer on the VPS keeps the Worker up to date every
  60 seconds.
- **Split routing for Iranian traffic** (optional, editable): Iranian
  domains and IPs go direct, everything else goes through the VPN.
  The panel's own routing settings are synced into the client profile
  automatically.

Clients: **Hiddify / v2rayNG** (base64 subscription link), **Happ**
(full Xray JSON profile with external DNS through the tunnel) and the
**official sing-box app** (full JSON profile) — the Worker serves each
format automatically from the app user-agent. Protocol: **VLESS + WebSocket + TLS** —
plain WireGuard / OpenVPN / Shadowsocks do not survive DPI here, and
XHTTP stream-up does not survive the Cloudflare tunnel (tested).

> Latest live proof: filtersui 1.6.6 on Ubuntu 22.04 with s-ui 1.7.2
> and cloudflared 2026.12.2 (2026-12-29). The installer always checks
> for the newest s-ui and cloudflared releases; see Supported versions.

## One-command install

On a fresh Ubuntu/Debian VPS, as root (or with `sudo`):

```bash
curl -fsSL https://github.com/davang4/S-UI-Panel-For-Filtered-VPS/archive/refs/heads/main.tar.gz \
  | tar xz && cd S-UI-Panel-For-Filtered-VPS-main && sudo bash install.sh install
```

Or clone it first if you prefer to read the scripts before running them
(please do — see [SECURITY.md](docs/SECURITY.md)):

```bash
git clone https://github.com/davang4/S-UI-Panel-For-Filtered-VPS.git
cd S-UI-Panel-For-Filtered-VPS
sudo bash install.sh install
```

The installer asks once for a Cloudflare API token (typed hidden, stored
in `~/sui-vpn/state.env`, mode 600, never printed). Create it with this
one-click link — the permissions are already ticked, just press
"Continue to summary" and "Create Token":

[Create the Cloudflare API token](https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22workers_scripts%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22workers_kv_storage%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22account_settings%22%2C%22type%22%3A%22read%22%7D%5D&accountId=*&zoneId=all&name=SUI-Panel-Sub)

Or create it manually at dash.cloudflare.com → My Profile → API Tokens
→ Create Token, with:

- Account → **Workers Scripts → Edit**
- Account → **Workers KV Storage → Edit**
- Account → **Account Settings → Read**

No zone permissions are needed. A token with these two permissions
cannot touch your domains, DNS records, or tunnels.

That token is the **only manual Cloudflare step**. Everything else on
the Cloudflare side is automatic: the installer verifies the token,
picks the account (asking only if the token sees several), registers
a `workers.dev` subdomain if the account has none, creates or reuses
the KV namespace, uploads the Worker, and enables its `workers.dev`
route. The one thing no script can do for you is create that first
token — Cloudflare needs a human to create the first credential.

It also asks for nothing else: usernames, passwords, the panel's secret
path, the WS path and the subscription secret are all generated
on-server. **Save the block printed at the end** — the panel password
and your subscription URL are shown once.

**Ports.** The installer uses three localhost ports: panel `2095`,
subscription server `2096`, inbound `10087`. If one is already taken
by another program, the installer says so and lets you type a
different one — press Enter to take the random free port it suggests.
When stdin is not a terminal (e.g. the install is pasted into a
detached tmux session), it picks a random free port itself and tells
you which one. A port already used by our own s-ui is kept silently,
so re-running the installer never moves the panel. To choose the ports
yourself up front:

```bash
PANEL_PORT=12095 SUB_PORT=12096 IN_PORT=11087 sudo -E bash install.sh install
```

The resolved ports are saved in `~/sui-vpn/state.env`, so re-runs and
`sui_setup.py` keep using them.

## What gets installed — and what does not

| Installed | Untouched |
|---|---|
| `~/sui-vpn` (binaries, DB, state, logs) | Everything else on the server |
| systemd units: `sui-panel`, `sui-tunnel`, `sui-panel-tunnel`, `sui-sync(.timer)`, `sui-watchdog(.timer)`, plus one logrotate config for our two tunnel logs | No firewall changes, no public ports |
| Cloudflare: one Worker (`sui-sub`), one KV namespace (`sui-sub`), one API token | Your domains, DNS, existing tunnels |
| s-ui panel on `127.0.0.1:2095`, inbound on `127.0.0.1:10087` | — |

Ports are overridable: `PANEL_PORT=12095 SUB_PORT=12096 IN_PORT=11087 sudo bash install.sh install`.
The first client name defaults to `main`; override with `FIRST_CLIENT_NAME=alice`.
To pass the Cloudflare token without the interactive prompt (e.g. inside
tmux, where hidden `read` can fail), export `CF_API_TOKEN` and
`CF_ACCOUNT_ID` before running the installer.

## Management

After install, every command also works from any directory — no `cd`
needed. `sudo filtersui` with no command opens a numbered menu (the
banner, the fixed panel address and the server code are shown at the
top, so you know which server you are on); pick a number — no need to
type the command name — and the menu comes back after each action
until you pick 0. A number also works as a direct argument
(`sudo filtersui 3` runs `status`), and the direct commands work too.
The menu is in English, and `filtersui` has its own version
(`FILTERSUI_VERSION`, currently 1.6.6) — `sudo filtersui version`
prints it together with the s-ui and cloudflared versions:

```bash
sudo filtersui          # numbered menu
sudo filtersui status   # or: sudo sui-vpn status
sudo sui-vpn show
```

`sudo bash install.sh help` (in the install directory) prints the
same list. Running with no command used to start a full install —
now it opens the menu; install explicitly with `install` (the
one-command install above already does).

Destructive actions always ask first, in the menu and on the command
line: `uninstall` (removes the panel, tunnels and `~/sui-vpn`),
`change-subdomain` (changes the fixed address of every worker on the
account), and `restore` (replaces `~/sui-vpn` with the backup).
`update-sui` and a re-run of `install` do not ask — they snapshot the
DB + state first (`~/sui-vpn/backups/`, last 5 kept), so they are
reversible.

### Command reference

| Command | What it does |
|---|---|
| `menu` | Numbered menu (the default when no command is given). |
| `install` | Full install (panel + tunnels + Worker + sync timer). Re-running it is safe: it keeps existing state and only fills in what is missing, and snapshots the DB + state first. |
| `show` | Panel URL, current tunnel URL, fixed subscription URL, panel login. |
| `status` | Service states, tunnel URLs, last tunnel log lines, last sync run, and the real health check: worker `/health` + `/sub`, panel through its tunnel, last sync state. Start here when something is wrong. |
| `sync-now` | Sync clients to the Worker right now (the timer does this every 60 s anyway, and immediately when a tunnel URL changes). |
| `sync-now --dry-run` | Preview what would sync, including the full links. Writes nothing. |
| `sync-now --force` | Rewrite everything to KV even if nothing changed locally (use after a Worker/KV move, or when another server overwrote this server's `panel:host`). |
| `deploy-worker` | Re-upload `worker.js` to Cloudflare after editing it. Reuses this server's Worker + KV (by server code); if `state.env` lost its names, it finds and adopts the server's existing Worker + KV instead of creating new ones. |
| `change-subdomain [name]` | Replace the account's workers.dev subdomain with a custom one (it changes the fixed address of every worker on the account; re-run `deploy-worker` on each other server afterwards). |
| `update-sui` | Replace s-ui with the newest GitHub release. Checks the version first — if s-ui is already the latest, it says so and does nothing (no download, no restart). A major-version jump (1.x → 2.x) asks first, because a new major version can reset the panel database on first start. Verifies the new binary runs first and keeps a timestamped backup of the old one. cloudflared is checked the same way: a restarted tunnel gets a bounded five-minute wall-clock wait for its fresh quick-tunnel hostname to answer publicly like its origin (a registered log line alone never passes), and a rollback restarts only tunnels that attempt actually touched. Snapshots the s-ui DB + state first (`~/sui-vpn/backups/`, last 5 kept). |
| `panel-on` / `panel-off` | Allow / stop panel access from the internet. Off means the panel is reachable only via SSH forward. |
| `backup` | Tarball of `~/sui-vpn` (mode 600) in the home directory, with a progress bar (on a terminal), its size, and the `scp` command to download it. Contains every secret — copy it off the server. |
| `restore [file]` | Restore `~/sui-vpn` from a backup tarball and restart the services. With no file it lists the backups on this server (auto pre-change snapshots + manual backups, newest first, with date and size) and restores the one you pick by number; a path still works for a backup copied in from outside. On a fresh server, run `install` afterwards (it keeps the restored state). |
| `uninstall` | Remove the install from the server (below). Asks first. |
| `version` | Show the versions on this server: filtersui, s-ui, cloudflared. |
| `doctor` | Manual, read-only, offline local diagnosis (menu 18): memory/swap/pressure/disk, binary versions, database vs state vs unit vs running tunnel ports, listeners, units and timers, sync and watchdog freshness, log sizes, and neighbours on a shared VPS (crash-looping services, the biggest processes). It contacts nothing, changes nothing, prints no secret or tunnel/subscription address or hostname (unit/process names are shown), and exits 0 (pass), 2 (warnings only) or 1 (a failure). |
| `update-filtersui [--check]` | Manually update filtersui itself (menu 19), not just s-ui/cloudflared, only from the installed script. This repo has no dependable tags/releases yet, so `main` is the practical published line; the command resolves it to one exact commit, downloads only that commit over HTTPS with no redirect, safely validates the bundle and its declared runtime/external paths before running any of it, and installs it only when its version is strictly higher and you confirm with an explicit `y`. Equal-version commits, downgrades and binary pins are refused. It snapshots DB/state (SQLite online backup) plus declared code/units, journals the update so a power cut or lost SSH session is recovered on the next run, pauses and drains only our timers/oneshots, checks s-ui + cloudflared, redeploys a changed Worker only from the complete stored identity, syncs once after it, health-checks locally and rolls back on failure without blindly restoring a live DB. Trust is GitHub over TLS plus validation, with no independent signature. `--check` changes nothing and exits 2 when an update is available. No timer ever self-updates. Installs older than 1.6.0 do not have this option and must reach it once by the old manual bundle method. |
| `help` | Show the command list. |

### Users

Open the panel (fixed Worker URL + secret path, or `install.sh
show`), Clients → add. Set Volume (GB, `0` = unlimited) and Expiry.
Within ~60 s the sync writes their subscription to the Worker; their
subscription URL is `https://<worker>.workers.dev/sub/<secret>/<name>`
— the panel builds this link itself from the Subscription URI the
installer set, so just copy it from the panel. Volume and expiry are
enforced by the sync: expired or over-quota users disappear from the
Worker automatically.

- **Disable / delete a user:** toggle Enable off, or delete the client
  in the panel. The next sync (≤ 60 s) removes their keys from the
  Worker, so their subscription stops working. To revoke a leaked
  link immediately, delete the client and run `sync-now`.
- **Rename a user:** the old name key is deleted and the new one is
  published on the next sync. Hand out the new link from the panel.
- **Update a client app:** in Hiddify / v2rayNG / sing-box, update the
  remote subscription. The URL never changes, even when the tunnel
  restarts.

### Logs and health

```bash
sudo bash install.sh status                 # services + tunnel logs + last sync + health check
sudo journalctl -u sui-panel -n 50          # panel log
sudo journalctl -u sui-tunnel -n 50         # tunnel log
sudo journalctl -u sui-sync.service -n 20   # last sync runs
curl -s https://<worker>.workers.dev/health   # Worker alive? prints "ok"
sudo bash install.sh sync-now --dry-run     # what the Worker currently serves
```

The health check at the end of `status` is end-to-end, not just
"is the process alive": it fetches the Worker's `/health`, fetches
this client's own `/sub` URL from the Worker (KV + Worker + the
client's key in one call), loads the panel login page **through its
tunnel**, proves the VPN inbound through its public tunnel (404 is
healthy; only 400/404/405 prove the origin, so every 5xx and 1016 fail), and reports the last sync run. A
`FAIL` line there tells you which hop is actually broken.

A low-priority watchdog runs every two minutes so a dead quick tunnel
does not wait for a human. A healthy run is four bounded sequential
GETs (the local panel check is its light root 404, not a second login)
and no sync/KV write. The last tunnel URL is cached in mode-600 state so
log spam alone cannot restart a healthy tunnel. Only three consecutive public failures, a
healthy local origin, and outbound Cloudflare connectivity together
restart the affected tunnel and sync its new hostname. The panel/core
are never touched, and `panel-off` stays off.

`sudo filtersui doctor` is the local half of that picture, for when the
machine itself feels wrong: one screen of PASS/WARN/FAIL evidence about
resources, port agreement, units, freshness, log sizes and the other
things sharing the VPS. It is manual only — in no timer, sync, watchdog,
Worker or traffic path — makes no network connection, writes nothing
(the database is opened read-only, for its port columns only), and its
output carries no secret, tunnel/subscription hostname or address, or
client name (unit and process names are shown, deliberately), so it is
safe to paste when asking for help. It makes no speed claim; it simply
cannot be in the way of a connection it never touches.

The two tunnel logs rotate by size (`/etc/logrotate.d/sui-vpn`: 5 MB,
three uncompressed copies, `copytruncate` so cloudflared is never
restarted or signalled; mode 600). The hostname line was made
recoverable first: sync, the watchdog and the installer share
timestamped mode-600 caches — when a log has no evidence the newer
validated cache wins, one from before the tunnel unit started is
rejected, and a requested new tunnel falls back nowhere. Legacy
untimestamped caches are best-effort. Waits after a restart accept
fresh log evidence only, never a cache.
logrotate runs daily, so a burst can pass 5 MB before the next run;
this bounds growth, it is not a hard ceiling. The sync and watchdog
oneshots also carry generous ceilings (sync 256 MB RAM + 128 MB swap;
watchdog 384 + 192 MB, because it runs sync as its own child), so a
runaway is bounded — together they could still reach 640 MB RAM +
320 MB swap, so this is a bound, not a headroom guarantee. The panel and cloudflared
have no caps at all.

### Optional Telegram alerts

Run `sudo filtersui alerts-setup`, then `sudo filtersui alerts-test`.
Secrets are entered with hidden prompts on the server and stored in
mode-600 `alerts.json`; never paste them into chat or a command line.
You need only a Telegram bot token and chat ID. The token prompt is
hidden; the same bot serves the external monitor and server watchdog.

The external Worker cron checks the public VPN and panel tunnels every
two minutes and alerts after two consecutive failures (about 2-4 minutes),
even if the VPS is dead. Steady healthy runs write no KV after the hosts are first seen; missing health keys before the first sync do not false-alert. The server watchdog
adds the local cause: panel/inbound, outbound network, stale/failed sync,
and tunnel recovery, with no extra healthy-run requests or panel load.
One down alert, a reminder at most every six hours, and one recovery alert
are sent. If Telegram delivery fails, the pending message retries on the
next check and then with bounded backoff instead of being marked delivered. Messages contain no hostname, subscription link, secret path,
UUID or IP. Workers Free allows five Cron Triggers per account, so five
alerting servers share that account limit. Per server the monitor is
720 cron runs and about 3,600 small KV reads/day; KV writes happen only
on first sight, counter/incident changes, or bounded delivery retries. `alerts-status` shows no
secrets; `alerts-off` disables server alerts and removes the cron.

### Backup and restore

```bash
sudo bash install.sh backup                              # -> ~/sui-vpn-backup-<date>.tar.gz
sudo bash install.sh restore                              # lists on-server backups, pick by number
sudo bash install.sh restore ~/sui-vpn-backup-<date>.tar.gz
```

The backup holds `state.env` (panel password, Cloudflare token,
client UUIDs, subscription secret) and the s-ui database — everything
needed to rebuild the exact same install with the same subscription
links. **Copy it off the server**; a backup that only exists on the
VPS dies with the VPS. `backup` prints the file's path, its size, and
the `scp` command to download it (or use SFTP, e.g. in Termius).
`restore` with no file lists the backups on this server — the auto
pre-change snapshots in `~/sui-vpn/backups/` and the manual backups
in the home directory, newest first with date and size — and restores
the one you pick by number (it still asks first, since it replaces
`~/sui-vpn`). Both `backup` and `restore` show a progress bar on a
terminal (GNU tar checkpoints, no extra dependency; plain `tar`
without a bar when not on a terminal). To move to a new server: copy
the backup over, run `install` (it keeps the restored state), then
`restore` the file — or restore first and `install` after; both
orders work.

### Uninstall

```bash
sudo bash install.sh uninstall
```

This stops and removes the systemd units and our logrotate config,
and deletes `~/sui-vpn`
from the server, and nothing else. The Cloudflare side stays — remove
it by hand if you want it fully gone:

1. dash.cloudflare.com → Workers & Pages → `sui-sub` → Settings →
   Delete (this also deletes the `workers.dev` address).
2. Workers & Pages → KV → `sui-sub` → Delete.
3. My Profile → API Tokens → `SUI-Panel-Sub` → Delete.

Revoking the token alone already stops all syncing, so step 3 is the
one that matters most.

## How it works

```
phone --TLS--> Cloudflare edge (trycloudflare.com)
                   --WS--> cloudflared on VPS --> 127.0.0.1:10087 (s-ui VLESS)
phone --HTTPS--> Worker (workers.dev)
                   --KV--> current tunnel hostname + per-user links
                   --HTTPS--> panel tunnel --> 127.0.0.1:2095 (s-ui panel)
VPS --every 60s--> sync.py reads s-ui DB + tunnel logs --> Cloudflare KV
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full picture,
[docs/SECURITY.md](docs/SECURITY.md) for the threat model (including the
subscription-link secret), and
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) for the failures we
already hit and fixed.

## Multiple servers

One Worker + KV namespace serves exactly **one** server — but one
Cloudflare account and one API token serve any number of panels. A
fresh install always creates **new** resources with **custom names**:
it asks you to pick a Worker name (or takes a random one), and on the
first install on an account it asks you to pick a workers.dev
subdomain the same way. The names are the two labels of your fixed
address, so they must be yours, not a shared default — if every repo
user had the same address (or the same pattern), one filter rule
could block all of them at once. A re-install of the same server
keeps its stored names and never re-asks.

To choose the names yourself:

```bash
WORKER_NAME=example-panel KV_TITLE=example-panel WORKERS_SUBDOMAIN=example-name sudo -E bash install.sh install
```

The workers.dev subdomain belongs to the Cloudflare **account**, not
to one server — every worker on the account shares it, and the fixed
address is always `<worker-name>.<subdomain>.workers.dev` (there is
no single-label `<name>.workers.dev`). On a fresh install the
installer asks first when the account already has a subdomain —
keep it, or type a custom one — instead of silently keeping a name
you never chose. On an already-installed server, change it with:

```bash
sudo sui-vpn change-subdomain example-name
```

That changes the address of every worker on the account at once, so
afterwards re-run `sudo sui-vpn deploy-worker` on each other server
to refresh its stored worker URL (and hand out the new subscription
links from each panel).

If a requested Worker name is already taken, the installer says so
and either suggests the next free one (press Enter to take it, when
interactive) or picks it automatically (when stdin is not a
terminal) — unless the name is taken by **this** server's own Worker,
in which case it is adopted, not replaced.

### The server code — every server's Cloudflare identity

Every server has one short unique code: the first 8 characters of
its identity UUID (`SERVER_CODE` in state.env, shown by `show` and in
the SAVE block — e.g. `11111111`). The code is stamped into the KV
namespace as `server:code` next to `server:id`, so **everything on
Cloudflare for that server is tied to that code** — its Worker, its
KV namespace, its subscription links. A re-run of `install` or
`deploy-worker` on the same server reuses its stored names and
namespace, never creates new ones.

If `state.env` is ever lost (deleted, or a DB restored without it),
the installer does not start from scratch: before creating anything
new it scans the account's KV namespaces for one whose `server:id`
(or `server:code`) matches a client UUID in this panel's DB, and
adopts that Worker + KV — recovering the worker name, the namespace,
the client UUID and the subscription secret from the panel DB — so
the fixed address stays the same.

If two servers ever share one Worker + KV, they overwrite each
other's `panel:host` (the fixed panel URL flips between the two
panels), `panel:subjson`, the `SUB_SECRET` variable, and any
client-name keys they both have — the classic symptom is a panel that
"doesn't come up" while the VPN configs keep working. The installer
refuses to let that happen: `sync.py` stamps each namespace with
`server:id`, and `deploy-worker` **stops** if the namespace already
belongs to another server (it prints the other server's code and the
command to give this server its own names).

Already sharing one by mistake? On the second server, re-run the
install — it now detects the collision, creates a separate Worker +
KV, re-syncs that server's clients there, and points its panel links
at the new address. Then fix the first server's fixed panel URL: its
sync only writes when something changed locally, so the stale
`panel:host` left by the other server stays until forced:

```bash
sudo sui-vpn sync-now --force
```

(And if a server never got a fixed address at all, `show` says
"worker not deployed yet" — re-run `deploy-worker` and watch for the
"worker URL" line; the deploy fails loudly if the token, account, or
KV step breaks.)

## Panel routing — panel settings apply, with leak guardrails

Any routing rule you set in the panel reaches the clients: the sync
reads **all three places** s-ui keeps routing — the Subscription JSON
Extension (`subJsonExt`, the advanced interface / Rules page), the
subscription JSON template (`subJson`), and the core config — before
s-ui 1.7.0 its route/dns in `config`, from 1.7.0 that base config plus
the `route_rules` / `dns_rules` / `dns_servers` tables — merges them
and publishes them to the Worker
as `panel:subjson`. Single-value settings (DNS, `final`,
`default_domain_resolver`) come from the highest-priority source that
sets them; `rules` and `rule_set` are combined from all three, so a
rule set in any place applies. A rule takes effect on the next sync
(within ~60 s) after the client updates its subscription.

Examples — set these in the panel's Subscription JSON Extension:

```json
{
  "rules": [
    { "domain_suffix": ["doubleclick.net", "googlesyndication.com"], "outbound": "block" },
    { "domain_suffix": [".cn"], "outbound": "direct" }
  ]
}
```

The first blocks ads for every client; the second sends Chinese sites
direct. The same works for Iranian sites and apps — and the Worker
keeps its built-in bypass (`site-ir`: every `.ir` domain plus the big
Iranian services on `.com`/`.org`, and `geoip-ir` for Iranian IPs)
**first**, so a stock template rule routing Iran to the proxy can
never silently undo it. The one exception: an explicit rule *you*
write in the panel that routes Iran to `proxy` will not take effect —
the bypass is always evaluated first. That is deliberate, not a bug.

Guardrails: a panel rule naming an outbound the profile does not
have (a server-side tag from the core config, a typo), or a rule-set
that is not defined anywhere, is dropped instead of breaking the
profile for every client; and a *global* leak never applies — a
direct `final`, catch-all or network-only direct rules, and DNS that
is not provably proxied are refused (see Leaks and updates below).
Explicit rules for named destinations, like the examples above,
still apply exactly as written.

This list is Iran-specific. If you need a different country's split,
edit the `domain_suffix` list in `worker.js` (`site-ir` rule-set) and
the `GEOIP_SRS_URL` constant, then `install.sh deploy-worker`.

The `geoip-ir` IP list is served by the Worker itself
(`GET /geoip-ir.srs`): it fetches the file from GitHub once and keeps
it on Cloudflare's edge cache (fresh 24 h, stale copy 30 d), so a
client's sing-box startup no longer depends on GitHub being reachable
at that moment — or on the tunnel being up, since the phone downloads
the rule-set directly from the same workers.dev host as the
subscription. Before this, the phone downloaded it from GitHub
through the VPN, so a server reboot (tunnel still down) or a GitHub
502 made sing-box refuse to start at all.

**Hiddify / v2rayNG only receive a base64 vless link, which carries
no routing at all — no panel setting can reach them.** For those apps,
configure the split inside the app itself (Hiddify → Settings →
Routing / GeoIP rules). Only the sing-box JSON profile (the official
sing-box app) carries panel routing.


## Leaks and updates

The sing-box profile sniffs first, hijacks plaintext DNS by protocol or
port 53, resolves foreign names by DoH through the proxy (local DNS
only for bypassed Iranian names), is IPv4-only on purpose, and proxies
UDP/QUIC/STUN instead of blocking them. Panel routing cannot leak
globally anymore: a direct `final`, catch-all or network-only direct
rules, and DNS that is not provably proxied are refused, while explicit
rules for named destinations still apply. No configuration can change
the VPS address's reputation, ASN, datacenter flag, or the browser's
timezone and language — [docs/LEAKS_AND_UPDATES.md](docs/LEAKS_AND_UPDATES.md)
states each signal honestly, including the in-app settings base64
clients (v2rayNG/Hiddify) need because a link carries no DNS or routing.

**Update policy, in the code:** every maintenance change — `install`
and re-runs, `update-sui`, `deploy-worker`, `change-subdomain`,
`restore`, `panel-on`, `alerts-setup`, `alerts-off`, manual `sync-now`,
manual `update-filtersui`
— checks s-ui and cloudflared and updates them when it is safe.
Already-latest downloads nothing and restarts nothing for the update itself; a failed check warns
and keeps the working install; confirmation is asked only for a major
s-ui jump; cloudflared is accepted only with a verified SHA-256;
both keep backups and roll back on a failed health check; and no
update ever changes the subscription secret, Worker, KV namespace,
users or subscription address. Read-only commands (including `update-filtersui --check`), the sync timer,
`panel-off` and `uninstall` never upgrade anything. The Worker
`compatibility_date` stays `2025-01-01` deliberately (reviewed
2026-12-12; newer dates only switch on runtime features this code
does not use).

## Supported versions

- **s-ui:** the installer fetches the newest GitHub release by
  default; latest live-tested is 1.7.2. Pin one with
  `SUI_VERSION=x.y.z` if you need a specific release.
- **cloudflared:** the newest GitHub release, accepted only with a
  verified SHA-256; latest live-tested is 2026.12.2
  (`CFD_VERSION=x.y.z` pins it; 2026.11.2 remains the verified
  fallback tag for a fresh install).
- **sing-box core:** whatever the installed s-ui bundles (the Worker
  profile targets the current sing-box JSON format).
- **Cloudflare free tier:** 100k Worker requests/day, 100k KV
  reads/day, 1k KV writes/day — see Known limits below.

## Known limits

- **Quick tunnels have no SLA.** Cloudflare can throttle or kill a
  `trycloudflare.com` tunnel, and its hostname changes on restart
  (the Worker hides that from clients). If you want a stable hostname,
  replace the quick tunnel with a **named tunnel + a cheap separate
  domain** — the Worker/subscription design stays the same.
- **Hysteria2 does not work through a Cloudflare tunnel** (UDP/QUIC
  cannot pass it). It only works direct to the VPS IP, i.e. only on
  networks that do not filter that IP, and it needs a public UDP port
  plus a TLS certificate. VLESS+WS is the all-networks path.
- **Exit IP is the VPS IP.** The tunnel hides the VPS IP from the
  networks that filter it; traffic still exits from that IP.
- Cloudflare free tier: 100k Worker requests/day, 100k KV reads/day,
  1k KV writes/day. Only requests that actually hit the Worker count
  toward the 100k — subscription fetches and panel page loads, a few
  hundred a day at most. **VPN data traffic through the quick tunnel is
  not a Worker request and does not count at all**: it goes client →
  Cloudflare edge → `cloudflared` and never touches the Worker. The
  sync writes to KV only when something actually changed.

## License

MIT — see [LICENSE](LICENSE).

See [CHANGELOG.md](CHANGELOG.md) for what's new, and
[CONTRIBUTING.md](CONTRIBUTING.md) if you want to help improve it.
