#!/usr/bin/env python3
import json, os, sys, tempfile, unittest
from pathlib import Path
from unittest import mock
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import alerts

CONFIG = {"enabled": True, "label": "example",
          "telegram_token": "test-token", "telegram_chat_id": "123"}

class Response:
    status = 200
    def __enter__(self): return self
    def __exit__(self, *a): pass
    def read(self, n): return b"{}"

class AlertTests(unittest.TestCase):
    def test_telegram_stub_and_failure(self):
        calls = []
        def opener(req, timeout):
            calls.append((req.full_url, json.loads(req.data), timeout)); return Response()
        self.assertTrue(alerts.send_telegram(CONFIG, "down", opener))
        self.assertEqual(calls[0][1]["chat_id"], "123")
        self.assertEqual(calls[0][2], alerts.TIMEOUT)
        with mock.patch.object(alerts, "send_telegram", side_effect=RuntimeError):
            self.assertEqual(alerts.send_alert("s", "t", CONFIG), {"telegram": False})
        self.assertNotIn("test-token", alerts.status_text(CONFIG))

    def test_metadata_no_alerts_unchanged_and_telegram_secret_binding(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "state.env"); state.write_text("SUB_SECRET=example-credential-1\n")
            meta = Path(tmp, "meta.json"); missing = Path(tmp, "missing.json")
            alerts.worker_metadata(str(meta), "ns-example", str(state), str(missing))
            doc = json.loads(meta.read_text())
            self.assertEqual([b["name"] for b in doc["bindings"]], ["SUB_KV", "SUB_SECRET"])
            config = Path(tmp, "alerts.json"); alerts.save_config(CONFIG, str(config))
            self.assertEqual(oct(config.stat().st_mode & 0o777), "0o600")
            alerts.worker_metadata(str(meta), "ns-example", str(state), str(config))
            doc = json.loads(meta.read_text())
            kinds = {b["name"]: b["type"] for b in doc["bindings"]}
            self.assertEqual(kinds["ALERT_TELEGRAM_TOKEN"], "secret_text")
            self.assertEqual(kinds["SUB_SECRET"], "secret_text",
                             "the subscription secret is never plain_text")
            self.assertEqual(oct(meta.stat().st_mode & 0o777), "0o600")
            self.assertEqual(kinds["ALERTS_ENABLED"], "plain_text")

    def test_corrupt_typed_config_and_private_atomic_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp, "alerts.json")
            config.write_text(json.dumps({"enabled": "yes", "label": [],
                                          "telegram_token": 7,
                                          "telegram_chat_id": 123}))
            loaded = alerts.load_config(str(config))
            self.assertEqual(loaded, {"enabled": False, "label": "",
                                      "telegram_token": "",
                                      "telegram_chat_id": "123"})
            config.write_text("[1, 2]")
            self.assertIsNone(alerts.load_config(str(config)))
            for target in (config, Path(tmp, "meta.json")):
                stale = Path(f"{target}.tmp.{os.getpid()}")
                stale.write_text("stale"); stale.chmod(0o644)
            alerts.save_config(CONFIG, str(config))
            state = Path(tmp, "state.env"); state.write_text("SUB_SECRET=example-credential-1\n")
            alerts.worker_metadata(str(Path(tmp, "meta.json")), "ns-example",
                                   str(state), str(config))
            for target in (config, Path(tmp, "meta.json")):
                self.assertEqual(oct(target.stat().st_mode & 0o777), "0o600")

    def test_installer_cron_backup_and_uninstall(self):
        text = Path(__file__).with_name("..").joinpath("install.sh").resolve().read_text()
        self.assertIn('/schedules" "${body}"', text)
        self.assertIn('"*/2 * * * *"', text)
        self.assertIn("cmd_alerts_setup", text)
        self.assertIn("alerts-status", text)
        self.assertIn("schedules\" '[]'", text)
        self.assertIn("files+=(alerts.json)", text)
        self.assertIn('chmod 600 "${DIR}/alerts.json"', text)
        self.assertIn('rm -rf "${DIR}"', text)

if __name__ == "__main__":
    unittest.main(verbosity=2)
