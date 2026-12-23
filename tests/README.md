# Tests

Run the whole suite from the repo root — no network access, no root,
no systemd needed (the Cloudflare API and `systemctl`/`curl` are
stubbed):

```bash
python3 tests/test_sync.py    # sync: routing merge, masking, retry, run state
node tests/test_worker.mjs    # worker: panel-rule guards, profile, /health
bash tests/test_install.sh    # installer: health check, pre-change backup, path unit
bash tests/test_reconcile.sh  # existing DB ports, stale origin, reboot units
bash tests/test_preserve.sh   # subscription addresses never change silently
bash tests/test_updates.sh    # update policy: verified, rollback, change paths
bash tests/test_self_update.sh # exact-commit self-update, safe tar, rollback
python3 tests/test_watchdog.py # watchdog recovery, cooldown, calm healthy run
python3 tests/test_alerts.py
python3 tests/test_sui_setup.py
python3 tests/test_doctor.py   # doctor: fake VPS, no leaks, no writes, exit codes
bash -n install.sh            # installer syntax
```

What is covered:

- `test_sync.py` — panel routing merged from all three panel sources
  (`subJsonExt`, `subJson`, core `config`, including the s-ui 1.7.0
  routing tables) with no Iran gate; single-value
  priority; secrets masked in journal lines (no full UUID, no tunnel
  hostname); a failed KV write names the client by name; Cloudflare
  calls retried with backoff, 403/404 not retried; a client name with
  a space is percent-encoded in the KV PUT URL (the stored key keeps
  the space); one failing client does not block the others, and the
  old state is kept so the next run retries it; every run records
  `last_run` + `last_error`; `--dry-run` writes no state.
- `test_worker.mjs` — the built-in Iran bypass stays first; a valid
  panel block/direct rule applies; a rule naming an unknown outbound
  or an undefined rule-set is dropped; the panel rule-set merges in;
  `/health` answers `ok`; a plain user-agent still gets the base64 link;
  the profile's `geoip-ir` points at this worker (`/geoip-ir.srs`,
  `direct-http`, no GitHub URL left); `/geoip-ir.srs` is served from
  the cache without touching GitHub, fetched + stored on a miss, the
  stale copy is served when GitHub is down and the fresh copy expired,
  and a 502 is returned when GitHub is down and nothing is cached.
- `test_install.sh` — `run_checks` reports the worker `/sub`, the
  panel via its tunnel, and the last sync state (fresh / error /
  stale / none); `backup_before_change` snapshots DB + state +
  sync-state.json and keeps only the last 5; `write_units` writes the
  `sui-sync.path` unit watching both tunnel logs; the server code is
  the first 8 chars of the identity UUID; `find_own_namespace` finds
  this server's namespace by `server:id` (and falls back to
  `server:code`); `worker_own_namespace` adopts our own worker and
  refuses another server's; the namespace-owner guard allows ours
  and stops on another server's; the SUB_SECRET is recovered from
  the panel's subURI; both global links (`sui-vpn`, `filtersui`)
  point at install.sh and are removed together; `uninstall` and
  `change-subdomain` abort on N and apply on y; the menu runs a
  command by number, loops, rejects an invalid number, quits on q,
  and exits at once on EOF; the dispatch maps numbers and names to
  commands and opens the menu with no argument; the menu header
  prints the fixed panel address first, then the server code, and
  shows the banner; the menu labels are in English and it runs
  `restore` with no path (restore lists backups itself) and `version`
  by number 13; the dispatch maps 13/`version` to `version`;
  `update-sui` does no binary update when s-ui is already the latest version
  (or the same version after download), swaps in a newer version,
  and asks first on a major-version jump (aborts on N, swaps on y);
  the banner holds the funnel, the boxed name + version, and grows
  with a longer version; `version` prints all three versions;
  `tar-progress.sh` draws the bar at 0/50/100% and clamps; `backup`
  writes the file and prints its path, size and download command;
  `restore` lists on-server backups (auto + manual), restores the
  picked number or a given path, says so when there are none, and
  rejects an out-of-range number.

- `test_reconcile.sh` — the real s-ui schema wins over wrong/missing
  state ports, generated units equal the DB, a stale running origin is
  restarted alone, already-latest/panel-off and restore DB pre-validation, and an unparseable inbound stops clearly.
- `test_watchdog.py` — four requests and no gate/sync when healthy;
  local-down and outbound-down do not churn; repeated public failure
  restarts only the affected tunnel; cooldown, `panel-off`, bounded
  logs/cache, explicit 400/404/405 health, invalid ports, separate
  show/restart timeouts, and secret-free state.

- `test_doctor.py` — a whole fake VPS: a healthy one passes with every
  planted secret (state, DB, logs, sync state, command line) absent
  from the output; a run changes no file, WAL database included;
  warnings only exit 2 and name the crash-looping neighbour, failures
  dominate at 1; port drift, a stranger on a public listener, stale
  sync/watchdog, huge logs, missing tools, a missing install, and the
  capped neighbour scan. Rotation safety lives with its owners:
  `test_sync.py` (truncated logs keep the confirmed host and write no
  KV, a requested tunnel never reuses the dead one), `test_watchdog.py`
  (real truncated logs, cache, no restart), `test_install.sh` (cache
  timestamped cache divergence/unit-start/log-only waits, legacy
  caches, logrotate config/mode and uninstall, RAM/swap caps on the
  oneshots only, partial-upgrade guard, menu/dispatch 18). Doctor also
  covers listener PID identity, WAL-without-shm, malformed inputs,
  boot grace, masked panel tunnel, and streamed/SQL caps.

Add a test before changing the behaviour it covers.

- `test_alerts.py` — Telegram stub, delivery failure,
  secret-free status, Worker metadata/cron commands. Worker and watchdog
  suites cover external thresholds/KV writes and server transitions.

- `test_preserve.sh` — the real `deploy_worker` against a stubbed
  Cloudflare: stored, alerts-on/off, no-secret, adopted and legacy
  installs keep the same Worker, KV namespace, secret, URL and panel
  subURI; subdomain/KV outages fail closed instead of registering or
  duplicating; failed self-recognition persists no fallback names;
  lost `state.env` reuses the DB identity; a DB-less backup is refused
  over an existing panel.

- `test_updates.sh` — verified cloudflared update (running tunnels
  only, panel-off respected, hostname synced, state byte-identical),
  already-latest no-op, failed checks keep the working install,
  unhealthy tunnel rollback, no silent downgrade, and the update
  check wired into maintenance changes only. `test_worker.mjs` also
  covers the leak guards: sniff/DNS hijack order, IPv4-only, global
  panel leaks dropped, named rules kept, unsafe panel DNS refused.

- `test_self_update.sh` — local GitHub/Cloudflare/tar stubs and real
  installer subprocesses: successful exact-SHA update with panel-off and
  state preserved and no traffic restart, `--check`, equal/downgrade/
  declined, rate limit, bad SHA, corrupt/symlink/traversal/device/
  duplicate/wrong-top/bomb tar, bad syntax/JSON/manifests/contract,
  activating oneshot drain, stray clone, pins, journal recovery after a
  kill and a TERM, failed timer resume, the shared maintenance lock,
  declared future and dropped files, masked units, stored-identity
  Worker deploy/failure/rollback with argv and output redaction,
  already-latest and stopped-panel binaries, menu exec, and no timer.
