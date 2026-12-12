#!/usr/bin/env python3
"""sui_setup tests: an existing inbound/client must match state.env.

The panel API is stubbed; no network. Fixtures are obviously synthetic.
"""
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import sui_setup  # noqa: E402

UUID = "00000000-0000-4000-8000-000000000001"
OTHER = "00000000-0000-4000-8000-000000000002"
ENV = {"PANEL_USER": "example-user", "PANEL_PASS": "example-pass",
       "WS_PATH": "/example-ws", "CLIENT_UUID": UUID,
       "CLIENT_NAME": "client-one", "PANEL_BASE_PATH": "/example/",
       "PANEL_PORT": "18095", "IN_PORT": "18087"}
INBOUND = {"id": 1, "type": "vless", "tag": sui_setup.TAG, "enable": True,
           "listen": "127.0.0.1", "listen_port": 18087,
           "transport": {"type": "ws", "path": "/example-ws"}}


class FakePanel:
    def __init__(self, inbounds, clients):
        self.inbounds, self.clients, self.posts = inbounds, clients, []

    def open(self, req, timeout=None):
        path = req.full_url
        if path.endswith("/login"):
            doc = {"success": True}
        elif path.endswith("/inbounds"):
            doc = {"success": True, "obj": {"inbounds": self.inbounds}}
        elif path.endswith("/clients"):
            doc = {"success": True, "obj": {"clients": self.clients}}
        else:
            self.posts.append(path)
            doc = {"success": True}
        return io.BytesIO(json.dumps(doc).encode())


class SetupTests(unittest.TestCase):
    def run_main(self, panel, env=None, db=None):
        out = io.StringIO()
        missing = os.path.join(tempfile.gettempdir(),
                               "filtersui-no-such-s-ui.db")
        with mock.patch.object(sui_setup, "load_state",
                               return_value=dict(ENV if env is None else env)), \
                mock.patch.object(sui_setup, "DB", db or missing), \
                mock.patch.object(sui_setup.urllib.request, "build_opener",
                                  return_value=panel), \
                mock.patch("sys.stdout", out):
            return sui_setup.main(), out.getvalue()

    def make_db(self, rows):
        handle, path = tempfile.mkstemp(suffix=".db")
        os.close(handle)
        self.addCleanup(os.unlink, path)
        con = sqlite3.connect(path)
        con.execute("CREATE TABLE clients (name, config)")
        con.executemany("INSERT INTO clients VALUES (?, ?)", rows)
        con.commit()
        con.close()
        return path

    def test_ports_are_validated(self):
        for key, value in (("PANEL_PORT", "abc"), ("PANEL_PORT", "0"),
                           ("PANEL_PORT", "70000"), ("IN_PORT", "abc")):
            with self.subTest(key=key, value=value):
                env = dict(ENV, **{key: value})
                with self.assertRaises(ValueError):
                    (sui_setup.panel_port if key == "PANEL_PORT"
                     else sui_setup.inbound_port)(env)
                code, out = self.run_main(FakePanel([], []), env)
                self.assertEqual(code, 1)
                self.assertIn(key, out)
        self.assertEqual(sui_setup.panel_port({}), 2095)

    def test_inbound_shapes_and_mismatches(self):
        self.assertEqual(
            sui_setup.inbound_mismatches(INBOUND, ENV, "/example-ws"), [])
        nested = {"id": 1, "type": "vless", "tag": sui_setup.TAG,
                  "options": json.dumps(
                      {"listen": "127.0.0.1", "listen_port": 18087,
                       "transport": {"type": "ws", "path": "/example-ws"}})}
        self.assertEqual(
            sui_setup.inbound_mismatches(nested, ENV, "/example-ws"), [])
        for change in ({"listen_port": 9999}, {"listen": "0.0.0.0"},
                       {"type": "trojan"}, {"enable": False},
                       {"transport": {"type": "ws", "path": "/other"}},
                       {"transport": {"type": "tcp", "path": "/example-ws"}}):
            with self.subTest(change=change):
                problems = sui_setup.inbound_mismatches(
                    {**INBOUND, **change}, ENV, "/example-ws")
                self.assertTrue(problems)
                self.assertNotIn("/example-ws", " ".join(problems),
                                 "the WS path is never printed")

    def test_mismatched_inbound_fails_loudly_and_changes_nothing(self):
        panel = FakePanel([{**INBOUND, "listen_port": 9999}], [])
        code, out = self.run_main(panel)
        self.assertEqual(code, 1)
        self.assertIn("listen_port", out)
        self.assertIn("Nothing was changed", out)
        self.assertEqual(panel.posts, [])

    def test_mismatched_client_uuid_fails_without_printing_it(self):
        panel = FakePanel([INBOUND], [{"name": "client-one", "config":
                                       {"vless": {"uuid": OTHER}}}])
        code, out = self.run_main(panel)
        self.assertEqual(code, 1)
        self.assertIn("different VLESS UUID", out)
        self.assertNotIn(OTHER, out)
        self.assertNotIn(UUID, out)
        self.assertEqual(panel.posts, [])

    def test_existing_client_without_uuid_fails_and_changes_nothing(self):
        for config in (None, {}, "", "not json", {"vless": {}},
                       {"vless": {"uuid": ""}}, {"vless": {"uuid": 123}}):
            with self.subTest(config=config):
                panel = FakePanel([INBOUND], [{"name": "client-one",
                                               "config": config}])
                code, out = self.run_main(panel)
                self.assertEqual(code, 1)
                self.assertIn("no readable VLESS UUID", out)
                self.assertIn("Nothing was changed", out)
                self.assertEqual(panel.posts, [])

    def test_bytes_config_decodes_strictly(self):
        client = {"name": "client-one",
                  "config": json.dumps({"vless": {"uuid": UUID}}).encode()}
        self.assertEqual(sui_setup.client_uuid(client), UUID)
        self.assertEqual(sui_setup._json_dict(b"\xff\xfe{}"), {})
        self.assertEqual(sui_setup._json_dict(b"not json"), {})

    def test_api_without_config_verifies_blob_database(self):
        # Live shape: GET /clients omits config; SQLite holds BLOB JSON.
        config = json.dumps({"vless": {"uuid": UUID}}).encode()
        db = self.make_db([("client-one", config)])
        con = sqlite3.connect(db)
        self.assertEqual(con.execute(
            "SELECT typeof(config) FROM clients").fetchone()[0], "blob")
        con.close()
        panel = FakePanel([INBOUND], [{"name": "client-one", "enable": True}])
        code, out = self.run_main(panel, db=db)
        self.assertEqual(code, 0, out)
        self.assertEqual(panel.posts, [])
        # TEXT storage works too.
        panel = FakePanel([INBOUND], [{"name": "client-one", "config": None}])
        code, out = self.run_main(
            panel, db=self.make_db([("client-one", config.decode())]))
        self.assertEqual(code, 0, out)

    def test_api_without_config_database_failures_change_nothing(self):
        good = json.dumps({"vless": {"uuid": UUID}}).encode()
        cases = {
            "missing database": None,
            "missing row": self.make_db([("someone-else", good)]),
            "mismatch": self.make_db([("client-one", json.dumps(
                {"vless": {"uuid": OTHER}}).encode())]),
            "invalid json": self.make_db([("client-one", b"not json")]),
            "invalid utf-8": self.make_db([("client-one", b"\xff\xfe{}")]),
            "duplicate name": self.make_db(
                [("client-one", good), ("client-one", good)]),
        }
        for label, db in cases.items():
            with self.subTest(label=label):
                panel = FakePanel([INBOUND], [{"name": "client-one"}])
                code, out = self.run_main(panel, db=db)
                self.assertEqual(code, 1, out)
                self.assertIn("Nothing was changed", out)
                self.assertNotIn(UUID, out)
                self.assertNotIn(OTHER, out)
                self.assertEqual(panel.posts, [])

    def test_present_api_mismatch_is_not_overridden_by_database(self):
        db = self.make_db([("client-one",
                            json.dumps({"vless": {"uuid": UUID}}).encode())])
        panel = FakePanel([INBOUND], [{"name": "client-one", "config":
                                       {"vless": {"uuid": OTHER}}}])
        code, out = self.run_main(panel, db=db)
        self.assertEqual(code, 1)
        self.assertIn("different VLESS UUID", out)
        self.assertEqual(panel.posts, [])

    def test_configless_other_client_holding_uuid_blocks_duplicate(self):
        db = self.make_db([("someone-else",
                            json.dumps({"vless": {"uuid": UUID}}).encode())])
        panel = FakePanel([INBOUND], [{"name": "someone-else"}])
        code, out = self.run_main(panel, db=db)
        self.assertEqual(code, 1)
        self.assertIn("differently named", out)
        self.assertNotIn(UUID, out)
        self.assertEqual(panel.posts, [])
        # A different credential in the DB does not block creation.
        db = self.make_db([("someone-else",
                            json.dumps({"vless": {"uuid": OTHER}}).encode())])
        panel = FakePanel([INBOUND], [{"name": "someone-else"}])
        code, out = self.run_main(panel, db=db)
        self.assertEqual(code, 0, out)
        self.assertEqual(len(panel.posts), 1)

    def test_matching_existing_setup_is_idempotent(self):
        panel = FakePanel([INBOUND], [{"name": "client-one", "config":
                                       json.dumps({"vless": {"uuid": UUID}})}])
        code, out = self.run_main(panel)
        self.assertEqual(code, 0)
        self.assertEqual(panel.posts, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
