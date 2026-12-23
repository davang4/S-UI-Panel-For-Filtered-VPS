# Architecture

## The problem

The VPS IP is filtered at the IP level on some (or all) networks. Any
protocol pointed directly at that IP fails there — including VLESS,
WireGuard, OpenVPN and Shadowsocks. The IP itself must be hidden, and
the only party that can hide it without an Iranian relay (which this
design refuses) is Cloudflare: clients connect to a Cloudflare edge
address, and Cloudflare forwards the traffic to the VPS over an
outbound tunnel the VPS itself opened.

## Components

```
                          Cloudflare edge
                         +----------------+
                         | trycloudflare  |   quick tunnel #1 (VLESS)
                         | trycloudflare  |   quick tunnel #2 (panel)
                         | Worker + KV    |   fixed workers.dev address
                         +----------------+
                            ^  ^  ^  ^
   clients (Hiddify /      |  |  |  |        VPS (Ubuntu/Debian)
   v2rayNG / sing-box) ----+  |  |  +------> cloudflared --WS--> 127.0.0.1:10087
   (TLS to edge)              |  +---------> cloudflared -------> 127.0.0.1:2095
                              +------------> Worker fetches panel via tunnel #2
   VPS sync timer (60s) -------------------> KV: sub:<uuid>, sub:<name>,
                                              panel:host, panel:subjson
```

### s-ui panel (`sui-panel.service`)
Runs `/root/sui-vpn/bin/sui` with `SUI_DB_FOLDER=~/sui-vpn/db`. It
binds **127.0.0.1 only** (`webListen`/`subListen`), on a configurable
port, under a random secret base path (`webPath`, e.g. `/p-<12 hex>/`).
It owns the client list (SQLite `s-ui.db`: `clients`, `inbounds`,
`settings`) and the VLESS inbound (`vless-ws-tunnel`, also localhost
only). Nothing about the panel is reachable from the internet except
through tunnel #2, and the panel itself returns 404 outside the secret
path.

### Quick tunnels (`sui-tunnel`, `sui-panel-tunnel`)
`cloudflared tunnel --no-autoupdate --url http://127.0.0.1:<port>`.
No account, no domain, no credentials: Cloudflare hands out a random
`https://<words>.trycloudflare.com` hostname, printed into
`tunnel.log` / `panel-tunnel.log`. Both units restart on failure.
**The hostnames change on every restart** — by design, everything
downstream re-reads them.

### Watchdog (`sui-watchdog.service` + timer every 2 minutes)
`watchdog.py` is deliberately calm on a 1-vCPU VPS: `Nice=10`, low
CPU/IO weight, sequential bounded GETs (local panel root 404, one
public login), at most 256 KiB from each log plus a mode-600 last-URL
cache,
and no connectivity gate, sync, or KV write on a healthy run. Three
consecutive public failures plus a healthy local origin and a successful
Cloudflare trace check restart only the affected tunnel, with a
15-minute cooldown and at most one restart per run. Disabled/inactive
units are respected; the panel and core are never signalled.

Existing DB ports are reconciled before units are generated: settings
`webPort`/`subPort`, and the `vless-ws-tunnel` inbound's
`options.listen_port`. State, disk units, and a proven running
cloudflared origin must agree.

### Optional alerts (external cron + server watchdog)

Sync publishes dedicated `vpn:host` and `panel:host` only on change. When
configured, the Worker Cron Trigger (`*/2 * * * *`) checks tunnel roots,
never subscriptions or the secret path, and writes `alert:state` only on
counter/state changes. Two failures alert; reminders are six-hourly.
The server watchdog suppresses duplicate public-tunnel down alerts and
reports local origins, outbound connectivity, sync state and recovery.
Telegram is the only channel. Pending delivery retries next tick, then
with bounded backoff; missing hosts are ignored only until first seen.
The bot token is mode-600 locally and a `secret_text` Worker binding.

### Sync (`sui-sync.service` + `sui-sync.timer` every 60 s + `sui-sync.path`)
`sync.py` (stdlib only) reads, read-only, from the s-ui SQLite DB:

- enabled, non-expired, under-quota clients → one base64 `vless://`
  link each, PUT to KV as `sub:<uuid>` **and** `sub:<name>` (s-ui
  builds panel subscription links from the client *name*, so both keys
  are needed);
- the current tunnel hostname from `tunnel.log` (only the segment after
  the last "Requesting new quick Tunnel", so a stale URL is never
  reused);
- the panel tunnel hostname from `panel-tunnel.log` → KV `panel:host`;
- this install's identity (`CLIENT_UUID`) → KV `server:id`, and its
  short code (first 8 chars) → KV `server:code`, so `deploy-worker`
  can tell when a namespace already belongs to another server — or
  recognise this server's own namespace when state.env is gone (see
  README: Multiple servers);
- the panel's client-side routing, from **all three places** s-ui
  keeps it: `subJsonExt` (the subscription JSON extension), the
  `subJson` template, and the core config — before s-ui 1.7.0 its
  route/dns in `settings.config`; from 1.7.0 the base config's
  remaining dns/route fields plus the `route_rules`, `dns_rules` and
  `dns_servers` tables (ordered by `position,id` / `id`, panel
  id/name/stamp metadata stripped, table lists replacing any stale
  base-config lists, and a partial/unreadable table set treated as a
  DB read error so the previous KV value is kept). Single-value
  keys (dns, `final`, `default_domain_resolver`) come from the
  highest-priority source that sets them; `rules` and `rule_set` are
  combined from all three → KV `panel:subjson`. The worker keeps its
  built-in Iran bypass first regardless, and drops panel rules naming
  an unknown outbound or an undefined rule-set, so a bad panel rule
  can never break the profile for every client.

It writes to KV **only when the digest changed** (KV free tier allows
1,000 writes/day; a 60 s timer would otherwise burn it). Stale
`sub:<uuid>` / `sub:<name>` keys are deleted when a client is removed
or renamed. `--dry-run` prints everything it would sync, including the
full links.

Two more mechanisms keep the sync honest:

- **`sui-sync.path`** (systemd path unit) triggers a sync the moment a
  tunnel log changes — a quick tunnel gets a new hostname on every
  restart, and waiting for the 60 s timer would leave the old address
  in KV for up to a minute. The timer stays as the safety net.
- **Retries + run state.** Each Cloudflare API call is retried with
  backoff (3 attempts) on transient failure; a 403/404 is reported at
  once, never retried. Every run records `last_run` (epoch) and
  `last_error` in `sync-state.json`, which `status` / `run_checks`
  reads — so a stuck timer or a failing sync is visible instead of
  silent. The journal lines never print secrets: UUIDs are masked,
  the panel host is not repeated, and a failed KV write names the
  client by name, not by UUID.

### Doctor, log rotation, and oneshot ceilings

`doctor.py` (`filtersui doctor`, menu 18) is diagnosis, not part of the
running system: manual only, offline, read-only, and in no timer, sync,
watchdog, Worker or traffic path. It reads /proc, the three port keys
of `state.env`, the port columns of the DB (`mode=ro` plus
`query_only`, SQL-size-capped values, a WAL without `-shm` skipped
with a warning; never `immutable`, which could miss committed WAL data),
the tunnel unit files, each running cloudflared's loopback origin port
(only that number, never the command line), `ss` listeners identified
by sui-panel's MainPID (s-ui embeds the core; never by comm name), one bounded
`systemctl show` for our units and one capped neighbour scan (200 loaded
services, restart counts since unit load, so a warning never a failure),
and the biggest processes by RSS. Watchdog freshness comes from
systemd's monotonic exit/trigger timestamps plus CLOCK_MONOTONIC, never
the state file's mtime — a healthy unchanged run writes nothing, so an
old mtime is what health looks like. Thresholds are constants in the
file, tuned for a roughly 1 GB VPS. Output is statuses, counts,
versions, resource and port numbers, and process/unit names only.
Exit 0 pass, 2 warnings only, 1 any failure.

Tunnel logs rotate through `/etc/logrotate.d/sui-vpn` (mode 600),
written wherever the units are (re)written and removed by uninstall:
our two logs only, `size 5M`, `rotate 3`, `copytruncate`, `missingok`,
`notifempty`, `nocompress`, `su root root`. The hostname line was made
recoverable first: when a log has no evidence (rotated, missing, spam
past the bounded tail), sync, the watchdog and `_url_from_log` choose
the newer strictly validated timestamped cache across sync and watchdog
(evidence time is never refreshed by reuse), reject a timestamped cache
from clearly before the unit's ActiveEnterTimestamp (one bounded
fallback-only systemctl call; if systemd cannot answer, timestamps
alone decide), and fall back nowhere for a requested new tunnel.
Legacy untimestamped caches (epoch 0) are kept for upgrade
compatibility and are best-effort, not proof. Restart waits, including
cloudflared-update health, are log-only. Normal timer runs with log
evidence do no extra file or systemctl work; the watchdog stamps only a
changed/legacy URL, so steady healthy runs still write no state. If
every cache is lost or rejected, the watchdog counts an active tunnel
with no hostname unhealthy and restarts it after its normal threshold.
A rotation fires the path unit once; ordinarily the digest is unchanged
and that sync writes no KV. logrotate runs daily, so 5M bounds growth
rather than promising a ceiling, and a missing logrotate binary leaves
the config inert (doctor warns) instead of failing an install. Old or
partially shipped scripts gain neither rotation nor caps.

Only the two oneshots carry resource ceilings: `sui-sync` 256M RAM /
128M swap / 64 tasks, `sui-watchdog` 384M/192M/64 because its cgroup
must also hold the sync child it runs after a restart, plus one curl.
Both are several times a healthy run — a ceiling, not a throttle, with
timeouts and priorities unchanged. Honestly, a separate sync plus the
watchdog could together reach 640M RAM + 320M swap: the caps bound a
runaway, they do not guarantee headroom on every 1 GB machine. The
panel and cloudflared deliberately have no caps: they carry the traffic.

### Manual self-update

Menu 19 / `update-filtersui` is the only filtersui-code update path and
is in no timer or traffic path. Only the installed script may run it. It
resolves the fixed official repo's main to one exact commit, follows no
redirect, validates the bounded archive, runtime and external-path
manifests, exact v1 contract, version and syntax without running it,
requires a higher version and an explicit `y`, snapshots the union of the
old and new declarations, journals the update without secrets, pauses
and drains our timers and oneshots, and delegates installation to the new
bundle's token-bound internal `__upgrade-apply-v1`. The old code retains
the lock, timers and rollback; an interrupted update is recovered from
its journal on the next run. The manifests are a repository contract,
not a root sandbox. See `docs/LEAKS_AND_UPDATES.md` for the full contract
and honest limits.

### The menu (`filtersui`) and command dispatch

Two names in PATH point at the same script: `sui-vpn` (the classic
`sudo sui-vpn <command>`) and `filtersui` (the menu). Both are
symlinks to `~/sui-vpn/install.sh`, created by `install` and removed
by `uninstall`. The dispatch at the bottom of install.sh maps names
*and* numbers to commands (`3` = `status`), and with no argument it
opens the numbered menu (`cmd_menu`) instead of installing — the
one-command install always passes `install` explicitly, so nothing
there changes. The menu is in English. It prints the banner (a
filter funnel over the boxed name + version) at the top, then the
fixed panel address and the server code (so you know which server
you are on), loops after each action until 0/q, accepts a command
name as well as a number, and exits at once on stdin EOF, so it
never hangs in a script or on `/dev/null`. It requires root (the
commands it offers do); direct commands keep their own checks
(`show`/`status` work without sudo).

Destructive actions always confirm first, in the menu and on the
command line — `uninstall` (removes the panel, tunnels and
`~/sui-vpn`), `change-subdomain` (changes the fixed address of every
worker on the account), `restore` (replaces `~/sui-vpn`). `update-sui`
and a re-run of `install` do not ask: they snapshot the DB + state
first (`backup_before_change`, last 5 kept), so they are reversible.

### Version and banner

`filtersui` has its own version: `FILTERSUI_VERSION` at the top of
install.sh (semver, currently 1.6.2; PATCH for fixes, MINOR for new
features, MAJOR for breaking changes). `sudo filtersui version`
prints it together with the s-ui and cloudflared versions, and the
compact banner (`◈ filtersui v1.6.2`) is the last line of `show`,
`status` and the SAVE block. The full banner (`print_banner`) is a
funnel drawn with lines over a box whose width is computed from the
version, so it stays aligned when the version grows.

### Backup and restore progress, restore listing

`backup` and `restore` show a progress bar on a terminal: GNU tar
`--checkpoint` runs `tar-progress.sh` (shipped to `~/sui-vpn/` by
install) at each checkpoint, which draws
`backup: [##########----------] 50%` on one line with `\r`. The
total is the uncompressed size (`du -sb` for backup, `gzip -dc |
wc -c` for restore, file size as a fallback); the checkpoint
interval is sized for ~50 updates. The bar is off when stdout is
not a terminal, when `tar-progress.sh` is missing, or on non-GNU
tar — plain `tar` then runs, so nothing breaks. The tar operation
uses the dashed form (`-czf`/`-xzf`): with long options before it,
GNU tar only accepts the dashed form as the operation.

`restore` with no file lists the backups on this server
(`list_backups`: auto pre-change snapshots in `~/sui-vpn/backups/`
plus manual backups in the home directory, `ls -t`, newest first,
with kind, date and size) and restores the one picked by number; a
path still works for a backup copied in from outside, and with no
backups at all it says so and prints the usage. `backup` prints the
file's path, its size, and the `scp` command to download it
(`hostname -I` for the address, SFTP as the fallback).

### Server identity (the server code)

Every server has one short unique code: the first 8 hex characters of
its identity UUID (`SERVER_CODE` in state.env, shown by `show` and in
the SAVE block). The code is stamped into the KV namespace as
`server:code` next to `server:id` (the full UUID), so **everything on
Cloudflare for that server is tied to that code** — its Worker, its KV
namespace, its subscription links. The identity lives in three places
at once, so no single loss breaks it:

- `state.env` on the server (CLIENT_UUID, SERVER_CODE, WORKER_NAME,
  KV_TITLE, KV_NAMESPACE_ID);
- the panel DB (the clients' UUIDs — the first client *is* the
  identity — and the subURI setting, which carries the SUB_SECRET);
- the KV namespace itself (`server:id` + `server:code`).

A re-run reuses the stored names and namespace. When state.env has no
stored names, `deploy-worker` recognises the server by itself before
creating anything new: it reads the client UUIDs from the panel DB,
scans the account's KV namespaces for one whose `server:id` (or
`server:code`) matches, and adopts that Worker + KV — recovering the
worker name (the namespace title), the namespace id, the client UUID
and the SUB_SECRET (from the panel's subURI) — so the fixed address
never changes. A requested Worker name that is taken by *this*
server's own Worker is adopted the same way. And a namespace that
already belongs to *another* server is a hard stop, not a warning:
`deploy-worker` refuses to use it.

### Worker (`worker.js`, Cloudflare Workers, module format)
One fixed `https://sui-sub.<subdomain>.workers.dev` address, four jobs:

1. `GET /health` → `ok` (liveness probe).
2. `GET /sub/<secret>/<uuid-or-name>` → the base64 subscription from
   KV. If the request's user-agent contains `sing-box` or `sfa`, it
   instead returns a **full sing-box JSON profile** built by decoding
   that same link (tun + mixed inbounds, VLESS-WS outbound with
   TLS/uTLS-chrome, DNS + routing) — the official sing-box app refuses
   base64 remote profiles. Panel routing from KV `panel:subjson`
   merges in (bypass first; panel rules with an unknown outbound or
   an undefined rule-set are dropped). Without a `SUB_SECRET` variable
   set, the legacy `/sub/<id>` form also works.
3. `GET /geoip-ir.srs` → the Iran IP list for the profile's `geoip-ir`
   rule-set, served from this Worker instead of GitHub: it fetches the
   file from `raw.githubusercontent.com` once and keeps it in
   `caches.default` (fresh copy 24 h, long-lived stale copy 30 d). The
   profile points the rule-set at this URL and downloads it with the
   `direct-http` client (no proxy detour), so a client's sing-box
   startup no longer depends on GitHub being reachable at that moment
   or on the tunnel being up — the phone already reaches this
   workers.dev host directly (it fetches the subscription here). If
   GitHub is unreachable when the fresh copy expires, the stale copy
   is served; only with no copy at all does the client get a 502.
   The file is public data (Iran IP ranges), so this path needs no
   secret. (Before this, the phone downloaded it from GitHub through
   the VPN, so a server reboot or a GitHub 502 made sing-box refuse
   to start at all.)
4. Any other path → reverse-proxy to the panel: it fetches
   `https://<panel:host><path>` and rewrites `Origin`/`Referer` to the
   panel hostname, because s-ui's SameOrigin guard rejects POSTs whose
   Origin host differs from Host (this is what makes panel *login*
   work through the Worker).

The Worker never sees the VPS IP and holds no secrets except the
optional `SUB_SECRET` variable.

## Request flow (a client connecting)

1. The client resolves `<words>.trycloudflare.com` (from its
   subscription link) and opens TLS to the Cloudflare edge.
2. Inside that TLS: WebSocket to the tunnel → `cloudflared` on the VPS
   → `127.0.0.1:10087` → s-ui's VLESS inbound → internet, exiting
   from the VPS IP.
3. On tunnel restart, the hostname changes; `sync.py` writes the new
   one to KV within 60 s; the client's subscription URL is unchanged,
   so one subscription update in the app reconnects it.

## Why VLESS + WS (and not the alternatives)

| Option | Verdict |
|---|---|
| WireGuard / OpenVPN / Shadowsocks direct to VPS IP | Fail on filtered networks (IP-level block + DPI/UDP). |
| VLESS + XHTTP through the tunnel | Streams are cancelled by the Cloudflare edge (`stream canceled by remote`) — measured, not theoretical. |
| VLESS + WS through the tunnel | Works on all tested networks. |
| Hysteria2 | UDP/QUIC cannot pass a Cloudflare tunnel at all; only direct-to-IP, i.e. only on unfiltered networks. |
| Named tunnel + own domain | Works and is more stable (no rotation, no quick-tunnel limits) — the only reason this repo uses quick tunnels is to need *no* domain at all. |

## Data stored where

- VPS `~/sui-vpn/state.env` (600): WS path, first client UUID/name,
  panel user/pass, secret base path, `SUB_SECRET`, CF token, account
  ID, KV namespace ID, Worker URL.
- VPS `~/sui-vpn/db/s-ui.db`: users, inbounds, panel settings.
- Cloudflare KV `sui-sub`: `sub:<uuid>`, `sub:<name>` (base64 links),
  `panel:host`, `panel:subjson`, `server:id`. No passwords, no tokens.
- Cloudflare Worker: code + optional `SUB_SECRET` variable.
