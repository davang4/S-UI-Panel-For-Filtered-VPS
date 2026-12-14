#!/usr/bin/env python3
"""Watchdog tests: recovery without churn, and a calm healthy run."""

import json
import os
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import watchdog  # noqa: E402

ENV = {
    "PANEL_PORT": "18095",
    "IN_PORT": "18087",
    "PANEL_BASE_PATH": "/example/",
}
VPN_URL = "https://vpn-example.trycloudflare.com"
VPN_NEW = "https://vpn-new-example.trycloudflare.com"
PANEL_URL = "https://panel-example.trycloudflare.com"


class Fake:
    def __init__(self):
        self.calls = []
        self.restarts = []
        self.syncs = 0
        self.logs = []
        self.urls = {"vpn.log": VPN_URL, "panel.log": PANEL_URL}
        self.awaiting = set()
        self.states = {
            "sui-tunnel": ("active", "enabled"),
            "sui-panel-tunnel": ("active", "enabled"),
        }
        self.local_vpn = 404
        self.public_vpn = 404
        self.local_panel = 404
        self.public_panel = 200
        self.gate = 200
        self.alerts = []
        self.alert_error = False
        self.alert_result = {"telegram": True}
        self.alert_attempts = []
        self.not_found = {}
        self.not_found_calls = []
        self.saves = []
        self.unit_start_value = None
        self.unit_start_calls = []

    def status(self, url, timeout):
        self.calls.append((url, timeout))
        if url == watchdog.CONNECTIVITY_URL:
            return self.gate
        if url == "http://127.0.0.1:18087/":
            return self.local_vpn
        if url.startswith("http://127.0.0.1:18095/"):
            return self.local_panel
        if url.startswith(VPN_URL) or url.startswith(VPN_NEW):
            return self.public_vpn
        if url.startswith(PANEL_URL):
            return self.public_panel
        raise AssertionError(f"unexpected URL: {url}")

    def restart(self, service):
        self.restarts.append(service)
        if service == "sui-tunnel":
            self.urls["vpn.log"] = VPN_NEW
        return True

    def sync(self):
        self.syncs += 1
        return True

    def alert(self, subject, text):
        self.alert_attempts.append((subject, text))
        if self.alert_error:
            raise RuntimeError("provider down")
        if any(self.alert_result.values()):
            self.alerts.append((subject, text))
        return dict(self.alert_result)

    def make(self, state=None, now=1_000_000, env=None, with_alerts=False, sync_state_path="/nonexistent/sync-state.json", state_saver=None):
        return watchdog.Watchdog(
            env=dict(ENV) if env is None else env,
            state=state or watchdog.default_state(),
            now=now,
            status_fn=self.status,
            service_state_fn=lambda service: self.states[service],
            restart_fn=self.restart,
            sync_fn=self.sync,
            url_fn=lambda path: self.urls.get(path),
            url_state_fn=lambda path: (self.urls.get(path), path in self.awaiting),
            sleep_fn=lambda _seconds: None,
            log_fn=self.logs.append,
            tunnel_log="vpn.log",
            panel_log="panel.log",
            alert_fn=self.alert if with_alerts else None,
            alerts_config={"enabled": True, "label": "example"} if with_alerts else {},
            sync_state_path=sync_state_path,
            state_saver=state_saver,
            not_found_fn=lambda path: (self.not_found_calls.append(path),
                                       self.not_found.get(path))[1],
            unit_start_fn=lambda unit: (self.unit_start_calls.append(unit),
                                        self.unit_start_value)[1],
        )


class WatchdogTests(unittest.TestCase):
    def test_healthy_run_is_four_requests_and_nothing_else(self):
        fake = Fake()
        state = fake.make().run()
        self.assertEqual(len(fake.calls), 4)
        self.assertNotIn(watchdog.CONNECTIVITY_URL, [u for u, _ in fake.calls])
        self.assertEqual(fake.restarts, [])
        self.assertEqual(fake.syncs, 0)
        self.assertEqual(state["vpn"]["failures"], 0)
        self.assertEqual(state["panel"]["failures"], 0)
        self.assertTrue(all(timeout <= 5 for _, timeout in fake.calls))
        urls = [u for u, _ in fake.calls]
        self.assertIn("http://127.0.0.1:18095/", urls)
        self.assertNotIn(
            "http://127.0.0.1:18095/example/login", urls,
            "local check must not render a second login",
        )

    def test_local_origin_down_never_restarts_tunnel_or_panel(self):
        fake = Fake()
        fake.local_vpn = 0
        state = watchdog.default_state()
        state["vpn"]["failures"] = 2
        fake.make(state).run()
        self.assertEqual(fake.restarts, [])
        self.assertEqual(fake.syncs, 0)
        self.assertEqual(state["vpn"]["failures"], 0)

    def test_outbound_outage_does_not_churn_hostname(self):
        fake = Fake()
        fake.public_vpn = 530
        fake.gate = 0
        state = watchdog.default_state()
        state["vpn"]["failures"] = 2
        fake.make(state).run()
        self.assertEqual(fake.restarts, [])
        self.assertEqual(fake.syncs, 0)
        self.assertEqual(state["vpn"]["failures"], 3)

    def test_repeated_failure_restarts_only_affected_tunnel_then_syncs(self):
        fake = Fake()
        fake.public_vpn = 502
        state = watchdog.default_state()
        state["vpn"]["failures"] = 2
        fake.make(state).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"])
        self.assertEqual(fake.syncs, 1)
        self.assertEqual(state["vpn"]["failures"], 0)
        self.assertNotIn("sui-panel", fake.restarts)

    def test_cooldown_skips_gate_and_restart(self):
        fake = Fake()
        fake.public_vpn = 502
        state = watchdog.default_state()
        state["vpn"] = {"failures": 3, "last_restart": 999_940}
        fake.make(state, now=1_000_000).run()
        self.assertEqual(fake.restarts, [])
        self.assertNotIn(watchdog.CONNECTIVITY_URL, [u for u, _ in fake.calls])

    def test_panel_off_is_respected(self):
        fake = Fake()
        fake.states["sui-panel-tunnel"] = ("inactive", "disabled")
        fake.make().run()
        self.assertEqual(len(fake.calls), 2)
        self.assertEqual(fake.restarts, [])

    def test_inactive_enabled_tunnel_is_also_left_alone(self):
        fake = Fake()
        fake.states["sui-tunnel"] = ("inactive", "enabled")
        fake.make().run()
        self.assertEqual(fake.restarts, [])
        self.assertEqual(len(fake.calls), 2)

    def test_vpn_404_healthy_and_edge_errors_unhealthy(self):
        for code in (500, 502, 503, 504, 520, 524, 527, 530, 531, 1016, 0, 200, 302):
            with self.subTest(code=code):
                fake = Fake()
                fake.public_vpn = code
                fake.gate = 0
                state = watchdog.default_state()
                state["vpn"]["failures"] = 2
                fake.make(state).run()
                self.assertEqual(state["vpn"]["failures"], 3)
        fake = Fake()
        fake.public_vpn = 404
        state = watchdog.default_state()
        state["vpn"]["failures"] = 2
        fake.make(state).run()
        self.assertEqual(state["vpn"]["failures"], 0)

    def test_log_reading_is_bounded(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "tunnel.log")
            with open(path, "w") as handle:
                handle.write(VPN_URL + "\n")
                handle.write("x" * 4096 + "\n")
            self.assertIsNone(watchdog.tunnel_url(path, tail_bytes=1024))
            with open(path, "a") as handle:
                handle.write("Requesting new quick Tunnel\n" + VPN_NEW + "\n")
            self.assertEqual(
                watchdog.tunnel_url(path, tail_bytes=1024), VPN_NEW
            )

    def test_local_500_is_unhealthy(self):
        fake = Fake(); fake.local_vpn = 500
        state = watchdog.default_state(); state["vpn"]["failures"] = 2
        fake.make(state).run()
        self.assertEqual(fake.restarts, [])
        self.assertEqual(state["vpn"]["failures"], 0)

    def test_cached_url_survives_log_spam_without_restart(self):
        fake = Fake(); fake.urls["vpn.log"] = None
        state = watchdog.default_state(); state["vpn"]["url"] = VPN_URL
        fake.make(state).run()
        self.assertEqual(fake.restarts, [])
        self.assertEqual(state["vpn"]["url"], VPN_URL)
        self.assertIn(VPN_URL + "/", [u for u, _ in fake.calls])

    def test_restart_replaces_stale_cache(self):
        fake = Fake(); fake.urls["vpn.log"] = None; fake.public_vpn = 502
        state = watchdog.default_state()
        state["vpn"].update(failures=2, url=VPN_URL)
        fake.make(state).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"])
        self.assertEqual(state["vpn"]["url"], VPN_NEW)

    def test_slow_restart_without_new_url_clears_stale_cache(self):
        fake = Fake(); fake.urls["vpn.log"] = None; fake.public_vpn = 502
        fake.restart = lambda service: fake.restarts.append(service) or True
        state = watchdog.default_state()
        state["vpn"].update(failures=2, url=VPN_URL)
        fake.make(state).run()
        self.assertEqual(state["vpn"]["url"], "")

    def test_missing_or_invalid_port_skips_only_that_tunnel(self):
        for value in ("", "nope", "0", "70000"):
            with self.subTest(value=value):
                fake = Fake(); env = dict(ENV); env["IN_PORT"] = value
                fake.make(env=env).run()
                self.assertEqual(len(fake.calls), 2)
                self.assertTrue(any("IN_PORT missing or invalid" in x for x in fake.logs))
                self.assertEqual(fake.restarts, [])

    def test_systemctl_show_and_restart_timeouts_differ(self):
        done = mock.Mock(returncode=0, stdout="ActiveState=active\nUnitFileState=enabled\n")
        with mock.patch.object(watchdog.subprocess, "run", return_value=done) as run:
            watchdog.service_state("sui-tunnel")
            self.assertEqual(run.call_args.kwargs["timeout"], 5)
            watchdog.restart_service("sui-tunnel")
            self.assertEqual(run.call_args.kwargs["timeout"], 30)
        # +2s subprocess belt per curl, capped Telegram attempts.
        worst = (2 * 5 + 2 * (watchdog.LOCAL_TIMEOUT + 2 + watchdog.PUBLIC_TIMEOUT + 2)
                 + watchdog.GATE_TIMEOUT + 2 + watchdog.SYSTEMCTL_RESTART_TIMEOUT
                 + 46 + watchdog.SYNC_TIMEOUT
                 + watchdog.MAX_ALERT_ATTEMPTS_PER_RUN * 7)
        self.assertLess(worst, 240)

    def test_state_has_no_hostname_or_secret_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "state.json")
            watchdog.save_state(watchdog.default_state(), path)
            text = Path(path).read_text()
            self.assertNotIn("trycloudflare", text)
            self.assertNotIn("example", text)
            self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")
            state = watchdog.default_state(); state["vpn"]["url"] = VPN_URL
            watchdog.save_state(state, path)
            self.assertEqual(watchdog.load_state(path)["vpn"]["url"], VPN_URL)
            self.assertNotIn("/example/", Path(path).read_text())
            self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")


    def test_alerts_healthy_local_outbound_and_recovery(self):
        fake = Fake(); state = watchdog.default_state()
        fake.make(state, with_alerts=True).run()
        self.assertEqual(fake.alerts, [])
        self.assertEqual(len(fake.calls), 4)
        fake.local_vpn = 0
        fake.make(state, with_alerts=True).run()
        self.assertEqual(fake.alerts, [])
        fake.make(state, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 1)
        fake.make(state, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 1, "down does not repeat")
        fake.local_vpn = 404
        fake.make(state, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 2)
        self.assertIn("recovered", fake.alerts[-1][0])
        self.assertNotIn("trycloudflare", str(fake.alerts))
        self.assertNotIn("/example/", str(fake.alerts))

    def test_outbound_alert_and_alert_failure_never_blocks_restart(self):
        fake = Fake(); fake.public_vpn = 530; fake.gate = 0
        state = watchdog.default_state(); state["vpn"]["failures"] = 2
        fake.make(state, with_alerts=True).run()
        self.assertTrue(any("Outbound network" in x[0] for x in fake.alerts))
        fake = Fake(); fake.public_vpn = 502; fake.alert_error = True
        state = watchdog.default_state(); state["vpn"]["failures"] = 2
        fake.make(state, with_alerts=True).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"])
        self.assertEqual(fake.syncs, 1)

    def test_sync_stale_alert(self):
        import json
        fake = Fake(); state = watchdog.default_state()
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sync-state.json")
            Path(path).write_text(json.dumps({"last_run": 900000, "last_error": None}))
            fake.make(state, with_alerts=True, sync_state_path=path).run()
            fake.make(state, with_alerts=True, sync_state_path=path).run()
        self.assertTrue(any("Subscription sync" in x[0] for x in fake.alerts))


    def test_telegram_failure_retries_next_tick_then_backoff(self):
        fake = Fake(); state = watchdog.default_state(); fake.local_vpn = 0
        fake.alert_result = {"telegram": False}
        fake.make(state, now=1000000, with_alerts=True).run()
        fake.make(state, now=1000120, with_alerts=True).run()
        self.assertEqual(len(fake.alert_attempts), 1)
        self.assertEqual(state["alerts"]["local_vpn"]["pending_kind"], "down")
        fake.make(state, now=1000240, with_alerts=True).run()
        self.assertEqual(len(fake.alert_attempts), 2, "retry on next tick")
        fake.make(state, now=1000360, with_alerts=True).run()
        self.assertEqual(len(fake.alert_attempts), 2, "then bounded backoff")
        fake.alert_result = {"telegram": True}
        fake.make(state, now=1000240 + 600, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 1)
        self.assertEqual(state["alerts"]["local_vpn"]["failed_channels"], [])
        self.assertEqual(state["alerts"]["local_vpn"]["pending_kind"], "")

    def test_recovery_telegram_failure_is_not_lost(self):
        fake = Fake(); state = watchdog.default_state(); fake.local_vpn = 0
        fake.make(state, now=1000000, with_alerts=True).run()
        fake.make(state, now=1000120, with_alerts=True).run()
        fake.local_vpn = 404
        fake.alert_result = {"telegram": False}
        fake.make(state, now=1000240, with_alerts=True).run()
        self.assertEqual(state["alerts"]["local_vpn"]["pending_kind"], "recovered")
        fake.alert_result = {"telegram": True}
        fake.make(state, now=1000360, with_alerts=True).run()
        self.assertIn("recovered", fake.alerts[-1][0])
        self.assertEqual(state["alerts"]["local_vpn"]["pending_kind"], "")

    def test_tunnel_down_reminder_and_recovery_only_when_probed_healthy(self):
        fake = Fake(); fake.public_vpn = 502
        state = watchdog.default_state()
        state["vpn"]["last_restart"] = 999_940  # cooldown: no restart yet
        fake.make(state, now=1_000_000, with_alerts=True).run()
        self.assertEqual(fake.alerts, [], "one failure is not an alert")
        fake.make(state, now=1_000_120, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 1)
        self.assertIn("VPN tunnel down", fake.alerts[0][0])
        fake.make(state, now=1_000_240, with_alerts=True).run()
        self.assertEqual(len(fake.alerts), 1, "down does not repeat")
        # Reminder window, cooldown over: still down, then the restart.
        # A fresh hostname alone must not produce a recovery alert.
        fake.make(state, now=1_000_120 + watchdog.ALERT_REMINDER_SECONDS,
                  with_alerts=True).run()
        self.assertIn("still down", fake.alerts[-1][0])
        self.assertEqual(fake.restarts, ["sui-tunnel"])
        self.assertFalse(any("recovered" in x[0] for x in fake.alerts))
        fake.make(state, now=1_021_840, with_alerts=True).run()
        self.assertFalse(any("recovered" in x[0] for x in fake.alerts),
                         "new hostname still answering 502")
        fake.public_vpn = 404
        fake.make(state, now=1_021_960, with_alerts=True).run()
        self.assertIn("VPN tunnel recovered", fake.alerts[-1][0])
        self.assertNotIn("trycloudflare", str(fake.alerts))

    def test_panel_tunnel_alert_uses_the_existing_probe(self):
        fake = Fake(); fake.public_panel = 502
        state = watchdog.default_state()
        state["panel"]["last_restart"] = 1_000_000
        fake.make(state, now=1_000_000, with_alerts=True).run()
        calls = len(fake.calls)
        fake.make(state, now=1_000_120, with_alerts=True).run()
        self.assertEqual(len(fake.calls) - calls, 4, "no extra requests")
        self.assertTrue(any("Panel tunnel down" in x[0] for x in fake.alerts))

    def test_pending_recovery_superseded_if_unhealthy_again(self):
        fake = Fake(); fake.public_vpn = 502
        state = watchdog.default_state()
        fake.make(state, now=1_000_000, with_alerts=True).run()
        fake.make(state, now=1_000_120, with_alerts=True).run()
        fake.public_vpn = 404
        fake.alert_result = {"telegram": False}
        fake.make(state, now=1_000_240, with_alerts=True).run()
        self.assertEqual(state["alerts"]["tunnel_vpn"]["pending_kind"],
                         "recovered")
        fake.public_vpn = 502
        fake.alert_result = {"telegram": True}
        fake.make(state, now=1_000_360, with_alerts=True).run()
        self.assertFalse(any("recovered" in x[0] for x in fake.alerts),
                         "stale recovery never lands in a live outage")
        self.assertTrue(state["alerts"]["tunnel_vpn"]["down"])
        fake.public_vpn = 404
        fake.make(state, now=1_000_480, with_alerts=True).run()
        self.assertIn("recovered", fake.alerts[-1][0])

    def test_undelivered_down_produces_no_orphan_recovery(self):
        fake = Fake(); fake.public_vpn = 502
        fake.alert_result = {"telegram": False}
        state = watchdog.default_state()
        fake.make(state, now=1_000_000, with_alerts=True).run()
        fake.make(state, now=1_000_120, with_alerts=True).run()
        self.assertEqual(state["alerts"]["tunnel_vpn"]["pending_kind"], "down")
        fake.public_vpn = 404
        fake.alert_result = {"telegram": True}
        fake.make(state, now=1_000_240, with_alerts=True).run()
        self.assertEqual(fake.alerts, [])
        self.assertFalse(state["alerts"]["tunnel_vpn"]["notified"])

    def test_new_request_marker_without_url_ignores_cached_old_url(self):
        fake = Fake(); fake.urls["vpn.log"] = None
        fake.awaiting.add("vpn.log")
        state = watchdog.default_state(); state["vpn"]["url"] = VPN_URL
        fake.make(state).run()
        self.assertNotIn(VPN_URL + "/", [u for u, _ in fake.calls])
        self.assertEqual(state["vpn"]["url"], "")
        self.assertEqual(state["vpn"]["failures"], 1)

    def test_any_http_answer_proves_outbound_connectivity(self):
        for gate in (403, 429, 302, 500):
            with self.subTest(gate=gate):
                fake = Fake(); fake.public_vpn = 502; fake.gate = gate
                state = watchdog.default_state(); state["vpn"]["failures"] = 2
                fake.make(state).run()
                self.assertEqual(fake.restarts, ["sui-tunnel"])

    def test_corrupt_typed_state_never_kills_recovery(self):
        import json
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "state.json")
            Path(path).write_text(json.dumps({
                "vpn": {"failures": "bad", "last_restart": [], "url": 7},
                "alerts": {"local_vpn": {"down": "false", "last_alert": "x",
                                         "pending_kind": "bogus",
                                         "notified": "yes", "failures": {}},
                           "sync": {"down": True, "last_alert": 123}}}))
            state = watchdog.load_state(path)
            self.assertEqual(state["vpn"]["failures"], 0)
            self.assertFalse(state["alerts"]["local_vpn"]["down"])
            self.assertEqual(state["alerts"]["local_vpn"]["pending_kind"], "")
            self.assertTrue(state["alerts"]["sync"]["notified"],
                            "pre-notified state: last_alert means told")
            sync_path = os.path.join(tmp, "sync-state.json")
            for doc in ({"last_run": {"x": 1}, "last_error": []}, [1, 2]):
                Path(sync_path).write_text(json.dumps(doc))
                Fake().make(with_alerts=True, sync_state_path=sync_path).run()

    def test_alerts_enabled_mid_outage_still_get_the_down(self):
        fake = Fake(); fake.public_vpn = 502
        state = watchdog.default_state()
        fake.make(state, now=1_000_000).run()
        fake.make(state, now=1_000_120).run()
        fake.make(state, now=1_000_240, with_alerts=True).run()
        self.assertTrue(any("VPN tunnel down" in x[0] for x in fake.alerts))

    def test_probe_is_hard_bounded_including_dns_and_secret_off_argv(self):
        import subprocess as sp
        done = mock.Mock(stdout="404", returncode=0)
        with mock.patch.object(watchdog.subprocess, "run", return_value=done) as run:
            self.assertEqual(watchdog.http_status(
                "https://x.trycloudflare.com/example/login", 5), 404)
        argv = run.call_args.args[0]
        self.assertEqual(argv[0], "curl")
        self.assertIn("--max-time", argv)  # covers DNS, unlike urllib
        self.assertNotIn("example", " ".join(argv), "secret path off argv")
        self.assertIn("example", run.call_args.kwargs["input"])
        self.assertEqual(run.call_args.kwargs["timeout"], 7)
        with mock.patch.object(watchdog.subprocess, "run",
                               side_effect=sp.TimeoutExpired("curl", 7)):
            self.assertEqual(watchdog.http_status("https://x.example/", 5), 0)

    def test_hanging_curl_is_killed_by_subprocess_belt(self):
        import time
        with tempfile.TemporaryDirectory() as tmp:
            fake_curl = Path(tmp) / "curl"
            fake_curl.write_text(f"#!{sys.executable}\nimport time; time.sleep(30)\n"); fake_curl.chmod(0o755)
            started = time.monotonic()
            with mock.patch.dict(os.environ, {"PATH": tmp}):
                self.assertEqual(watchdog.http_status("https://x.example/", 1), 0)
            self.assertLess(time.monotonic() - started, 6)

    def test_failure_counter_survives_kill_during_alert(self):
        fake = Fake(); fake.public_vpn = 530; fake.gate = 0
        state = watchdog.default_state(); state["vpn"]["failures"] = 2
        state["alerts"]["tunnel_vpn"]["failures"] = 1
        fake.alert = lambda *a: (_ for _ in ()).throw(KeyboardInterrupt())
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "state.json")
            wd = fake.make(state, with_alerts=True,
                           state_saver=lambda st: watchdog.save_state(st, path))
            wd.alert_fn = fake.alert
            with self.assertRaises(KeyboardInterrupt):
                wd.run()
            saved = watchdog.load_state(path)
        self.assertEqual(saved["vpn"]["failures"], 3,
                         "counter persisted before notification")
        self.assertEqual(saved["alerts"]["outbound"]["pending_kind"], "down")

    def test_tunnel_not_found_parser_safeguards(self):
        line = ("2026-12-12T16:3{}:00Z ERR Register tunnel error "
                'error="Unauthorized: Tunnel not found"\n')
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "t.log")
            Path(path).write_text("".join(line.format(i) for i in range(2)))
            self.assertIsNone(watchdog.tunnel_not_found_at(path), "too few")
            Path(path).write_text(line.format(0) * 4)
            self.assertIsNone(watchdog.tunnel_not_found_at(path),
                              "one startup instant is not repeated")
            Path(path).write_text("".join(line.format(i) for i in range(4)))
            self.assertIsNotNone(watchdog.tunnel_not_found_at(path))
            with open(path, "a") as h:
                h.write("2026-12-12T16:40:00Z INF Registered tunnel connection\n")
            self.assertIsNone(watchdog.tunnel_not_found_at(path),
                              "registration after rejections wins")
            with open(path, "a") as h:
                h.write("Requesting new quick Tunnel\n")
            self.assertIsNone(watchdog.tunnel_not_found_at(path),
                              "old segment ignored")

    def test_recent_tunnel_not_found_restarts_at_once_without_gate(self):
        fake = Fake(); fake.public_vpn = 530; fake.gate = 0
        fake.not_found["vpn.log"] = 1_000_000 - 120
        fake.make(now=1_000_000).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"])
        self.assertEqual(fake.syncs, 1)
        self.assertNotIn(watchdog.CONNECTIVITY_URL, [u for u, _ in fake.calls],
                         "recent rejection proves Cloudflare was reached")

    def test_old_tunnel_not_found_no_churn_then_recovers_when_network_returns(self):
        fake = Fake(); fake.public_vpn = 530; fake.gate = 0
        fake.not_found["vpn.log"] = 1_000_000 - 7200
        state = watchdog.default_state()
        fake.make(state, now=1_000_000).run()
        self.assertEqual(fake.restarts, [], "true outbound outage: no churn")
        self.assertEqual(state["vpn"]["failures"], 3, "threshold kept")
        fake.gate = 200
        fake.make(state, now=1_000_120).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"],
                         "first tick after network returns")

    def test_healthy_run_reads_no_dead_log_and_writes_no_state(self):
        fake = Fake(); state = watchdog.default_state()
        state["vpn"].update(url=VPN_URL, url_at=999_000)
        state["panel"].update(url=PANEL_URL, url_at=999_000)
        fake.make(state, state_saver=fake.saves.append).run()
        self.assertEqual(fake.not_found_calls, [])
        self.assertEqual(fake.saves, [])
        self.assertEqual(len(fake.calls), 4)

    def test_alert_attempts_capped_per_run(self):
        fake = Fake(); fake.alert_result = {"telegram": False}
        state = watchdog.default_state()
        for key in watchdog.ALERT_COMPONENTS:
            state["alerts"][key].update(down=True, pending_kind="down",
                                        pending_title=key, failures=2)
        fake.local_vpn = 0; fake.local_panel = 0
        fake.make(state, with_alerts=True).run()
        self.assertLessEqual(len(fake.alert_attempts),
                             watchdog.MAX_ALERT_ATTEMPTS_PER_RUN)

    def test_real_curl_loopback_status_redirect_and_oversize(self):
        import threading
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/redir":
                    self.send_response(302); self.send_header("Location", "/")
                    self.end_headers(); return
                body = b"x" * 5000
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers(); self.wfile.write(body)
            def log_message(self, *a): pass
        srv = HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            base = f"http://127.0.0.1:{srv.server_port}"
            self.assertEqual(watchdog.http_status(base + "/", 5), 200)
            self.assertEqual(watchdog.http_status(base + "/redir", 5), 302)
        finally:
            srv.shutdown()

    def test_state_write_error_does_not_abort_restart(self):
        fake = Fake(); fake.public_vpn = 502
        state = watchdog.default_state(); state["vpn"]["failures"] = 2
        def bad(_st): raise OSError("disk full")
        fake.make(state, state_saver=bad).run()
        self.assertEqual(fake.restarts, ["sui-tunnel"])

    def test_rotated_truncated_logs_use_the_cache_without_restart(self):
        # Real files and the real marker-aware parser: logrotate
        # copytruncate empties both logs of two healthy tunnels.
        with tempfile.TemporaryDirectory() as tmp:
            vpn_log = os.path.join(tmp, "tunnel.log")
            panel_log = os.path.join(tmp, "panel-tunnel.log")
            for path in (vpn_log, panel_log):
                with open(path, "w"):
                    pass
            fake = Fake()
            state = watchdog.default_state()
            state["vpn"]["url"] = VPN_URL
            state["panel"]["url"] = PANEL_URL
            wd = fake.make(state)
            wd.tunnel_log, wd.panel_log = vpn_log, panel_log
            wd.url_state_fn = watchdog.tunnel_url_state
            wd.run()
            self.assertEqual(fake.restarts, [])
            self.assertEqual(fake.syncs, 0)
            self.assertIn(VPN_URL + "/", [u for u, _ in fake.calls])
            self.assertEqual(state["vpn"]["url"], VPN_URL)

    def test_newer_sync_cache_beats_dead_watchdog_cache(self):
        # Tunnel restarted to B, sync confirmed B, watchdog missed it,
        # log rotated: probing dead A must not restart healthy B.
        with tempfile.TemporaryDirectory() as tmp:
            sync_path = os.path.join(tmp, "sync-state.json")
            with open(sync_path, "w") as f:
                json.dump({"vpn_host": "vpn-new-example.trycloudflare.com",
                           "vpn_host_at": 999_990, "last_run": 999_990}, f)
            fake = Fake(); fake.urls["vpn.log"] = None
            state = watchdog.default_state()
            state["vpn"].update(url=VPN_URL, url_at=999_000)
            fake.make(state, sync_state_path=sync_path).run()
            urls = [u for u, _ in fake.calls]
            self.assertIn(VPN_NEW + "/", urls)
            self.assertNotIn(VPN_URL + "/", urls)
            self.assertEqual(fake.restarts, [])
            self.assertEqual(state["vpn"]["url_at"], 999_990)

    def test_unit_start_guard_and_legacy_cache(self):
        fake = Fake(); fake.urls["vpn.log"] = None
        fake.unit_start_value = 999_990
        state = watchdog.default_state()
        state["vpn"].update(url=VPN_URL, url_at=999_000)
        fake.make(state).run()
        self.assertNotIn(VPN_URL + "/", [u for u, _ in fake.calls])
        self.assertEqual(state["vpn"]["url"], "")
        # Legacy untimestamped: kept, and no systemctl call at all.
        fake = Fake(); fake.urls["vpn.log"] = None
        fake.unit_start_value = 999_990
        state = watchdog.default_state(); state["vpn"]["url"] = VPN_URL
        fake.make(state).run()
        self.assertIn(VPN_URL + "/", [u for u, _ in fake.calls])
        self.assertEqual(fake.unit_start_calls, [])

    def test_healthy_log_path_makes_no_fallback_calls(self):
        fake = Fake()
        fake.make().run()
        self.assertEqual(fake.unit_start_calls, [])
        self.assertEqual(len(fake.calls), 4)

if __name__ == "__main__":
    unittest.main(verbosity=2)
