#!/usr/bin/env python3
"""Manual, read-only, offline diagnosis for filtersui (``filtersui doctor``).

This script exists for the moment a small VPS feels wrong and the
operator wants one screen of evidence before touching anything. It is
deliberately *not* part of the running system:

* nothing runs it on a timer, and it is in no sync, watchdog, Worker or
  traffic path, so it cannot slow a subscription, a panel page or a
  client connection;
* it makes no network connection at all -- no tunnel probe, no
  Cloudflare call, no version check against GitHub (``status`` is the
  end-to-end network check; this is the local machine check);
* it writes nothing: no restart, no sync, no update, no download, no
  state file, no cache. The s-ui database is opened with SQLite's
  ``mode=ro`` URI plus ``PRAGMA query_only`` and only the port columns
  are queried. ``immutable=1`` is deliberately not used: it could miss
  committed WAL data. A ``mode=ro`` WAL connection can create a
  ``-shm`` file where none exists, so if a WAL is present without its
  ``-shm`` the database read is skipped with a warning instead of
  writing anything; where the running panel already has one, SQLite's
  own read mark in that shared-memory index is locking bookkeeping,
  not install state. The tests prove the database and WAL bytes and
  mtimes, and the rest of the install tree, are unchanged and no file
  appears in the shapes they build; the two version binaries are the
  same ones the installer runs, with the install directory as cwd and
  a minimal environment, bounded like every other command;
* every subprocess has a timeout of at most five seconds, every file
  read is size-bounded, and the neighbour scan (other services and
  processes on a shared VPS) is capped, so a sick machine cannot make
  the diagnosis itself hang or balloon.

Output is safe to paste into a chat: statuses, counts, versions,
resource numbers, port numbers, and process or unit *names* only.
Never a secret, the secret panel path, a subscription or tunnel
address or hostname (unit and process names are shown, deliberately:
naming the neighbour is the point), a UUID, a non-loopback IP, a client,
a token, a file path, or a command line. ``state.env`` is parsed for
its three port keys and nothing else is even looked at; a running
cloudflared is inspected for its ``127.0.0.1`` origin port only; a
recorded sync error is reported as present or absent, never quoted.

Exit contract: 0 = every check passed, 2 = warnings only, 1 = at
least one failure (a failure dominates). A missing or incomplete
install produces clear FAIL lines, never a traceback.

Thresholds are tuned for the roughly 1 GB VPS this project targets and
are constants below, with the reasoning next to them. Stdlib only.
"""

import json
import math
import os
import re
import selectors
import shutil
import sqlite3
import stat
import subprocess
import sys
import time
import urllib.parse

DIR = os.path.dirname(os.path.abspath(__file__))

SUBPROCESS_TIMEOUT = 5          # seconds, every external command
MAX_COMMAND_OUTPUT = 256 * 1024
MAX_STATE_BYTES = 64 * 1024     # state.env / unit files / proc files
MAX_SYNC_STATE_BYTES = 4 * 1024 * 1024  # sync-state.json carries routes
MAX_NEIGHBOUR_UNITS = 200       # one bounded systemctl show for all
MAX_PROCESSES = 4096            # /proc status files examined
MAX_INBOUNDS = 200
MAX_DB_VALUE_BYTES = 1024 * 1024  # per DB JSON/text value, checked in SQL

# Memory, for a ~1 GB VPS. A healthy busy one still shows a few hundred
# MB available; under 150 MB the next neighbour spike can OOM something,
# and under 80 MB it very likely already is.
MEM_AVAILABLE_WARN_MB = 150
MEM_AVAILABLE_FAIL_MB = 80
# Swap alone being well used is normal on a tiny VPS, so a failure needs
# both signals: almost no swap left *and* little RAM available.
SWAP_USED_WARN_PERCENT = 90
SWAP_FREE_FAIL_MB = 32
# PSI (pressure stall information), avg60: "some" is at least one task
# stalled on memory, "full" is every task stalled. A few percent of
# "full" over a minute is a machine that is visibly freezing.
PSI_SOME_WARN = 20.0
PSI_FULL_WARN = 5.0
PSI_FULL_FAIL = 20.0
DISK_USED_WARN_PERCENT = 85
DISK_USED_FAIL_PERCENT = 95
DISK_FREE_FAIL_MB = 500
# Tunnel logs rotate at 5 MB when logrotate runs (daily), so a log a
# little over that is unremarkable; twice that means rotation is absent
# or a tunnel is spamming, and 100 MB on a small disk is a failure.
LOG_WARN_MB = 10
LOG_FAIL_MB = 100
# Sync runs every 60 s (180 s timeout), the watchdog every 2 minutes
# (240 s timeout). Ten minutes without a finished run is worth a look;
# half an hour is broken. These match the watchdog's own stale alert.
STALE_WARN_SECONDS = 600
STALE_FAIL_SECONDS = 1800
BOOT_GRACE_SECONDS = 600  # timers start at 45s/3min; no staleness FAIL yet
# systemd's NRestarts counts restarts since the unit was loaded, not a
# rate, so it can only ever warn: 20 restarts of anything on a small
# VPS is a crash loop worth naming, however long the machine has been up.
RESTARTS_WARN = 20
# One process resident in over a third of a tiny VPS's RAM is the
# classic neighbour that takes the whole machine down with it. RSS
# counts shared pages, so this warns, never fails.
PROCESS_RSS_WARN_PERCENT = 35

PASS, WARN, FAIL = "PASS", "WARN", "FAIL"
_RANK = {PASS: 0, WARN: 1, FAIL: 2}

OWN_UNITS = (
    "sui-panel.service", "sui-tunnel.service", "sui-panel-tunnel.service",
    "sui-sync.service", "sui-sync.timer", "sui-sync.path",
    "sui-watchdog.service", "sui-watchdog.timer",
)
_SHOW_PROPERTIES = (
    "Id", "LoadState", "ActiveState", "SubState", "UnitFileState",
    "MainPID", "Result", "NRestarts", "ExecMainExitTimestampMonotonic",
    "LastTriggerUSecMonotonic",
)
# v1.6.11 must yield 1.6.11, not 6.11: the v is a word character, so
# a plain \b before the digits never matches there.
_VERSION_RE = re.compile(r"(?<![0-9A-Za-z.])v?([0-9]+\.[0-9]+(?:\.[0-9]+)?)\b")
_UNIT_NAME_RE = re.compile(r"[A-Za-z0-9_.@:\\-]{1,128}\.service")
_RESULT_RE = re.compile(r"[a-z-]{1,30}")
_ORIGIN_RE = re.compile(rb"http://127\.0\.0\.1:([0-9]{1,5})\b")


def _worst(*statuses):
    return max(statuses, key=lambda s: _RANK[s]) if statuses else PASS


def _safe_name(value, fallback="unknown"):
    """A process name safe to print: printable, short, nothing else."""
    name = re.sub(r"[^A-Za-z0-9_.+\- ]", "", str(value or "")).strip()
    return name[:32] or fallback


def _read_bounded(path, limit):
    """At most `limit` bytes of a regular file, or None.

    O_NONBLOCK plus an S_ISREG check: a FIFO or device planted where a
    state file belongs must not hang the diagnosis (/proc files are
    regular, so they still read).
    """
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        with os.fdopen(fd, "rb") as handle:
            fd = None
            return handle.read(limit)
    except OSError:
        return None
    finally:
        if fd is not None:
            os.close(fd)


def _port(value):
    """A valid TCP port as int, or None. Booleans are not ports."""
    if isinstance(value, bool):
        return None
    if isinstance(value, (bytes, bytearray)):
        try:
            value = bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    text = str(value).strip() if value is not None else ""
    if not re.fullmatch(r"[0-9]{1,5}", text):
        return None
    port = int(text)
    return port if 1 <= port <= 65535 else None


def _age(seconds):
    seconds = max(0, int(seconds))
    if seconds < 3600:
        return f"{seconds}s ago"
    return f"{seconds / 3600:.1f}h ago"


def default_runner(argv, timeout=SUBPROCESS_TIMEOUT, cwd=None, env=None):
    """(return code, bounded stdout text) or None when the command is
    missing, times out, or cannot run. Stderr is never captured, so a
    tool complaining with a path or an address cannot leak it here.

    Output is streamed and capped while it arrives -- excess is
    discarded, never collected first -- so a command printing without
    bound cannot balloon this process before the timeout.
    """
    deadline = time.monotonic() + min(timeout, SUBPROCESS_TIMEOUT)
    try:
        process = subprocess.Popen(
            list(argv), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            cwd=cwd, env=env)
    except (OSError, ValueError):
        return None
    chunks, kept = [], 0
    selector = selectors.DefaultSelector()
    try:
        os.set_blocking(process.stdout.fileno(), False)
        selector.register(process.stdout, selectors.EVENT_READ)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                process.kill()
                process.wait()
                return None
            if not selector.select(remaining):
                continue
            chunk = os.read(process.stdout.fileno(), 65536)
            if not chunk:
                break
            if kept < MAX_COMMAND_OUTPUT:
                chunks.append(chunk[:MAX_COMMAND_OUTPUT - kept])
                kept += len(chunks[-1])
            # else: discard and keep draining to EOF or the deadline
        try:
            code = process.wait(timeout=max(0.0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            return None
    except OSError:
        process.kill()
        process.wait()
        return None
    finally:
        selector.close()
        process.stdout.close()
    return code, b"".join(chunks).decode(errors="replace")


def parse_show(text):
    """``systemctl show`` output for many units -> {unit id: {key: value}}.

    Blocks are separated by a blank line and properties a unit type does
    not have are simply absent, which callers must tolerate.
    """
    units = {}
    for block in re.split(r"\n\s*\n", text or ""):
        props = {}
        for line in block.splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                props[key.strip()] = value.strip()
        if props.get("Id"):
            units[props["Id"]] = props
    return units


class Doctor:
    """One diagnosis run. Every dependency is injectable so the tests
    can build a whole fake VPS -- install dir, /proc, units, command
    output -- without root, systemd, or a network."""

    def __init__(self, install_dir=None, proc_root="/proc",
                 systemd_dir="/etc/systemd/system",
                 logrotate_file="/etc/logrotate.d/sui-vpn",
                 runner=default_runner, now=None,
                 disk_usage=shutil.disk_usage, which=shutil.which,
                 monotonic_fn=None):
        self.dir = install_dir or DIR
        self.proc = proc_root
        self.systemd_dir = systemd_dir
        self.logrotate_file = logrotate_file
        self.runner = runner
        self.now = time.time() if now is None else now
        self.disk_usage = disk_usage
        self.which = which
        self.monotonic_fn = monotonic_fn or (
            lambda: time.clock_gettime(time.CLOCK_MONOTONIC))
        self.checks = []
        self.units = None       # own units, loaded once
        self.meminfo = None

    def add(self, status, name, detail):
        self.checks.append((status, name, detail))

    # ---- local facts, each read at most once -------------------------

    def _meminfo(self):
        if self.meminfo is None:
            self.meminfo = {}
            raw = _read_bounded(os.path.join(self.proc, "meminfo"),
                                MAX_STATE_BYTES)
            for line in (raw or b"").decode(errors="replace").splitlines():
                match = re.match(r"(\w+):\s+([0-9]+)\s*kB", line)
                if match:
                    self.meminfo[match.group(1)] = int(match.group(2)) // 1024
        return self.meminfo

    def _uptime(self):
        # CLOCK_MONOTONIC is the very clock systemd stamps its monotonic
        # timestamps from; /proc/uptime is a different (boot) accounting.
        try:
            value = float(self.monotonic_fn())
        except Exception:
            return None
        return value if math.isfinite(value) and value >= 0 else None

    def _own_units(self):
        if self.units is None:
            argv = ["systemctl", "show", "--no-pager"]
            for prop in _SHOW_PROPERTIES:
                argv += ["-p", prop]
            result = self.runner(argv + ["--"] + list(OWN_UNITS))
            self.units = parse_show(result[1]) if result else {}
        return self.units

    def _state_ports(self):
        """Only the three port keys of state.env; no other value is read
        into a variable, let alone printed."""
        raw = _read_bounded(os.path.join(self.dir, "state.env"),
                            MAX_STATE_BYTES)
        if raw is None:
            return None
        ports = {}
        for key, label in (("PANEL_PORT", "panel"), ("SUB_PORT", "sub"),
                           ("IN_PORT", "inbound")):
            match = re.search(rf"(?m)^{key}=['\"]?([0-9]{{1,5}})['\"]?\s*$",
                              raw.decode(errors="replace"))
            ports[label] = _port(match.group(1)) if match else None
        return ports

    def _db_ports(self):
        """Panel/subscription/inbound ports from the s-ui DB, read-only.

        Only the two port settings and the inbound port fields are
        queried -- never the secret path, clients, or credentials.
        Value sizes are capped in SQL before anything is read or parsed.
        Returns (ports, error label or None, error status, warnings);
        an exception's text is never returned, because it could carry
        a path. A WAL without its -shm is skipped with a warning:
        mode=ro could create the -shm, and doctor writes nothing.
        """
        path = os.path.join(self.dir, "db", "s-ui.db")
        if not os.path.isfile(path):
            return {}, "database missing", FAIL, []
        if os.path.exists(path + "-wal") and not os.path.exists(path + "-shm"):
            return {}, ("database skipped: WAL without -shm "
                        "(reading it could create one)"), WARN, []
        uri = "file:" + urllib.parse.quote(path) + "?mode=ro"
        ports = {"panel": None, "sub": None, "inbound": None}
        warnings = []
        try:
            con = sqlite3.connect(uri, uri=True, timeout=2)
            try:
                con.execute("PRAGMA query_only=ON")
                tables = {row[0] for row in con.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' "
                    "AND name IN ('settings','inbounds')")}
                if "settings" in tables:
                    for key, value, size in con.execute(
                            "SELECT key, CASE WHEN "
                            "length(CAST(value AS BLOB)) <= ? THEN value END, "
                            "length(CAST(value AS BLOB)) FROM settings "
                            "WHERE key IN ('webPort', 'subPort')",
                            (MAX_DB_VALUE_BYTES,)):
                        if isinstance(key, (bytes, bytearray)):
                            key = bytes(key).decode(errors="replace")
                        if size is not None and size > MAX_DB_VALUE_BYTES:
                            warnings.append("a port setting is oversized")
                            continue
                        if key == "webPort":
                            ports["panel"] = _port(value)
                        elif key == "subPort":
                            ports["sub"] = _port(value)
                if "inbounds" in tables:
                    ports["inbound"], oversized = self._inbound_port(con)
                    if oversized:
                        warnings.append("an inbound config is oversized")
            finally:
                con.close()
        except Exception:
            return {}, "database unreadable", FAIL, []
        return ports, None, PASS, warnings

    @staticmethod
    def _inbound_port(con):
        columns = [row[1] for row in con.execute("PRAGMA table_info(inbounds)")
                   if row[1] in ("tag", "enable", "options", "config")]
        if not columns:
            return None, False
        # Cap every text/blob column in SQL: a multi-MB options value is
        # never loaded, let alone JSON-parsed, on a sick small VPS.
        select, params = [], []
        for column in columns:
            if column == "enable":
                select.append("enable")
            else:
                select.append(
                    f"CASE WHEN length(CAST({column} AS BLOB)) <= ? "
                    f"THEN {column} END")
                params.append(MAX_DB_VALUE_BYTES)
            select.append(f"length(CAST({column} AS BLOB))")
        rows = con.execute(
            f"SELECT {', '.join(select)} FROM inbounds LIMIT ?",
            (*params, MAX_INBOUNDS)).fetchall()
        tagged, fallback, oversized = [], [], False
        for values in rows:
            row = {}
            for i, column in enumerate(columns):
                row[column], size = values[2 * i], values[2 * i + 1]
                if size is not None and size > MAX_DB_VALUE_BYTES:
                    oversized = True
            options = {}
            for key in ("options", "config"):
                raw = row.get(key)
                if isinstance(raw, (bytes, bytearray)):
                    raw = bytes(raw).decode(errors="replace")
                if isinstance(raw, str) and raw.strip():
                    try:
                        parsed = json.loads(raw)
                    except ValueError:
                        parsed = None
                    if isinstance(parsed, dict):
                        options = parsed
                        break
            tag = row.get("tag")
            if isinstance(tag, (bytes, bytearray)):
                tag = bytes(tag).decode(errors="replace")
            tag = tag or options.get("tag")
            entry = (0 if row.get("enable") else 1,
                     _port(options.get("listen_port") or options.get("port")))
            if tag == "vless-ws-tunnel":
                tagged.append(entry)
            elif options.get("protocol") == "vless" or options.get("type") == "vless":
                fallback.append(entry)
        for entries in (tagged, fallback):
            if entries:
                return sorted(entries, key=lambda e: e[0])[0][1], oversized
        return None, oversized

    # ---- checks -------------------------------------------------------

    def check_resources(self):
        mem = self._meminfo()
        total, available = mem.get("MemTotal"), mem.get("MemAvailable")
        if total is None or available is None:
            self.add(WARN, "memory", "MemAvailable unavailable")
        else:
            status = (FAIL if available < MEM_AVAILABLE_FAIL_MB else
                      WARN if available < MEM_AVAILABLE_WARN_MB else PASS)
            self.add(status, "memory",
                     f"{available} MB available of {total} MB")
        swap_total, swap_free = mem.get("SwapTotal"), mem.get("SwapFree")
        if swap_total is None or swap_free is None:
            self.add(WARN, "swap", "swap figures unavailable")
        elif swap_total == 0:
            self.add(WARN, "swap", "no swap; a memory spike goes straight to OOM")
        else:
            used_percent = round(100 * (swap_total - swap_free) / swap_total)
            if (swap_free < SWAP_FREE_FAIL_MB and available is not None
                    and available < MEM_AVAILABLE_WARN_MB):
                status = FAIL
            elif used_percent >= SWAP_USED_WARN_PERCENT:
                status = WARN
            else:
                status = PASS
            self.add(status, "swap",
                     f"{swap_free} MB free of {swap_total} MB ({used_percent}% used)")
        raw = _read_bounded(os.path.join(self.proc, "pressure", "memory"), 4096)
        if raw is not None:
            values = {}
            for line in raw.decode(errors="replace").splitlines():
                match = re.match(
                    r"(some|full)\b.*\bavg60=([0-9]+(?:\.[0-9]+)?)(?:\s|$)", line)
                if match and math.isfinite(float(match.group(2))):
                    values[match.group(1)] = float(match.group(2))
            if values:
                some, full = values.get("some", 0.0), values.get("full", 0.0)
                status = (FAIL if full >= PSI_FULL_FAIL else
                          WARN if full >= PSI_FULL_WARN or some >= PSI_SOME_WARN
                          else PASS)
                self.add(status, "memory pressure",
                         f"PSI avg60 some {some:.2f}%, full {full:.2f}%")
        try:
            usage = self.disk_usage(self.dir if os.path.isdir(self.dir) else "/")
            percent = round(100 * usage.used / usage.total) if usage.total else 0
            free_mb = usage.free // (1024 * 1024)
            status = (FAIL if percent >= DISK_USED_FAIL_PERCENT
                      or free_mb < DISK_FREE_FAIL_MB else
                      WARN if percent >= DISK_USED_WARN_PERCENT else PASS)
            self.add(status, "disk", f"{percent}% used, {free_mb} MB free")
        except (OSError, ValueError, ZeroDivisionError):
            self.add(WARN, "disk", "disk figures unavailable")

    def check_versions(self):
        parts, status = [], PASS
        for label, binary, args in (("s-ui", "sui", ["-v"]),
                                    ("cloudflared", "cloudflared", ["--version"])):
            path = os.path.join(self.dir, "bin", binary)
            if not os.access(path, os.X_OK):
                parts.append(f"{label} missing")
                status = FAIL
                continue
            # Same binaries and flags the installer runs, but never in
            # the operator's cwd or environment: install dir, minimal env.
            result = self.runner(
                [path] + args,
                cwd=self.dir if os.path.isdir(self.dir) else None,
                env={"PATH": "/usr/bin:/bin", "HOME": self.dir,
                     "SUI_DB_FOLDER": os.path.join(self.dir, "db")})
            # Only the version number itself is ever taken from the output.
            match = _VERSION_RE.search(result[1]) if result else None
            if match:
                parts.append(f"{label} {match.group(1)}")
            else:
                parts.append(f"{label} version unreadable")
                status = _worst(status, WARN)
        self.add(status, "versions", ", ".join(parts))

    def check_ports(self, state_ports):
        db_ports, error, error_status, warnings = self._db_ports()
        if error:
            self.add(error_status, "ports", error)
            return dict(state_ports or {})
        if state_ports is None:
            self.add(FAIL, "ports", "state.env missing")
            return dict(db_ports)
        status, notes = PASS, []
        for label in ("panel", "sub", "inbound"):
            db, state = db_ports.get(label), state_ports.get(label)
            if db is None:
                status = FAIL
                notes.append(f"{label} port missing in database")
            elif state is None:
                status = FAIL
                notes.append(f"{label} port missing in state (database {db})")
            elif db != state:
                status = FAIL
                notes.append(f"{label} database {db} != state {state}")
            else:
                notes.append(f"{label} {db}")
        if warnings:
            status = _worst(status, WARN)
            notes.extend(warnings)
        known = [p for p in db_ports.values() if p is not None]
        if len(set(known)) != len(known):
            status = FAIL
            notes.append("ports are not distinct")
        self.add(status, "ports", "; ".join(notes))
        # The database wins, exactly as the installer's reconciliation does.
        return {label: db_ports.get(label) or state_ports.get(label)
                for label in ("panel", "sub", "inbound")}

    def check_unit_origins(self, ports):
        status, notes = PASS, []
        for label, unit, key in (("VPN", "sui-tunnel.service", "inbound"),
                                 ("panel", "sui-panel-tunnel.service", "panel")):
            if label == "panel" and self._panel_tunnel_off():
                notes.append("panel tunnel off (panel-off/masked)")
                continue
            raw = _read_bounded(os.path.join(self.systemd_dir, unit),
                                MAX_STATE_BYTES)
            if raw is None:
                status = FAIL
                notes.append(f"{unit} missing")
                continue
            match = None
            for line in raw.splitlines():
                if line.startswith(b"ExecStart="):
                    match = _ORIGIN_RE.search(line)
                    break
            origin = _port(match.group(1).decode()) if match else None
            if origin is None:
                status = FAIL
                notes.append(f"{label} unit has no loopback origin port")
            elif ports.get(key) is not None and origin != ports[key]:
                status = FAIL
                notes.append(f"{label} unit origin {origin} != {key} {ports[key]}")
            else:
                notes.append(f"{label} unit origin {origin}")
        self.add(status, "unit origins", "; ".join(notes))

    def _panel_tunnel_off(self):
        unit = self._own_units().get("sui-panel-tunnel.service", {})
        return unit.get("UnitFileState") in ("disabled", "masked", "masked-runtime")

    def check_running_origins(self, ports):
        units = self._own_units()
        if not units:
            self.add(WARN, "running origins", "systemctl unavailable")
            return
        status, notes = PASS, []
        for label, unit_name, key in (("VPN", "sui-tunnel.service", "inbound"),
                                      ("panel", "sui-panel-tunnel.service", "panel")):
            unit = units.get(unit_name, {})
            if unit.get("ActiveState") != "active":
                notes.append(f"{label} tunnel not running")
                continue
            pid = unit.get("MainPID", "")
            raw = (_read_bounded(os.path.join(self.proc, pid, "cmdline"), 8192)
                   if re.fullmatch(r"[0-9]+", pid or "") and pid != "0" else None)
            # Only the loopback origin port is extracted; the command
            # line itself is never printed or kept.
            match = _ORIGIN_RE.search(raw or b"")
            origin = _port(match.group(1).decode()) if match else None
            if origin is None:
                status = _worst(status, WARN)
                notes.append(f"{label} running origin unreadable")
            elif ports.get(key) is not None and origin != ports[key]:
                status = FAIL
                notes.append(f"{label} running origin {origin} != {key} {ports[key]}")
            else:
                notes.append(f"{label} running origin {origin}")
        self.add(status, "running origins", "; ".join(notes))

    def check_listeners(self, ports):
        result = self.runner(["ss", "-ltnp"])
        if not result or result[0] != 0:
            self.add(WARN, "listeners", "ss unavailable; port conflicts not checked")
            return
        # s-ui embeds its core, so panel, inbound and subscription
        # listeners all belong to sui-panel's MainPID. Identity is that
        # PID, never the comm name: a foreign "sui" must fail and our
        # own process calling itself sing-box must pass.
        main = self._own_units().get("sui-panel.service", {}).get("MainPID", "")
        main_pid = int(main) if re.fullmatch(r"[0-9]+", main or "") and main != "0" else None
        listeners = {}
        for line in result[1].splitlines():
            fields = line.split()
            if len(fields) < 5 or fields[0] != "LISTEN":
                continue
            address, _, port_text = fields[3].rpartition(":")
            port = _port(port_text)
            if port is None:
                continue
            users = [(_safe_name(name), int(pid)) for name, pid in re.findall(
                r'\("([^"]{1,32})",pid=([0-9]+),', line)]
            listeners.setdefault(port, []).append(
                (address in ("127.0.0.1", "[::1]", "::1"), users))
        status, notes = PASS, []
        for label in ("panel", "inbound", "sub"):
            port = ports.get(label)
            if port is None:
                continue
            found = listeners.get(port, [])
            if not found:
                if label == "sub":
                    notes.append(f"sub {port} not listening (optional)")
                else:
                    status = FAIL
                    notes.append(f"{label} {port} has no listener")
                continue
            for loopback, users in found:
                if not loopback:
                    status = FAIL
                    notes.append(f"{label} {port} is NOT loopback-only")
                elif main_pid is None:
                    status = _worst(status, WARN)
                    notes.append(f"{label} {port} listener identity unknown "
                                 "(panel MainPID unavailable)")
                elif not users:
                    status = _worst(status, WARN)
                    notes.append(f"{label} {port} listener PID unavailable")
                elif any(pid != main_pid for _, pid in users):
                    status = FAIL
                    names = ", ".join(sorted({name for name, pid in users
                                              if pid != main_pid}))
                    notes.append(f"{label} {port} held by another process ({names})")
                else:
                    notes.append(f"{label} {port} loopback, panel process")
        self.add(status, "listeners", "; ".join(notes) or "no ports to check")

    def check_units(self):
        units = self._own_units()
        if not units:
            self.add(WARN, "units", "systemctl unavailable")
            self.add(WARN, "timers", "systemctl unavailable")
            return
        status, notes = PASS, []
        for name in ("sui-panel.service", "sui-tunnel.service"):
            active = units.get(name, {}).get("ActiveState", "unknown")
            if active != "active":
                status = FAIL
            notes.append(f"{name} {_safe_name(active)}")
        if self._panel_tunnel_off():
            notes.append("sui-panel-tunnel.service off (panel-off)")
        else:
            active = units.get("sui-panel-tunnel.service", {}).get(
                "ActiveState", "unknown")
            if active != "active":
                status = FAIL
            notes.append(f"sui-panel-tunnel.service {_safe_name(active)}")
        self.add(status, "units", "; ".join(notes))
        status, notes = PASS, []
        for name, missing in (("sui-sync.timer", FAIL),
                              ("sui-watchdog.timer", FAIL),
                              ("sui-sync.path", WARN)):
            unit = units.get(name, {})
            active = unit.get("ActiveState", "unknown")
            if active != "active":
                status = _worst(status, missing)
            elif unit.get("UnitFileState") != "enabled":
                # Active now but gone at boot is a trap, not health.
                status = _worst(status, WARN)
                notes.append(f"{name} active but "
                             f"{_safe_name(unit.get('UnitFileState'))}")
                continue
            notes.append(f"{name} {_safe_name(active)}")
        self.add(status, "timers", "; ".join(notes))

    def _monotonic_age(self, unit, *properties):
        """Seconds since a monotonic systemd timestamp, or None.

        Monotonic timestamps plus CLOCK_MONOTONIC need no timezone or
        locale parsing of systemd's human-readable dates.
        """
        uptime = self._uptime()
        if uptime is None:
            return None
        for prop in properties:
            value = unit.get(prop, "")
            if re.fullmatch(r"[0-9]+", value or "") and int(value) > 0:
                return uptime - int(value) / 1_000_000
        return None

    @staticmethod
    def _result_note(unit):
        result = unit.get("Result", "")
        if result and result != "success" and _RESULT_RE.fullmatch(result):
            return result
        return None

    def check_sync(self):
        unit = self._own_units().get("sui-sync.service", {})
        if unit.get("ActiveState") == "active":
            self.add(PASS, "sync", "running now")
            return
        raw = _read_bounded(os.path.join(self.dir, "sync-state.json"),
                            MAX_SYNC_STATE_BYTES)
        state = None
        if raw is not None:
            try:
                parsed = json.loads(raw.decode(errors="replace"))
                state = parsed if isinstance(parsed, dict) else None
            except ValueError:
                state = None
        last_run = state.get("last_run") if state else None
        uptime = self._uptime()
        boot_grace = uptime is not None and uptime < BOOT_GRACE_SECONDS
        if not isinstance(last_run, (int, float)) or isinstance(last_run, bool) \
                or not math.isfinite(last_run) or last_run <= 0:
            age = self._monotonic_age(unit, "ExecMainExitTimestampMonotonic")
            if age is None:
                self.add(WARN if boot_grace else FAIL, "sync",
                         "no finished sync recorded"
                         + (" yet (just booted)" if boot_grace else ""))
                return
            # A recent run with unreadable state still warns.
            status = (FAIL if age > STALE_FAIL_SECONDS and not boot_grace
                      else WARN)
            self.add(status, "sync",
                     f"last finished {_age(age)}; sync state unreadable")
            return
        age = self.now - last_run
        if not math.isfinite(age) or age < 0:
            status, notes = WARN, ["last run is in the future"]
        else:
            status = (FAIL if age > STALE_FAIL_SECONDS and not boot_grace else
                      WARN if age > STALE_WARN_SECONDS else PASS)
            notes = [f"last run {_age(age)}"
                     + (" (just booted)" if boot_grace
                        and age > STALE_WARN_SECONDS else "")]
        if state.get("last_error"):
            # Present or absent only: the text can carry a Cloudflare
            # reply, and this output is meant to be safe to paste.
            status = _worst(status, WARN)
            notes.append("an error is recorded")
        result = self._result_note(unit)
        if result:
            status = _worst(status, WARN)
            notes.append(f"last systemd result {result}")
        self.add(status, "sync", "; ".join(notes))

    def check_watchdog(self):
        units = self._own_units()
        unit = units.get("sui-watchdog.service", {})
        if not units:
            self.add(WARN, "watchdog", "systemctl unavailable")
            return
        if unit.get("ActiveState") == "active":
            self.add(PASS, "watchdog", "running now")
            return
        # Never the state file's mtime: a healthy watchdog run whose
        # state is unchanged writes nothing at all, so an old mtime is
        # exactly what health looks like. systemd knows when it ran.
        age = self._monotonic_age(unit, "ExecMainExitTimestampMonotonic")
        if age is None:
            age = self._monotonic_age(units.get("sui-watchdog.timer", {}),
                                      "LastTriggerUSecMonotonic")
        if age is None:
            self.add(WARN, "watchdog", "no finished run recorded yet")
            return
        if age < 0:
            status, notes = WARN, ["last run timestamp is in the future"]
        else:
            status = (FAIL if age > STALE_FAIL_SECONDS else
                      WARN if age > STALE_WARN_SECONDS else PASS)
            notes = [f"last run {_age(age)}"]
        result = self._result_note(unit)
        if result:
            status = _worst(status, WARN)
            notes.append(f"last systemd result {result}")
        self.add(status, "watchdog", "; ".join(notes))

    def check_logs(self):
        status, notes = PASS, []
        for name in ("tunnel.log", "panel-tunnel.log"):
            try:
                size_mb = os.path.getsize(os.path.join(self.dir, name)) / (1024 * 1024)
            except OSError:
                status = _worst(status, WARN)
                notes.append(f"{name} missing")
                continue
            if size_mb > LOG_FAIL_MB:
                status = FAIL
            elif size_mb > LOG_WARN_MB:
                status = _worst(status, WARN)
            notes.append(f"{name} {size_mb:.1f} MB")
        self.add(status, "tunnel logs", "; ".join(notes))
        raw = _read_bounded(self.logrotate_file, MAX_STATE_BYTES)
        if raw is None:
            self.add(WARN, "log rotation",
                     "no rotation config; re-run install or update-sui")
        elif not all(token in raw for token in (
                os.path.join(self.dir, "tunnel.log").encode(),
                os.path.join(self.dir, "panel-tunnel.log").encode(),
                b"copytruncate")):
            self.add(WARN, "log rotation",
                     "config does not cover both tunnel logs with copytruncate")
        elif not self.which("logrotate"):
            self.add(WARN, "log rotation",
                     "config present but logrotate is not installed")
        else:
            self.add(PASS, "log rotation", "config and logrotate present")

    def check_restarts(self):
        result = self.runner(["systemctl", "list-units", "--type=service",
                              "--state=loaded", "--no-legend", "--no-pager",
                              "--plain", "--full"])
        if not result or result[0] != 0:
            self.add(WARN, "service restarts", "systemctl unavailable")
            return
        names = []
        for line in result[1].splitlines():
            fields = line.split()
            if fields and _UNIT_NAME_RE.fullmatch(fields[0]) \
                    and fields[0] not in names:
                names.append(fields[0])
        capped = len(names) > MAX_NEIGHBOUR_UNITS
        names = names[:MAX_NEIGHBOUR_UNITS]
        if not names:
            self.add(WARN, "service restarts", "no loaded services listed")
            return
        shown = self.runner(["systemctl", "show", "--no-pager", "-p", "Id",
                             "-p", "NRestarts", "--"] + names)
        if not shown:
            self.add(WARN, "service restarts", "restart counts unavailable")
            return
        loops = []
        for name, props in parse_show(shown[1]).items():
            value = props.get("NRestarts", "")
            if _UNIT_NAME_RE.fullmatch(name) and re.fullmatch(r"[0-9]+", value or "") \
                    and int(value) >= RESTARTS_WARN:
                loops.append((int(value), name))
        loops.sort(reverse=True)
        scope = f"{len(names)} services" + (" (capped)" if capped else "")
        if loops:
            named = ", ".join(f"{name} {count}" for count, name in loops[:5])
            self.add(WARN, "service restarts",
                     f"restarts since unit load: {named} ({scope} checked)")
        else:
            self.add(PASS, "service restarts",
                     f"none at {RESTARTS_WARN}+ since unit load ({scope} checked)")

    def check_processes(self):
        total = self._meminfo().get("MemTotal")
        try:
            pids = sorted((name for name in os.listdir(self.proc)
                           if name.isdigit()), key=int)[:MAX_PROCESSES]
        except OSError:
            self.add(WARN, "top memory", "process list unavailable")
            return
        processes = []
        for pid in pids:
            raw = _read_bounded(os.path.join(self.proc, pid, "status"), 4096)
            if raw is None:
                continue
            name, rss_kb = None, None
            for line in raw.decode(errors="replace").splitlines():
                if line.startswith("Name:"):
                    name = _safe_name(line[5:])
                elif line.startswith("VmRSS:"):
                    match = re.search(r"([0-9]+)\s*kB", line)
                    rss_kb = int(match.group(1)) if match else None
            if name and rss_kb is not None:
                processes.append((rss_kb // 1024, name))
        if not processes:
            self.add(WARN, "top memory", "no process memory figures")
            return
        processes.sort(reverse=True)
        status = PASS
        if total and processes[0][0] * 100 > total * PROCESS_RSS_WARN_PERCENT:
            status = WARN
        named = ", ".join(f"{name} {mb} MB" for mb, name in processes[:3])
        self.add(status, "top memory", f"RSS: {named}")

    # ---- the run ------------------------------------------------------

    def run(self):
        state_ports = self._state_ports()
        if state_ports is None:
            self.add(FAIL, "install", "state.env missing; not installed here")
        else:
            self.add(PASS, "install", "state.env present")
        self.check_resources()
        self.check_versions()
        ports = self.check_ports(state_ports)
        self.check_unit_origins(ports)
        self.check_running_origins(ports)
        self.check_listeners(ports)
        self.check_units()
        self.check_sync()
        self.check_watchdog()
        self.check_logs()
        self.check_restarts()
        self.check_processes()
        statuses = [status for status, _, _ in self.checks]
        code = 1 if FAIL in statuses else 2 if WARN in statuses else 0
        return self.checks, code


def render(checks):
    lines = ["filtersui doctor (manual, read-only, offline; "
             "nothing was changed or contacted)"]
    for status, name, detail in checks:
        lines.append(f"{status} {name}: {detail}")
    counts = {status: sum(1 for s, _, _ in checks if s == status)
              for status in (PASS, WARN, FAIL)}
    lines.append(f"summary: {counts[PASS]} pass, {counts[WARN]} warn, "
                 f"{counts[FAIL]} fail")
    return "\n".join(lines)


def main():
    # Overrides exist for the tests and for install.sh naming the real
    # install directory; they are not an operator interface.
    doctor = Doctor(
        install_dir=os.environ.get("SUI_DOCTOR_INSTALL_DIR") or None,
        proc_root=os.environ.get("SUI_PROC_ROOT", "/proc"),
        systemd_dir=os.environ.get("SUI_SYSTEMD_DIR", "/etc/systemd/system"),
        logrotate_file=os.environ.get("SUI_LOGROTATE_FILE",
                                      "/etc/logrotate.d/sui-vpn"))
    checks, code = doctor.run()
    print(render(checks))
    return code


if __name__ == "__main__":
    sys.exit(main())
