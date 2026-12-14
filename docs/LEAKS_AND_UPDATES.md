# Leak reduction and update policy

Design and audit notes for filtersui 1.4.0 (2026-12-12). The signals
below are the ones a browser-side checker such as IPFighter reports:
public IP and its reputation/blacklists, location, ISP/ASN,
residential-versus-datacenter and proxy detection, DNS, WebRTC, and
browser/OS/timezone/language. No user address, configuration or secret
was sent to any checker to produce this design, and no live score is
claimed: a score can only be read on the user's own device, with the
user's own browser, after a test install.

## What a configuration can and cannot change

| Signal | Controllable here? | Honest position |
|---|---|---|
| Public IPv4 | Partly | Proxied traffic exits from the VPS IPv4. That is the design; the tunnel hides the VPS from the access network, it does not change the exit. Iran-direct and private traffic deliberately show the local address to those destinations. |
| IP score, reputation, blacklists | No | A property of the VPS address and its history. No VLESS, DNS or routing setting cleans a listed address; only the provider, a delisting request, or a different address can. |
| Location, ISP/ASN | No | Geolocation and ASN databases describe the VPS. Routing cannot rewrite them. |
| Residential vs datacenter, proxy detection | No | A VPS is a datacenter address. Nothing in this repo makes it residential, and no such claim is made. A checker may still flag "proxy/datacenter" with every leak below fixed. |
| DNS | Yes, for sing-box JSON | Foreign names resolve by DoH through the proxy; see below. Base64 links carry no DNS at all. |
| WebRTC / STUN / UDP | Mostly, for sing-box JSON | UDP is captured by the TUN and carried through VLESS (XUDP over the WebSocket), so a STUN server sees the VPS, not the phone — if the app and OS really put the traffic in the VPN. Browser policy and per-app VPN exclusions stay outside the profile, and a browser may still expose local/TUN candidates (often mDNS-masked) to a page — a profile cannot rewrite WebRTC candidate gathering. |
| IPv6 | Yes, by not offering it | IPv4-only on purpose; see below. |
| QUIC / HTTP/3 | Yes | Captured and proxied, not blocked; see below. |
| SNI / Host | No real choice | SNI and the WebSocket `Host` must name the real quick-tunnel hostname or Cloudflare cannot route the connection. A borrowed or fake SNI would break the tunnel, so none is used. Destination SNI inside the tunnel is encrypted by the outer TLS. |
| Browser, OS, timezone, language | No | These come from the device and browser. A VPN profile cannot and should not rewrite them; a timezone/language mismatch with the VPS country will still be visible to any checker. |
| Cookies, accounts, fingerprint | No | Outside any network configuration. |

## Actual leaks and weaknesses found in 1.3.0

Evidence is from the code, not from a live device:

1. **No `sniff` before the DNS hijack or the domain bypass**
   (`worker.js` profile). The rule was `{protocol: "dns", action:
   "hijack-dns"}` with nothing sniffing the protocol first, and no
   port-53 catch. sing-box's own client examples sniff first and
   hijack `protocol: dns` **or** port 53. Without that, plaintext DNS
   to a hard-coded resolver can miss the hijack: to an Iranian
   resolver it then matched `geoip-ir` and went **direct, in
   plaintext**; to a foreign one it was proxied but bypassed the DoH
   policy. The same gap made the `site-ir` domain bypass unreliable
   for TUN traffic (an IP destination, no sniffed SNI/Host, no DNS
   reverse mapping), so Iranian sites could take the slow proxy path.
2. **Panel DNS replaced the Worker's DNS wholesale**
   (`applyPanelRoutes`). Any typed panel DNS was accepted: a server
   with no detour or a direct detour, a local `final`, a catch-all
   rule to the local resolver, or `client_subnet` (ECS) all became
   every client's DNS. The core `config` DNS of a stock panel is
   server-side DNS and was never meant to be a phone's resolver
   policy. Worse, `default_domain_resolver` fell back to the *last*
   panel server, which can be the proxied one — a bootstrap loop for
   resolving the tunnel hostname itself.
3. **A panel `final: "direct"` was honoured**, and so were catch-all
   or network-only direct rules (`{outbound: "direct"}`,
   `{network: "udp", outbound: "direct"}`, an inverted Iran rule, a
   `0.0.0.0/0` direct rule) and `bypass`/`resolve` actions. One stock
   template line could send everything, or all UDP/WebRTC, outside
   the VPN while the profile still looked like a VPN profile.
4. **`dns.final` was `local`.** A catch-all rule to the remote server
   shadowed it, so it was probably unreachable — but a leak policy
   must not depend on rule shadowing. The default is now the remote
   server, stated once.
5. **IPv6 was implicit.** The TUN had only an IPv4 address (good) but
   DNS had no strategy, so AAAA answers could be handed to apps for a
   family the tunnel does not carry: at best a stall, and on a client
   or OS that lets an unrouted family fall through, a leak.
6. **Base64 clients were easy to over-claim.** A `vless://` link
   carries a server, a UUID, TLS and a WebSocket path. It cannot
   carry DNS servers, routing, TUN addresses or a UDP policy, so
   v2rayNG/Hiddify leak behaviour is whatever the app is set to. This
   was documented for routing, not for leaks.

Not found, and not "fixed" for show: the built-in remote DNS already
used DoH (`1.1.1.1`) with the real proxy detour; `strict_route` and
`auto_route` were already on; UDP was not disabled on the outbound
(sing-box VLESS uses XUDP by default); SNI/Host already named the
tunnel host; the subscription secret, Worker and KV preservation
fixes of 1.3.0 are untouched.

## The sing-box profile now

Rule order: `sniff`, hijack DNS (`protocol: dns` or port 53),
multicast reject, Iran bypass (`site-ir` + `geoip-ir`, direct),
private addresses direct, guarded panel rules, final = the proxy.
DNS: `site-ir` names to the local resolver, everything else to DoH
`1.1.1.1` through the proxy, `final` remote, `strategy: ipv4_only`,
`reverse_mapping: true` so a connection that cannot be sniffed can
still match a domain rule. `default_domain_resolver` stays the local
resolver, because it exists to resolve the tunnel hostname and the
direct rule-set host before any proxy exists — that bootstrap lookup
are the deliberate local queries, and they name the tunnel/Worker
(or an explicitly direct rule-set) host, not the user's destinations.

Decisions, with the speed side stated:

- **Sniffing, no fake-IP.** Sniffing reads the first packet/ClientHello
  a client already sends; throughput is unchanged, Iranian sites are
  recognised by name and go direct more often (faster), and DNS is
  really hijacked. The known cost is sing-box's sniff timeout on a
  connection where the server speaks first and the client stays
  silent. Fake-IP was rejected: it can save a DNS round trip, but it
  breaks IP-based Iran matching unless DNS responses are evaluated
  rule by rule, and apps that expect real addresses misbehave. That
  is a quality risk for a small gain, so real addresses stay.
- **Iran stays direct, including its DNS.** `.ir` and the listed
  Iranian services resolve locally and connect directly. The local
  network therefore sees those names and addresses — it would see the
  direct connection anyway — and in exchange Iranian sites keep local
  latency and correct local answers. A checker on a foreign site does
  not see this resolver. Removing the bypass would be the only way to
  hide Iranian traffic too, and it would make Iranian sites slow or
  broken; that trade is not made silently.
- **IPv4-only, explicitly.** This installer never proves the VPS has
  IPv6 egress. Adding a TUN IPv6 address plus AAAA answers would send
  apps down a family that may die at the server — stalls and broken
  apps, the opposite of the speed requirement. Instead the TUN keeps
  only IPv4, `strict_route` stays on, and DNS is `ipv4_only`, so apps
  are not handed AAAA results at all. On Android a family with no VPN
  address, route or DNS server is blocked rather than passed to the
  underlying network, and on Linux `strict_route` makes an unsupported
  network unreachable. IPv6-only destinations remain unreachable, as
  they effectively already were. Revisit only with a proven IPv6 VPS
  and a live test.
- **UDP, QUIC and STUN are proxied, not blocked.** Blocking UDP/443
  is a common template line, but here the traffic is already captured:
  QUIC inside the tunnel leaks no local address, and rejecting it
  forces every HTTP/3 site through a fallback and breaks UDP-only
  apps. Rejecting STUN likewise buys nothing once UDP is in the TUN —
  the STUN server sees the VPS — and can break calls that would have
  worked. The honest cost of keeping them is that UDP rides a reliable
  WebSocket/TCP path, so loss recovery is not native UDP quality.
  That was already true; nothing here makes it worse, and a blanket
  block is not dressed up as a speed improvement.
- **Panel routing is guarded, not removed.** Explicit panel rules for
  named domains, rule-sets and address ranges still apply, including
  explicit direct rules — an operator who routes a named service
  direct gets exactly that, leak included. What no longer applies is
  a *global* leak: `final: "direct"`, direct rules with no provably
  narrow destination (catch-all, network/port/protocol-only, broad
  prefixes such as two `/1`s, `.com`, regexes, a catch-all inline
  rule-set, inverted), destination-less rejects that would block all
  UDP/QUIC/STUN, and any action but route/reject/plain sniff
  (`bypass`, `resolve`, `route-options`, a redundant hijack, unknown).
  A remote rule-set is the operator's explicit list — the Worker does
  not fetch and inspect it per profile — but local DNS trusts only the
  built-in Iran set and the known Worker-served `category-ir` file,
  never a set merely tagged `geosite-ir`. Panel DNS is accepted only when it
  is provably leak-safe — every non-local server detours through the
  proxy, the final server is proxied, a local server is referenced
  only by Iran-constrained rules, no fake-IP, no `client_subnet` —
  and is then normalised (`ipv4_only`, reverse mapping, a local
  bootstrap resolver). Anything else keeps the built-in DNS instead
  of breaking or leaking. An explicit direct rule-set download stays
  direct: it shows a CDN the client address at startup, not the
  user's destinations, and forcing it through the tunnel would make
  client startup depend on the tunnel being up.
- **No heavy additions.** No new rule-sets, no per-request work in the
  Worker, no extra downloads at client startup. The panel path is
  untouched, so panel speed does not change.

## Base64 clients (v2rayNG, Hiddify, …)

The link cannot carry any of the above, so set it in the app:

- DNS: a remote/encrypted resolver through the proxy (for example
  DoH `1.1.1.1`), never the system/ISP resolver for proxied traffic;
  local DNS only for bypassed Iranian domains if the app can split it.
- IPv6: off / IPv4-only, matching the server.
- Sniffing on, UDP on (UDP through the proxy, not direct), and no
  "allow insecure" or direct-UDP option.
- Routing: Iran bypass in the app if wanted; everything else proxy,
  with no direct catch-all.
- Android: no per-app VPN exclusion for the browser you test with,
  and consider the system's "block connections without VPN" if a
  kill switch is wanted — a profile cannot set that.

Only the official sing-box app (SFA) receives the JSON profile this
repo controls end to end.

## Update policy (in the repository, not just practice)

Every maintenance change checks s-ui and cloudflared and updates them
when it is safe to do so. This is code in `install.sh`
(`check_and_update_binaries`), not a habit a future editor must
remember.

Commands that check: `install` (fresh installs fetch the newest
verified binaries directly; a re-run checks the existing ones),
`update-sui` (the name is kept for compatibility; it now checks
cloudflared too), `deploy-worker`, `change-subdomain`, `restore`
(a backup can carry old binaries), `panel-on`, `alerts-setup` and
`alerts-off`, a manual `sync-now` (not `--dry-run`), and manual
`update-filtersui` (not `--check`). Read-only
commands (`show`, `status`, `version`, `backup`, `alerts-test`,
`alerts-status`, and `doctor` — a manual, offline diagnosis that must
not download or restart anything while it inspects), the 60-second sync
timer, `panel-off` and
`uninstall` do not: a health check must
not restart tunnels, a timer must not upgrade a server unattended,
turning the panel off must be immediate, and uninstalling must not
download anything.

Rules for both binaries:

- **Check first, download only a real upgrade.** Installed and latest
  versions are compared numerically; already-latest and
  installed-newer download nothing and restart nothing for the update
  itself (a tunnel proven to be running on a stale reconciled port is
  still repaired, as before). An explicit
  `SUI_VERSION=` / `CFD_VERSION=` pin is the operator's choice and is
  respected, including a deliberate downgrade.
- **A failed check never breaks a working install.** On every path
  except an explicit `update-sui`, an unreachable GitHub, a failed
  download, a missing checksum or a failed snapshot skips that update
  with a warning and the command continues with the binary that was
  working. `update-sui` itself still fails loudly, because updating
  is what it was asked to do.
- **No address changes.** Updates touch binaries and services only:
  never the subscription secret, Worker name, KV namespace, users,
  subscription path or panel path. A cloudflared restart does rotate
  the quick-tunnel hostname behind the fixed address, exactly as a
  reboot does; the new hostname is waited for and synced to KV, and
  clients pick it up on their next subscription update.
- **s-ui:** DB + state snapshot first, the downloaded binary must run
  and report the expected version, a timestamped copy of the old
  binary is kept, the panel must answer after the restart or the old
  binary is put back. Confirmation is asked only for a major-version
  jump (a new major can migrate or reset the panel database); an incidental check with no
  terminal to ask on skips a major jump (or an unreadable installed
  version) before any download, never assuming a yes; explicit
  `update-sui` may be piped one. Rollback replaces a binary by rename,
  never by copying over a running executable.
- **cloudflared:** no longer frozen at a pin. The latest GitHub
  release is read from the GitHub API, and the `cloudflared-linux-amd64`
  asset is accepted only with a verified SHA-256 — the API's asset
  `digest`, or the exact checksum line in the release notes. The old
  code looked for a `.sha256` sidecar and merely warned when it was
  absent, which could mean no verification at all; now an unverified
  download is deleted and the working binary stays. The new binary
  must run and report the expected version, the old one is kept, only
  tunnels that were running are restarted (a deliberately stopped or
  panel-off tunnel stays down), each restarted tunnel must produce a
  changed hostname and answer like its origin, and any failure puts
  the old binary back, restarts only the tunnels that attempt actually
  touched and syncs again. The public answer gets a 300-second
  wall-clock deadline (probes at most 8s, 5s apart, the last clipped
  to the deadline), not an attempt count: a live test showed a fresh
  quick-tunnel hostname answering 000 for minutes while DNS and the
  edge propagated, which a fast-failing attempt count burned through
  in about half a minute before rolling a healthy binary back. A
  "registered tunnel connection" log line never passes the update; it
  proves cloudflared reached the edge, not that the public hostname
  resolves or the origin answers. Only manual maintenance waits this
  long; no timer calls it, and plain status checks stay instant and
  honest about a 000 that may still be propagating. The panel is probed
  at its secret-path login (200); the VPN root code is origin-compatible,
  not a fingerprint proof. The watchdog timer is paused and drained for
  the attempt so it cannot restart the tunnel inside the wait. Worst
  case a manual update with two slow tunnels and a rollback can spend
  roughly twenty minutes in these bounded waits, and in a self-update
  KV can hold the old hostname until the controlled sync; a healthy
  fast tunnel waits for none of it.
  `--no-autoupdate` stays in the units: cloudflared must not replace
  itself outside this verified, rollback-capable path.
- **Cloudflare Worker:** reviewed 2026-12-12. `compatibility_date`
  stays `2025-01-01` deliberately. The Worker uses only standard
  runtime APIs (`fetch`, Cache API, KV, `AbortSignal.timeout`,
  `Intl`); a 2026 date would switch on Node.js compatibility and the
  new module registry by default, which this code does not use, for
  no benefit and some risk. The Cloudflare v4 API endpoints used
  (scripts, KV, schedules, subdomain) are current. Bump the date only
  when a needed API requires it, and test the Worker when you do.
  Worker code itself is redeployed by `install`, `deploy-worker`, the
  alerts commands, and a self-update only when `worker.js` changed,
  not silently by every command.

## What still needs a live test

Local tests prove the generated profile and the update logic against
stubs. They cannot prove a phone, a browser or a VPS. Before a main
server sees this: run it on the test server, update the existing
subscription in the sing-box app (the address must be unchanged),
confirm real upload/download traffic, an Iranian site direct and
fast, a foreign site proxied, a call/WebRTC and an HTTP/3 site still
working, panel speed normal, and only then open a checker on that
device and read the DNS/WebRTC/IPv6 lines. Expect the datacenter,
ASN, timezone and language lines to remain exactly what they are.

## Filtersui self-update

`update-filtersui` is manual only and runs only from the installed
`~/sui-vpn/install.sh`, never a stray clone. There are no dependable tags
or releases yet, so main is the practical published line, but it is never
installed as a floating branch: the fixed official GitHub API resolves
one 40-character commit, codeload is asked for exactly that SHA, no
redirect is followed, and a strictly higher `FILTERSUI_VERSION` is
required (numeric, so 1.06.0 is 1.6.0). Equal-version commits are
deliberately not installed, so maintainers must bump the version for
anything operators should receive; downgrades are refused, as are
`SUI_VERSION`/`CFD_VERSION` pins here, so a self-update can never silently
downgrade a binary. An explicit `y` is required: in SSH the operator
types it, and a root pipe saying `y` is the operator's own automation.
It is not human-only confirmation and no timer can start it.

The archive is untrusted until validated: HTTPS, bounded time and bytes,
a decompression byte cap and deadline before the tar parser, exact commit
top directory, regular files/directories only, no links, devices,
traversal or duplicates, both manifests below, the exact v1 marker,
apply function and dispatch lines (not substrings a comment could
satisfy), and shell/Python/JSON (and JavaScript when node is present)
syntax, all before downloaded code runs or the operator is asked. Disk
room is estimated conservatively from the database, both binaries, the
bundle caps and the unit filesystem. GitHub being down or rate-limited, a
bad archive, a full disk or a declined prompt changes nothing. The trust
is GitHub over TLS plus this validation; there is no independent
signature, and a compromised repo or GitHub account is not defended
against.

Contract v1 is declarative. `filtersui-runtime-files.txt` names every
top-level runtime file, with state and secret names denied;
`filtersui-external-paths.txt` names every external path apply may touch
as abstract kinds: `sui-*` units, oneshots, timers, paths and drop-ins,
our logrotate config, and the two global links. The old code snapshots
the union of the old and new declarations before new code runs, with
exact type (regular, symlink or absent; a directory refuses the update),
unit file state and active state. A dropped runtime file or external path
is removed on success and restored on rollback; a new unit is stopped,
disabled and removed on rollback; a masked symlink stays masked. This is
a repository contract, not a sandbox: apply runs as root and must simply
never write an undeclared external path, must keep runtime Python
import-safe, and must keep KV readable by the previous Worker and sync
for one version, bumping the sync digest when a format changes so the
controlled sync really writes it.

Every mutating command shares one maintenance lock beside the install
(install, deploy-worker, change-subdomain, update-sui, panel-on/off,
restore, uninstall, alerts-setup/off, non-dry sync-now and the update);
`--check` takes it shared, so it is refused while an update runs, and an
idle menu holds nothing. After confirmation the old code snapshots
DB/state/alerts (SQLite online backup, WAL included) and the declared
code and external paths, writes a small secret-free journal, pauses only
our declared timers/path and drains oneshots by `ActiveState` and job for
up to 270 seconds (a running oneshot is `activating`), then runs the new
bundle's internal `__upgrade-apply-v1`, bound to the journal by a
one-time token whose hash alone is stored. A signal, a lost SSH session
or a power cut is recovered from the journal by the trap or the next run,
which rolls back or finishes an applied update's timer resume and then
stops clearly; the journal is cleared only after a verified resume.

Apply imports the new runtime Python under a deadline, ships manifest
files atomically, reconciles DB ports and units with hard errors (atomic
units, logrotate and daemon-reload included), validates the generated
units in the small, and runs the binary policy above. Implicit syncs are
deferred until after a changed Worker, then one controlled sync runs if
needed and possible. The Worker path is dedicated and non-interactive:
stored token, account, Worker name, KV title and id and Worker URL only,
incompatible env overrides refused, the stored namespace verified, then
that one Worker's code and its existing alert cron; no prompt, KV
creation, subdomain or route change, identity recovery, state or panel
subURI write. Incomplete stored identity is named before confirmation:
the code may update without the Worker, with the live Worker loudly still
old, under the one-version KV contract. A status file records whether a
Worker was really deployed and whether a sync really wrote KV, so
rollback redeploys the previous Worker and re-syncs with the restored
code only in those cases, keeping the journal when either half cannot
finish yet. A stopped panel gets a verified s-ui binary without being
started or live-health-checked; an active but disabled tunnel is not
enabled; panel-off, alerts, users and every address are preserved.
Failure restores every declared item it can and reports the rest; it does
not blindly restore a live DB or state, and binaries keep their own
verified rollback. After a menu update the menu execs the new code rather
than continuing on the old. Nothing is added to a timer, Worker request,
client config or traffic path. Installs before 1.6.0 have no such command
and need one last manual bundle.
