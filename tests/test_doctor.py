#!/usr/bin/env python3
"""Tests for doctor.py — run from the repo root:  python3 tests/test_doctor.py

A whole fake VPS (install dir, /proc, units, command output) is built
in a temp directory: no root, no systemd, no network. Secrets are
planted everywhere a careless diagnosis could pick them up -- state,
database, logs, sync state, a process command line -- and the output
must contain none of them. A run must also change no file.
"""
import hashlib
import json
import os
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from collections import namedtuple

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import doctor  # noqa: E402

NOW = 1_800_000_000
UPTIME = 100_000
# Planted values: every one of these must stay out of the output.
SECRETS = (
    "planted-sub-secret-0000", "planted-token-0000", "/p-plantedpath/",
    "planted-host.trycloudflare.com", "planted-worker.example.invalid",
    "00000000-0000-4000-8000-000000000099", "planted-client-name",
    "/planted-ws-path", "planted-sync-error-text", "planted-cmdline-token",
    "203.0.113.99",
)
Usage = namedtuple("Usage", "total used free")


def show_text(units):
    return "\n\n".join(
        "\n".join(f"{key}={value}" for key, value in props.items())
        for props in units.values()) + "\n"


class FakeRunner:
    """Bounded command output, exactly the shapes systemctl/ss print."""

    def __init__(self, vps):
        self.vps = vps
        self.calls = []
        self.kwargs = []

    def __call__(self, argv, timeout=doctor.SUBPROCESS_TIMEOUT, cwd=None, env=None):
        self.calls.append((list(argv), timeout))
        self.kwargs.append((cwd, env))
        assert timeout <= 5, argv
        if argv[0].endswith("/sui"):
            return 0, "s-ui v1.6.11\n"
        if argv[0].endswith("/cloudflared"):
            return 0, "cloudflared version 2026.12.0 (built 2026-12-03)\n"
        if argv[0] == "ss":
            return (0, self.vps.ss) if self.vps.ss is not None else None
        if argv[:2] == ["systemctl", "list-units"]:
            return 0, "".join(f"{name} loaded active running x\n"
                              for name in self.vps.neighbours)
        if argv[:2] == ["systemctl", "show"]:
            if "ActiveState" in argv:
                return (0, show_text(self.vps.units)) if self.vps.units else None
            return 0, show_text({
                name: {"Id": name, "NRestarts": str(count)}
                for name, count in self.vps.neighbours.items()
                if name in argv})
        raise AssertionError(f"unexpected command {argv}")


class FakeVps:
    def __init__(self, root):
        self.dir = os.path.join(root, "sui-vpn")
        self.proc = os.path.join(root, "proc")
        self.systemd = os.path.join(root, "systemd")
        self.logrotate = os.path.join(root, "logrotate.d", "sui-vpn")
        for path in (os.path.join(self.dir, "db"), os.path.join(self.dir, "bin"),
                     os.path.join(self.proc, "pressure"), self.systemd,
                     os.path.dirname(self.logrotate)):
            os.makedirs(path)
        self.write(os.path.join(self.dir, "state.env"),
                   "PANEL_PORT=12095\nSUB_PORT=12096\nIN_PORT=11087\n"
                   "SUB_SECRET=planted-sub-secret-0000\n"
                   "CF_API_TOKEN=planted-token-0000\n"
                   "PANEL_BASE_PATH=/p-plantedpath/\n"
                   "WORKER_URL=https://planted-worker.example.invalid\n"
                   "CLIENT_UUID=00000000-0000-4000-8000-000000000099\n")
        con = sqlite3.connect(os.path.join(self.dir, "db", "s-ui.db"))
        con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
        con.executemany("INSERT INTO settings VALUES (?,?)",
                        [("webPort", "12095"), ("subPort", "12096"),
                         ("webPath", "/p-plantedpath/")])
        con.execute("CREATE TABLE inbounds (id INTEGER, type TEXT, tag TEXT,"
                    " enable INTEGER, options TEXT)")
        con.execute("INSERT INTO inbounds VALUES (1,'vless','vless-ws-tunnel',1,?)",
                    (json.dumps({"listen": "127.0.0.1", "listen_port": 11087,
                                 "transport": {"path": "/planted-ws-path"}}),))
        con.execute("CREATE TABLE clients (name TEXT, config TEXT)")
        con.execute("INSERT INTO clients VALUES ('planted-client-name', ?)",
                    (json.dumps({"vless": {
                        "uuid": "00000000-0000-4000-8000-000000000099"}}),))
        con.commit()
        con.close()
        for binary in ("sui", "cloudflared"):
            path = os.path.join(self.dir, "bin", binary)
            self.write(path, "#!/bin/sh\n")
            os.chmod(path, 0o700)
        for log in ("tunnel.log", "panel-tunnel.log"):
            self.write(os.path.join(self.dir, log),
                       "Requesting new quick Tunnel\n"
                       "https://planted-host.trycloudflare.com\n")
        self.write(os.path.join(self.dir, "sync-state.json"), json.dumps({
            "last_run": NOW - 30, "last_error": None,
            "vpn_host": "planted-host.trycloudflare.com",
            "uuids": ["00000000-0000-4000-8000-000000000099"]}))
        self.write(self.logrotate,
                   f'"{self.dir}/tunnel.log" "{self.dir}/panel-tunnel.log" '
                   "{\n    copytruncate\n}\n")
        self.uptime_value = UPTIME
        for unit, port in (("sui-tunnel.service", 11087),
                           ("sui-panel-tunnel.service", 12095)):
            self.write(os.path.join(self.systemd, unit),
                       "[Service]\nExecStart=/x/bin/cloudflared tunnel "
                       f"--no-autoupdate --url http://127.0.0.1:{port}\n")
        self.meminfo()
        self.write(os.path.join(self.proc, "pressure", "memory"),
                   "some avg10=0.00 avg60=0.10 avg300=0.10 total=1\n"
                   "full avg10=0.00 avg60=0.00 avg300=0.00 total=1\n")
        self.write(os.path.join(self.proc, "uptime"), f"{UPTIME}.0 90000.0\n")
        self.process(100, "sui", 80)
        self.process(201, "cloudflared", 30,
                     b"cloudflared\0tunnel\0--url\0http://127.0.0.1:11087\0"
                     b"planted-cmdline-token\0")
        self.process(202, "cloudflared", 28,
                     b"cloudflared\0tunnel\0--url\0http://127.0.0.1:12095\0")
        recent = str((UPTIME - 60) * 1_000_000)
        self.units = {}
        for name in doctor.OWN_UNITS:
            self.units[name] = {"Id": name, "LoadState": "loaded",
                                "ActiveState": "active", "SubState": "running",
                                "UnitFileState": "enabled", "Result": "success",
                                "NRestarts": "0", "MainPID": "0",
                                "ExecMainExitTimestampMonotonic": recent,
                                "LastTriggerUSecMonotonic": recent}
        self.units["sui-panel.service"]["MainPID"] = "100"
        self.units["sui-tunnel.service"]["MainPID"] = "201"
        self.units["sui-panel-tunnel.service"]["MainPID"] = "202"
        # Oneshots are inactive between runs; their timers are active.
        for name in ("sui-sync.service", "sui-watchdog.service"):
            self.units[name]["ActiveState"] = "inactive"
            self.units[name]["SubState"] = "dead"
        self.neighbours = {"ssh.service": 0, "sui-panel.service": 1,
                           "cron.service": 0}
        self.ss = "".join(
            f'LISTEN 0 4096 127.0.0.1:{port} 0.0.0.0:* '
            f'users:(("sui",pid=100,fd=7))\n'
            for port in (12095, 11087, 12096))
        self.disk = Usage(20 * 1024**3, 11 * 1024**3, 9 * 1024**3)
        self.runner = FakeRunner(self)

    @staticmethod
    def write(path, text):
        with open(path, "w") as handle:
            handle.write(text)

    def meminfo(self, available_mb=390, swap_free_mb=660, swap_total_mb=1024):
        self.write(os.path.join(self.proc, "meminfo"),
                   f"MemTotal:         {957 * 1024} kB\n"
                   f"MemAvailable:     {available_mb * 1024} kB\n"
                   f"SwapTotal:        {swap_total_mb * 1024} kB\n"
                   f"SwapFree:         {swap_free_mb * 1024} kB\n")

    def process(self, pid, name, rss_mb, cmdline=None):
        path = os.path.join(self.proc, str(pid))
        os.makedirs(path, exist_ok=True)
        self.write(os.path.join(path, "status"),
                   f"Name:\t{name}\nVmRSS:\t{rss_mb * 1024} kB\n")
        if cmdline is not None:
            with open(os.path.join(path, "cmdline"), "wb") as handle:
                handle.write(cmdline)

    def doctor(self):
        return doctor.Doctor(
            install_dir=self.dir, proc_root=self.proc,
            systemd_dir=self.systemd, logrotate_file=self.logrotate,
            runner=self.runner, now=NOW,
            disk_usage=lambda path: self.disk,
            which=lambda name: "/usr/sbin/logrotate",
            monotonic_fn=lambda: self.uptime_value)

    def run(self):
        checks, code = self.doctor().run()
        return checks, code, doctor.render(checks)


def status_of(checks, name):
    return next(s for s, n, _ in checks if n == name)


class DoctorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.vps = FakeVps(self.tmp)

    def test_healthy_vps_passes_and_leaks_nothing(self):
        checks, code, out = self.vps.run()
        self.assertEqual(code, 0, out)
        self.assertTrue(all(s == "PASS" for s, _, _ in checks), out)
        self.assertIn("s-ui 1.6.11", out)
        self.assertIn("cloudflared 2026.12.0", out)
        self.assertIn("panel 12095", out)
        for secret in SECRETS:
            self.assertNotIn(secret, out)
        self.assertNotIn(self.tmp, out, "no file paths either")
        # Offline and bounded: only local inspection commands, each <= 5s.
        for argv, timeout in self.vps.runner.calls:
            self.assertLessEqual(timeout, 5)
            self.assertNotIn(argv[0], ("curl", "wget", "ping"))
            self.assertFalse(any("http" in arg for arg in argv[1:]), argv)

    def snapshot(self):
        result = {}
        for base, _, files in os.walk(self.tmp):
            for name in files:
                path = os.path.join(base, name)
                with open(path, "rb") as handle:
                    digest = hashlib.sha256(handle.read()).hexdigest()
                result[os.path.relpath(path, self.tmp)] = (
                    digest, os.stat(path).st_mtime_ns)
        return result

    def test_run_changes_no_file(self):
        before = self.snapshot()
        self.vps.run()
        self.assertEqual(self.snapshot(), before)

    def test_wal_database_is_read_without_touching_it(self):
        path = os.path.join(self.vps.dir, "db", "s-ui.db")
        con = sqlite3.connect(path)
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("UPDATE settings SET value='12095' WHERE key='webPort'")
        con.commit()
        try:
            before = {name: (hashlib.sha256(
                pathlib.Path(path + name).read_bytes()).hexdigest(),
                os.stat(path + name).st_mtime_ns) for name in ("", "-wal")}
            files_before = set(os.listdir(os.path.dirname(path)))
            checks, code, out = self.vps.run()
            self.assertEqual(status_of(checks, "ports"), "PASS", out)
            after = {name: (hashlib.sha256(
                pathlib.Path(path + name).read_bytes()).hexdigest(),
                os.stat(path + name).st_mtime_ns) for name in ("", "-wal")}
            self.assertEqual(after, before, "database and WAL untouched")
            self.assertEqual(set(os.listdir(os.path.dirname(path))), files_before)
        finally:
            con.close()

    def test_warnings_only_exit_2_and_name_the_neighbour(self):
        # The shared-VPS shape: a neighbour crash-looping and holding a
        # third of the RAM warns by name, but is not our failure.
        self.vps.neighbours["other-panel.service"] = 600
        self.vps.process(300, "other-panel", 420)
        self.vps.meminfo(available_mb=140)
        checks, code, out = self.vps.run()
        self.assertEqual(code, 2, out)
        self.assertEqual(status_of(checks, "service restarts"), "WARN")
        self.assertIn("other-panel.service 600", out)
        self.assertIn("since unit load", out)
        self.assertEqual(status_of(checks, "top memory"), "WARN")
        self.assertEqual(status_of(checks, "memory"), "WARN")

    def test_failures_dominate_and_exit_1(self):
        self.vps.meminfo(available_mb=40, swap_free_mb=10)
        self.vps.disk = Usage(20 * 1024**3, 19 * 1024**3, 300 * 1024**2)
        self.vps.units["sui-tunnel.service"]["ActiveState"] = "failed"
        self.vps.neighbours["other-panel.service"] = 600
        checks, code, out = self.vps.run()
        self.assertEqual(code, 1, out)
        for name in ("memory", "swap", "disk", "units"):
            self.assertEqual(status_of(checks, name), "FAIL", name)

    def test_port_drift_conflict_and_public_listener_fail(self):
        # State drifted from the database, the unit points elsewhere,
        # the running tunnel elsewhere again, and a stranger holds the
        # panel port on a public address: each named, no address printed.
        state = pathlib.Path(self.vps.dir, "state.env").read_text()
        self.vps.write(os.path.join(self.vps.dir, "state.env"),
                       state.replace("IN_PORT=11087", "IN_PORT=10087"))
        self.vps.write(os.path.join(self.vps.systemd, "sui-tunnel.service"),
                       "[Service]\nExecStart=/x/cloudflared tunnel "
                       "--url http://127.0.0.1:10087\n")
        self.vps.process(201, "cloudflared", 30,
                         b"cloudflared\0--url\0http://127.0.0.1:10087\0")
        self.vps.ss = (
            'LISTEN 0 4096 203.0.113.99:12095 0.0.0.0:* '
            'users:(("stranger",pid=9,fd=7))\n'
            'LISTEN 0 4096 127.0.0.1:11087 0.0.0.0:* '
            'users:(("sui",pid=100,fd=7))\n')
        checks, code, out = self.vps.run()
        self.assertEqual(code, 1, out)
        for name in ("ports", "unit origins", "running origins", "listeners"):
            self.assertEqual(status_of(checks, name), "FAIL", f"{name}\n{out}")
        self.assertIn("NOT loopback-only", out)
        self.assertNotIn("203.0.113.99", out)

    def test_panel_off_is_healthy_not_a_failure(self):
        unit = self.vps.units["sui-panel-tunnel.service"]
        unit.update(ActiveState="inactive", UnitFileState="disabled",
                    MainPID="0")
        checks, code, out = self.vps.run()
        self.assertEqual(code, 0, out)
        self.assertIn("off (panel-off)", out)

    def test_stale_sync_and_watchdog_without_quoting_errors(self):
        self.vps.write(os.path.join(self.vps.dir, "sync-state.json"), json.dumps({
            "last_run": NOW - 900, "last_error": "planted-sync-error-text"}))
        # A healthy watchdog writes no state, so only systemd's clock
        # counts: make that old, and its last result a timeout.
        old = str((UPTIME - 3600) * 1_000_000)
        self.vps.units["sui-watchdog.service"].update(
            ExecMainExitTimestampMonotonic=old, Result="timeout")
        checks, code, out = self.vps.run()
        self.assertEqual(status_of(checks, "sync"), "WARN", out)
        self.assertIn("an error is recorded", out)
        self.assertNotIn("planted-sync-error-text", out)
        self.assertEqual(status_of(checks, "watchdog"), "FAIL", out)
        self.assertEqual(code, 1)

    def test_huge_log_and_missing_rotation(self):
        with open(os.path.join(self.vps.dir, "tunnel.log"), "wb") as handle:
            handle.truncate(101 * 1024 * 1024)
        os.unlink(self.vps.logrotate)
        checks, code, out = self.vps.run()
        self.assertEqual(status_of(checks, "tunnel logs"), "FAIL", out)
        self.assertEqual(status_of(checks, "log rotation"), "WARN", out)

    def test_missing_tools_warn_instead_of_crashing(self):
        self.vps.ss = None
        checks, code, out = self.vps.run()
        self.assertEqual(status_of(checks, "listeners"), "WARN", out)
        self.assertEqual(code, 2, out)

    def test_not_installed_is_clear_failures_not_a_traceback(self):
        empty = tempfile.mkdtemp()
        doc = doctor.Doctor(
            install_dir=os.path.join(empty, "sui-vpn"), proc_root=self.vps.proc,
            systemd_dir=os.path.join(empty, "systemd"),
            logrotate_file=os.path.join(empty, "sui-vpn.conf"),
            runner=self.vps.runner, now=NOW,
            disk_usage=lambda path: self.vps.disk,
            which=lambda name: None, monotonic_fn=lambda: UPTIME)
        checks, code = doc.run()
        out = doctor.render(checks)
        self.assertEqual(code, 1, out)
        self.assertIn("FAIL install: state.env missing", out)
        self.assertIn("summary:", out)

    def test_neighbour_scan_is_capped(self):
        self.vps.neighbours = {f"unit-{i}.service": 0 for i in range(500)}
        checks, code, out = self.vps.run()
        self.assertIn("(capped)", out)
        shown = [argv for argv, _ in self.vps.runner.calls
                 if argv[:2] == ["systemctl", "show"] and "ActiveState" not in argv]
        self.assertEqual(len(shown), 1, "one show for every neighbour")
        self.assertLessEqual(len([a for a in shown[0] if a.endswith(".service")]),
                             doctor.MAX_NEIGHBOUR_UNITS)


    def test_listener_identity_is_pid_not_name(self):
        # Foreign "sui" fails; our MainPID calling itself sing-box passes.
        self.vps.ss = self.vps.ss.replace("pid=100", "pid=999", 1)
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "listeners"), "FAIL", out)
        self.vps.ss = "".join(
            f'LISTEN 0 4096 127.0.0.1:{port} 0.0.0.0:* '
            'users:(("sing-box",pid=100,fd=7))\n'
            for port in (12095, 11087, 12096))
        checks, code, out = self.vps.run()
        self.assertEqual(status_of(checks, "listeners"), "PASS", out)
        # No PID from ss (non-root shape) warns, never false-fails.
        self.vps.ss = "".join(
            f"LISTEN 0 4096 127.0.0.1:{port} 0.0.0.0:*\n"
            for port in (12095, 11087, 12096))
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "listeners"), "WARN", out)

    def test_wal_without_shm_is_skipped_not_written(self):
        path = os.path.join(self.vps.dir, "db", "s-ui.db")
        pathlib.Path(path + "-wal").write_bytes(b"wal")
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "ports"), "WARN", out)
        self.assertFalse(os.path.exists(path + "-shm"))

    def test_malformed_psi_nan_future_and_boot_grace(self):
        self.vps.write(os.path.join(self.vps.proc, "pressure", "memory"),
                       "some avg60=1..2 total=1\nfull avg60=nan total=1\n")
        self.vps.write(os.path.join(self.vps.dir, "sync-state.json"),
                       '{"last_run": NaN}')
        self.vps.units["sui-sync.service"]["ExecMainExitTimestampMonotonic"] = "0"
        checks, _, out = self.vps.run()  # no traceback
        self.assertEqual(status_of(checks, "sync"), "FAIL", out)
        self.vps.write(os.path.join(self.vps.dir, "sync-state.json"),
                       json.dumps({"last_run": NOW + 3600}))
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "sync"), "WARN", out)
        self.vps.uptime_value = 120
        self.vps.write(os.path.join(self.vps.dir, "sync-state.json"),
                       json.dumps({"last_run": NOW - 7200}))
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "sync"), "WARN", out)

    def test_masked_panel_tunnel_and_disabled_timer_and_bad_logrotate(self):
        self.vps.units["sui-panel-tunnel.service"].update(
            ActiveState="inactive", UnitFileState="masked", MainPID="0")
        os.unlink(os.path.join(self.vps.systemd, "sui-panel-tunnel.service"))
        self.vps.units["sui-sync.timer"]["UnitFileState"] = "disabled"
        self.vps.write(self.vps.logrotate, "# empty\n")
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "unit origins"), "PASS", out)
        self.assertEqual(status_of(checks, "timers"), "WARN", out)
        self.assertEqual(status_of(checks, "log rotation"), "WARN", out)

    def test_bounded_runner_fifo_and_oversized_db_value(self):
        code, out = doctor.default_runner(
            [sys.executable, "-c", "print('x' * 2000000)"])
        self.assertEqual(code, 0)
        self.assertLessEqual(len(out), doctor.MAX_COMMAND_OUTPUT)
        fifo = os.path.join(self.tmp, "fifo")
        os.mkfifo(fifo)
        self.assertIsNone(doctor._read_bounded(fifo, 10))
        con = sqlite3.connect(os.path.join(self.vps.dir, "db", "s-ui.db"))
        con.execute("INSERT INTO inbounds VALUES (2,'vless','other',1,?)",
                    ("x" * (doctor.MAX_DB_VALUE_BYTES + 1),))
        con.commit(); con.close()
        checks, _, out = self.vps.run()
        self.assertEqual(status_of(checks, "ports"), "WARN", out)
        self.assertIn("oversized", out)

if __name__ == "__main__":
    unittest.main(verbosity=2)
