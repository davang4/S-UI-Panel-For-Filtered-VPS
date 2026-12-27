#!/usr/bin/env python3
"""Tests for sync.py — run from the repo root:  python3 tests/test_sync.py

Covers the behaviours added 2026-11-25: panel routing merged from all
three panel sources (subJsonExt, subJson, config) with no Iran gate;
secrets masked in journal lines; Cloudflare calls retried with
backoff; every run records last_run + last_error in sync-state.json.
No network access: the Cloudflare API is stubbed out.
"""
import io
import json
import os
import sqlite3
import sys
import tempfile
import time
import unittest
import urllib.error

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import sync  # noqa: E402

UUID1 = "00000000-0000-4000-8000-000000000001"
UUID2 = "00000000-0000-4000-8000-000000000002"
UUID3 = "00000000-0000-4000-8000-000000000003"


def make_env(tmp):
    """A fake install dir with a DB (two clients + routing settings),
    a tunnel log, and a state.env. Module paths are pointed at it."""
    dbdir = os.path.join(tmp, "db")
    os.makedirs(dbdir, exist_ok=True)
    db = os.path.join(dbdir, "s-ui.db")
    con = sqlite3.connect(db)
    con.execute("CREATE TABLE clients "
                "(name TEXT, enable INTEGER, config TEXT, volume INTEGER,"
                " expiry INTEGER, up INTEGER, down INTEGER)")
    for name, uuid in (("client-one", UUID1), ("client-two", UUID2)):
        con.execute("INSERT INTO clients VALUES (?,?,?,?,?,?,?)",
                    (name, 1, json.dumps({"vless": {"uuid": uuid}}),
                     0, 0, 0, 0))
    con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
    con.commit()
    con.close()
    with open(os.path.join(tmp, "tunnel.log"), "w") as f:
        f.write("Requesting new quick Tunnel\n"
                "https://vpn-example.trycloudflare.com\n")
    with open(os.path.join(tmp, "panel-tunnel.log"), "w") as f:
        f.write("Requesting new quick Tunnel\n"
                "https://panel-example.trycloudflare.com\n")
    with open(os.path.join(tmp, "state.env"), "w") as f:
        f.write("CF_API_TOKEN=example-credential-2\n"
                "CF_ACCOUNT_ID=acct1\n"
                "KV_NAMESPACE_ID=ns1\n"
                "CLIENT_UUID=%s\n" % UUID1)
    sync.DIR = tmp
    sync.STATE = os.path.join(tmp, "state.env")
    sync.DB = db
    sync.TLOG = os.path.join(tmp, "tunnel.log")
    sync.PTLOG = os.path.join(tmp, "panel-tunnel.log")
    sync.HASHFILE = os.path.join(tmp, "sync-state.json")
    sync.LOCKFILE = os.path.join(tmp, "sync.lock")
    sync.WATCHDOG_STATE = os.path.join(tmp, "watchdog-state.json")
    sync._unit_start = lambda unit: None
    return db


class RoutingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.db = make_env(self.tmp)

    def set_settings(self, **kw):
        con = sqlite3.connect(self.db)
        con.execute("DELETE FROM settings")
        for k, v in kw.items():
            con.execute("INSERT INTO settings VALUES (?, ?)",
                        (k, json.dumps(v)))
        con.commit()
        con.close()

    def test_merges_all_three_sources(self):
        self.set_settings(
            subJsonExt={"rules": [{"domain_suffix": ["ads.example"],
                                   "outbound": "block"}],
                        "final": "proxy"},
            subJson={"rules": [{"domain_suffix": ["tpl.example"],
                                "outbound": "direct"}]},
            config={"route": {"rules": [{"domain_suffix": ["core.example"],
                                         "outbound": "direct"}]},
                    "dns": {"servers": [{"tag": "c", "type": "https",
                                          "server": "1.1.1.1"}]}})
        routes, source = sync.read_panel_routes()
        self.assertEqual(source, "subJsonExt+subJson+config")
        self.assertEqual([r["domain_suffix"][0] for r in routes["rules"]],
                         ["ads.example", "tpl.example", "core.example"])
        self.assertEqual(routes["final"], "proxy")
        self.assertEqual(routes["dns"]["servers"][0]["tag"], "c")

    def test_config_only_without_iran_mention_still_flows(self):
        # The old Iran gate is gone: any core-config routing applies.
        self.set_settings(
            config={"route": {"rules": [{"domain_suffix": ["ads.example"],
                                         "outbound": "block"}]}})
        routes, source = sync.read_panel_routes()
        self.assertEqual(source, "config")
        self.assertEqual(len(routes["rules"]), 1)

    def test_single_value_priority(self):
        self.set_settings(
            subJsonExt={"dns": {"servers": [{"tag": "ext"}]}},
            config={"dns": {"servers": [{"tag": "core"}]}})
        routes, _ = sync.read_panel_routes()
        self.assertEqual(routes["dns"]["servers"][0]["tag"], "ext")

    def test_no_routing(self):
        self.set_settings()
        routes, source = sync.read_panel_routes()
        self.assertIsNone(routes)
        self.assertIsNone(source)

    def make_1_7_tables(self):
        """The real s-ui 1.7.0 schema (database/model/routing.go):
        route_rules/dns_rules(id,name,position,rule) and
        dns_servers(id,type,tag,options); no enabled column."""
        con = sqlite3.connect(self.db)
        con.execute("CREATE TABLE route_rules (id INTEGER PRIMARY KEY "
                    "AUTOINCREMENT, name TEXT, position INTEGER NOT NULL "
                    "DEFAULT 0, rule BLOB)")
        con.execute("CREATE TABLE dns_rules (id INTEGER PRIMARY KEY "
                    "AUTOINCREMENT, name TEXT, position INTEGER NOT NULL "
                    "DEFAULT 0, rule BLOB)")
        con.execute("CREATE TABLE dns_servers (id INTEGER PRIMARY KEY "
                    "AUTOINCREMENT, type TEXT, tag TEXT UNIQUE, "
                    "options BLOB)")
        con.commit()
        con.close()

    def test_sui_1_7_routing_tables(self):
        self.make_1_7_tables()
        con = sqlite3.connect(self.db)
        # Inserted out of order: position, then id, is the rule order.
        con.executemany(
            "INSERT INTO route_rules (id,name,position,rule) VALUES (?,?,?,?)",
            [(10, "second", 1, sqlite3.Binary(json.dumps(
                {"domain_suffix": ["second.example"],
                 "outbound": "direct"}).encode())),
             (11, "first", 0, json.dumps(
                 {"domain_suffix": ["first.example"],
                  "outbound": "proxy", "name": "metadata",
                  "id": 99, "stamp": "x"})),
             (13, "logical", 3, json.dumps(
                 {"type": "logical", "mode": "and",
                  "rules": [{"domain_suffix": ["nested.example"],
                             "name": "metadata", "stamp": "z"}],
                  "outbound": "direct"})),
             (12, "disabled", 2, json.dumps(
                 {"domain_suffix": ["off.example"], "outbound": "direct",
                  "enabled": "false"}))])
        con.executemany(
            "INSERT INTO dns_rules (id,name,position,rule) VALUES (?,?,?,?)",
            [(20, "iran", 1, json.dumps(
                {"domain_suffix": [".ir"], "action": "route",
                 "server": "local"})),
             (21, "ads", 0, json.dumps(
                {"domain_suffix": ["ads.example"], "action": "reject"}))])
        con.executemany(
            "INSERT INTO dns_servers (id,type,tag,options) VALUES (?,?,?,?)",
            [(30, "local", "local", "{}"),
             (31, "https", "public", sqlite3.Binary(json.dumps(
                 {"server": "1.1.1.1", "detour": "proxy",
                  "id": 7, "stamp": "y", "type": "udp",
                  "tag": "stale"}).encode()))])
        con.commit()
        con.close()
        self.set_settings(
            subJsonExt={"rules": [{"domain_suffix": ["ext.example"],
                                   "outbound": "block"}]},
            config={
                "dns": {"final": "public", "strategy": "prefer_ipv4",
                        "servers": [{"tag": "stale"}],
                        "rules": [{"domain": ["stale.example"]}]},
                "route": {"final": "direct",
                          "default_domain_resolver": "local",
                          "rule_set": [{"tag": "geo", "type": "remote",
                                        "url": "https://example.com/g.srs"}],
                          "rules": [{"domain": ["stale.example"]}]}})
        routes, source = sync.read_panel_routes()
        self.assertEqual(source, "subJsonExt+config/routing-tables")
        self.assertEqual(
            [r.get("domain_suffix", [None])[0] for r in routes["rules"]],
            ["ext.example", "first.example", "second.example", None])
        self.assertNotIn("name", routes["rules"][1])
        self.assertNotIn("id", routes["rules"][1])
        self.assertNotIn("stamp", routes["rules"][1])
        self.assertEqual(routes["rules"][3]["rules"],
                         [{"domain_suffix": ["nested.example"]}])
        self.assertEqual(routes["default_domain_resolver"], "local")
        self.assertEqual(routes["rule_set"][0]["tag"], "geo")
        # Route final stays unsynced, as before 1.7.0: the worker
        # always keeps the proxy final.
        self.assertNotIn("final", routes)
        self.assertEqual(routes["dns"]["final"], "public")
        self.assertEqual(routes["dns"]["strategy"], "prefer_ipv4")
        self.assertEqual(
            [s["tag"] for s in routes["dns"]["servers"]],
            ["local", "public"])
        public = routes["dns"]["servers"][1]
        self.assertEqual(public["type"], "https")
        self.assertEqual(public["server"], "1.1.1.1")
        self.assertNotIn("id", public)
        self.assertNotIn("stamp", public)
        self.assertEqual(
            [r["domain_suffix"][0] for r in routes["dns"]["rules"]],
            ["ads.example", ".ir"])

    def test_sui_1_7_empty_tables_replace_stale_base_lists(self):
        self.make_1_7_tables()
        self.set_settings(config={
            "dns": {"final": "public",
                    "servers": [{"tag": "stale"}],
                    "rules": [{"domain": ["stale.example"]}]},
            "route": {"rules": [{"domain": ["stale.example"]}]}})
        routes, source = sync.read_panel_routes()
        self.assertEqual(source, "config/routing-tables")
        self.assertEqual(routes, {"dns": {"final": "public"}})

    def test_sui_1_7_read_error_is_not_no_routing(self):
        self.make_1_7_tables()
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO route_rules (name,position,rule) "
                    "VALUES ('bad',0,'not json')")
        con.commit()
        con.close()
        routes, source, error = sync._read_panel_routes()
        self.assertIsNone(routes)
        self.assertIsNone(source)
        self.assertIn("route_rules", error)

    def test_sui_1_7_partial_tables_are_an_error(self):
        con = sqlite3.connect(self.db)
        con.execute("CREATE TABLE route_rules (id INTEGER, name TEXT, "
                    "position INTEGER, rule BLOB)")
        con.commit()
        con.close()
        routes, source, error = sync._read_panel_routes()
        self.assertIsNone(routes)
        self.assertIn("partial", error)


class BlobDbTests(unittest.TestCase):
    """Live s-ui stores JSON columns as SQLite BLOBs (bytes), not TEXT:
    a str-only reader published zero subscriptions and /sub 404'd."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.db = make_env(self.tmp)

    def test_blob_client_config_and_settings(self):
        con = sqlite3.connect(self.db)
        con.execute("UPDATE clients SET config=? WHERE name='client-one'",
                    (sqlite3.Binary(json.dumps(
                        {"vless": {"uuid": UUID1}}).encode()),))
        # Invalid UTF-8 stays invalid: skipped, never fatal to the rest.
        con.execute("UPDATE clients SET config=? WHERE name='client-two'",
                    (sqlite3.Binary(b"\xff\xfe{}"),))
        self.assertEqual(
            con.execute("SELECT typeof(config) FROM clients "
                        "WHERE name='client-one'").fetchone()[0], "blob")
        con.executemany(
            "INSERT INTO settings VALUES (?, ?)",
            [(k, sqlite3.Binary(json.dumps(v).encode())) for k, v in (
                ("subJsonExt", {"final": "proxy"}),
                ("subJson", {"rules": [{"domain_suffix": ["tpl.example"],
                                        "outbound": "direct"}]}),
                ("config", {"route": {"rules": [
                    {"domain_suffix": ["core.example"],
                     "outbound": "direct"}]}}))])
        con.commit()
        con.close()
        self.assertEqual(sync.read_clients(),
                         [{"name": "client-one", "uuid": UUID1,
                           "active": True, "up": 0, "down": 0,
                           "volume": 0, "expiry": 0}])
        routes, source = sync.read_panel_routes()
        self.assertEqual(source, "subJsonExt+subJson+config")
        self.assertEqual(routes["final"], "proxy")
        self.assertEqual([r["domain_suffix"][0] for r in routes["rules"]],
                         ["tpl.example", "core.example"])

    def test_db_json_rejects_invalid(self):
        self.assertIsNone(sync._db_json(b"\xff"))
        self.assertIsNone(sync._db_json(b"not json"))
        self.assertIsNone(sync._db_json(123))
        self.assertIsNone(sync._db_json(None))
        self.assertEqual(sync._db_json(b'{"a": 1}'), {"a": 1})
        self.assertEqual(sync._db_json('{"a": 1}'), {"a": 1})


class MaskingTests(unittest.TestCase):
    def test_mask(self):
        self.assertEqual(sync._mask(UUID1), "00000000…")
        self.assertEqual(sync._mask("short"), "short")


class RetryTests(unittest.TestCase):
    def _with(self, fake, fn):
        real, real_sleep = sync._cf_http, time.sleep
        sync._cf_http = fake
        try:
            return fn()
        finally:
            sync._cf_http, time.sleep = real, real_sleep

    def test_retries_transient_failure_then_succeeds(self):
        calls = {"n": 0}
        def fake(env, method, path, body=None):
            calls["n"] += 1
            if calls["n"] < 3:
                raise OSError("boom")
            return 200, {}, b'{"success": true}'
        time.sleep = lambda s: None
        r = self._with(fake, lambda: sync.cf_request(
            {"CF_API_TOKEN": "x"}, "GET", "/ping", attempts=3))
        self.assertTrue(r["success"]); self.assertEqual(calls["n"], 3)

    def test_client_errors_not_retried_and_retry_after_capped(self):
        sleeps = []; time.sleep = sleeps.append
        for status in (400, 401, 403, 404):
            calls = {"n": 0}
            def fake(env, method, path, body=None, status=status):
                calls["n"] += 1
                return status, {}, b'{"success": false, "errors": []}'
            r = self._with(fake, lambda: sync.cf_request(
                {"CF_API_TOKEN": "x"}, "GET", "/ping"))
            self.assertEqual((calls["n"], r["http_status"]), (1, status))
            time.sleep = sleeps.append
        calls = {"n": 0}
        def flaky(env, method, path, body=None):
            calls["n"] += 1
            if calls["n"] == 1:
                return 429, {"Retry-After": "3600"}, b'{"success": false}'
            return 200, {}, b'{"success": true}'
        time.sleep = sleeps.append
        r = self._with(flaky, lambda: sync.cf_request(
            {"CF_API_TOKEN": "x"}, "GET", "/ping"))
        self.assertTrue(r["success"])
        self.assertEqual(sleeps, [sync.RETRY_AFTER_CAP_SECONDS])

    def test_cf_curl_is_bounded_and_token_off_argv(self):
        from unittest import mock
        done = mock.Mock(stdout=b"HTTP/1.1 200 OK\r\nRetry-After: 5\r\n\r\n{}")
        with mock.patch.object(sync.subprocess, "run", return_value=done) as run:
            status, headers, _ = sync._cf_http(
                {"CF_API_TOKEN": "secret-token"}, "PUT", "/k", "a\nb")
        self.assertEqual((status, headers["Retry-After"]), (200, "5"))
        argv = run.call_args.args[0]
        self.assertIn("--max-time", argv)
        self.assertNotIn("secret-token", " ".join(argv))
        self.assertIn(b"secret-token", run.call_args.kwargs["input"])
        self.assertEqual(run.call_args.kwargs["timeout"],
                         sync.CF_TIMEOUT_SECONDS + 2)

class TunnelLogTests(unittest.TestCase):
    def test_bounded_tail_is_marker_aware(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "tunnel.log")
            with open(path, "w") as f:
                f.write("https://old-example.trycloudflare.com\n")
                f.write("x" * 4096 + "\n")
            self.assertEqual(sync.tunnel_hostname_state(path, tail_bytes=1024),
                             (None, False), "spam alone is no evidence")
            with open(path, "a") as f:
                f.write("Requesting new quick Tunnel\n")
            self.assertEqual(sync.tunnel_hostname_state(path, tail_bytes=1024),
                             (None, True), "new request, no hostname yet")
            with open(path, "a") as f:
                f.write("https://new-example.trycloudflare.com\n")
            self.assertEqual(
                sync.tunnel_hostname_state(path, tail_bytes=1024),
                ("new-example.trycloudflare.com", False))


class RunStateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.db = make_env(self.tmp)
        self.calls = []
        self.requests = []
        self.fail_key = None
        self.fail_method = None
        self.not_found_key = None
        self.panel_enabled = True
        real_cf = sync.cf_request

        def fake_cf(env, method, path, body=None, attempts=3):
            self.calls.append((path, body))
            self.requests.append((method, path, body))
            if self.not_found_key and self.not_found_key in path:
                return {"success": False, "http_status": 404,
                        "errors": [{"code": 1009, "message": "not found"}]}
            if (self.fail_key and self.fail_key in path
                    and self.fail_method in (None, method)):
                return {"success": False,
                        "errors": [{"code": 1000, "message": "kv down"}]}
            return {"success": True}

        self._real_cf = real_cf
        sync.cf_request = fake_cf
        self._real_panel_enabled = sync.panel_tunnel_enabled
        sync.panel_tunnel_enabled = lambda: self.panel_enabled

    def tearDown(self):
        sync.cf_request = self._real_cf
        sync.panel_tunnel_enabled = self._real_panel_enabled

    def state(self):
        with open(sync.HASHFILE) as handle:
            return json.load(handle)

    def paths(self, method=None):
        return [p for m, p, _ in self.requests if method in (None, m)]

    def run_main(self, args):
        old_argv, old_out = sys.argv, sys.stdout
        sys.argv = ["sync.py"] + args
        sys.stdout = io.StringIO()
        try:
            code = sync.main()
            return code, sys.stdout.getvalue()
        finally:
            sys.argv, sys.stdout = old_argv, old_out

    def test_success_records_run_and_masks_secrets(self):
        code, out = self.run_main([])
        self.assertEqual(code, 0)
        # No full UUID and no tunnel hostname in the journal lines.
        self.assertNotIn(UUID1, out)
        self.assertNotIn("abc-try-123", out)
        self.assertNotIn("panel-try-456", out)
        state = self.state()
        self.assertIsNone(state["last_error"])
        self.assertLess(abs(state["last_run"] - int(time.time())), 60)

    def test_server_code_stamped_in_kv(self):
        # The server's short code (first 8 chars of its identity UUID)
        # is stamped in KV as server:code next to server:id, so the
        # installer can recognise this server's namespace later.
        code, _ = self.run_main([])
        self.assertEqual(code, 0)
        self.assertTrue(any(p.endswith("values/server:id")
                            for p, _ in self.calls))
        code_puts = [(p, b) for p, b in self.calls
                     if p.endswith("values/server:code")]
        self.assertEqual(len(code_puts), 1)
        self.assertEqual(code_puts[0][1], UUID1[:8])
        state = self.state()
        self.assertEqual(state["server_code"], UUID1[:8])

    def test_kv_failure_names_client_not_uuid(self):
        self.fail_key = "values/sub:" + UUID1
        code, out = self.run_main([])
        self.assertEqual(code, 1)
        self.assertIn("client-one", out)
        self.assertNotIn(UUID1, out)
        state = self.state()
        self.assertIn("client-one", state["last_error"])
        self.assertNotIn(UUID1, state["last_error"])

    def test_name_with_space_is_url_encoded(self):
        # A client name with a space ("Example Client") used to
        # make the request itself invalid — "URL can't contain control
        # characters" — and abort the whole sync, so the new client
        # never reached KV. The key stored in KV keeps the space; only
        # the request URL is percent-encoded.
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO clients VALUES (?,?,?,?,?,?,?)",
                    ("Example Client", 1,
                     json.dumps({"vless": {"uuid": UUID3}}), 0, 0, 0, 0))
        con.commit()
        con.close()
        code, _ = self.run_main([])
        self.assertEqual(code, 0)
        paths = [p for p, _ in self.calls]
        self.assertTrue(any("values/sub:Example%20Client" in p
                            for p in paths),
                        "spaced name must be percent-encoded in the PUT URL")
        self.assertFalse(any("Example Client" in p for p in paths),
                         "no raw space may reach the request URL")

    def test_one_failing_key_does_not_block_the_others(self):
        # One client's PUT failing must not abort the sync for the
        # rest: the others still sync, the run still reports failure,
        # and the old state is kept so the next run retries it.
        self.fail_key = "values/sub:" + UUID2
        code, _ = self.run_main([])
        self.assertEqual(code, 1)
        paths = [p for p, _ in self.calls]
        self.assertTrue(any(p.endswith("values/sub:" + UUID1)
                            for p in paths))
        self.assertTrue(any(p.endswith("values/sub:client-one")
                            for p in paths))
        self.assertTrue(any(p.endswith("values/sub:client-two")
                            for p in paths))
        state = self.state()
        self.assertIn("client-two", state["last_error"])
        self.assertNotIn("hash", state)

    def test_no_hostname_records_error(self):
        with open(sync.TLOG, "w"):
            pass
        code, out = self.run_main([])
        self.assertEqual(code, 0)
        state = self.state()
        self.assertEqual(state["last_error"], "no tunnel hostname yet")

    def test_dry_run_writes_no_state(self):
        code, _ = self.run_main(["--dry-run"])
        self.assertEqual(code, 0)
        self.assertFalse(os.path.exists(sync.HASHFILE))

    def test_1_7_routing_read_error_keeps_previous_kv(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO settings VALUES ('config', ?)",
                    (json.dumps({"route": {"rules": [
                        {"domain_suffix": ["keep.example"],
                         "outbound": "direct"}]}}),))
        con.commit()
        con.close()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertTrue(any(p.endswith("values/panel:subjson")
                            for p in self.paths("PUT")))
        kept = self.state()["subjson"]
        con = sqlite3.connect(self.db)
        con.execute("CREATE TABLE route_rules (id INTEGER, name TEXT, "
                    "position INTEGER, rule BLOB)")
        con.execute("CREATE TABLE dns_rules (id INTEGER, name TEXT, "
                    "position INTEGER, rule BLOB)")
        con.execute("CREATE TABLE dns_servers (id INTEGER, type TEXT, "
                    "tag TEXT, options BLOB)")
        con.execute("INSERT INTO route_rules VALUES (1,'bad',0,'nope')")
        con.commit()
        con.close()
        self.requests.clear()
        code, out = self.run_main([])
        self.assertEqual(code, 1)
        self.assertIn("route_rules", out)
        self.assertFalse(any(p.endswith("values/panel:subjson")
                             for p in self.paths()),
                         "a routing read error must not PUT or DELETE KV")
        self.assertEqual(self.state()["subjson"], kept)

    def test_panel_change_rewrites_no_subscriptions(self):
        self.assertEqual(self.run_main([])[0], 0)
        with open(sync.PTLOG, "w") as f:
            f.write("Requesting new quick Tunnel\n"
                    "https://panel-new-example.trycloudflare.com\n")
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(len(self.requests), 1, self.requests)
        self.assertTrue(self.requests[0][1].endswith("values/panel:host"))
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(self.requests, [], "unchanged means no KV calls")

    def test_failed_delete_is_retained_and_404_is_absent(self):
        self.assertEqual(self.run_main([])[0], 0)
        con = sqlite3.connect(self.db)
        con.execute("DELETE FROM clients WHERE name='client-two'")
        con.commit(); con.close()
        self.fail_key, self.fail_method = "values/sub:" + UUID2, "DELETE"
        code, _ = self.run_main([])
        self.assertEqual(code, 1)
        self.assertIn(UUID2, self.state()["uuids"],
                      "an unconfirmed delete stays tracked")
        self.fail_key = None
        self.not_found_key = "values/sub:" + UUID2
        self.assertEqual(self.run_main([])[0], 0, "404 is already absent")
        self.assertNotIn(UUID2, self.state()["uuids"])

    def test_force_writes_all_present_and_deletes_absent(self):
        self.assertEqual(self.run_main([])[0], 0)
        state = self.state(); state["uuids"].append(UUID3)
        with open(sync.HASHFILE, "w") as f:
            json.dump(state, f)
        self.requests.clear()
        self.assertEqual(self.run_main(["--force"])[0], 0)
        puts, deletes = self.paths("PUT"), self.paths("DELETE")
        for key in ("vpn:host", "panel:host", "health:panel_enabled",
                    "server:id", "server:code", "sub:" + UUID1,
                    "sub:client-one"):
            self.assertTrue(any(p.endswith("values/" + key) for p in puts), key)
        self.assertTrue(any(p.endswith("values/panel:subjson") for p in deletes))
        self.assertTrue(any(p.endswith("values/sub:" + UUID3) for p in deletes))
        # Absent identity/panel keys are deleted by a force too.
        with open(sync.STATE) as f:
            env = [x for x in f if not x.startswith("CLIENT_UUID=")]
        with open(sync.STATE, "w") as f:
            f.writelines(env)
        self.panel_enabled = False
        self.requests.clear()
        self.assertEqual(self.run_main(["--force"])[0], 0)
        deletes = self.paths("DELETE")
        for key in ("panel:host", "server:id", "server:code"):
            self.assertTrue(any(p.endswith("values/" + key) for p in deletes), key)

    def test_panel_off_delete_recorded_only_after_confirmation(self):
        self.assertEqual(self.run_main([])[0], 0)
        old_host = self.state()["panel_host"]
        self.panel_enabled = False
        self.fail_key, self.fail_method = "values/panel:host", "DELETE"
        self.assertEqual(self.run_main([])[0], 1)
        self.assertEqual(self.state()["panel_host"], old_host)
        self.assertTrue(any(p.endswith("values/health:panel_enabled")
                            for p in self.paths("PUT")),
                        "health still publishes")
        self.fail_key = None
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertTrue(any(p.endswith("values/panel:host")
                            for p in self.paths("DELETE")))
        self.assertIsNone(self.state()["panel_host"])
        self.assertTrue(self.state()["panel_host_absent"])
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(self.requests, [])

    def test_new_panel_request_without_url_clears_dead_host(self):
        self.assertEqual(self.run_main([])[0], 0)
        with open(sync.PTLOG, "a") as f:
            f.write("Requesting new quick Tunnel\n")
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertTrue(any(p.endswith("values/panel:host")
                            for p in self.paths("DELETE")))
        self.assertIsNone(self.state()["panel_host"])

    def test_bad_client_and_unreadable_db_never_block_hosts(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO clients VALUES (?,?,?,?,?,?,?)",
                    (None, 1, json.dumps({"vless": {"uuid": 123}}),
                     "bad", "bad", None, None))
        con.execute("INSERT INTO clients VALUES (?,?,?,?,?,?,?)",
                    ("broken", 1, "not json", 0, 0, 0, 0))
        con.commit(); con.close()
        self.fail_key = "values/sub:" + UUID1
        self.assertEqual(self.run_main([])[0], 1)
        for key in ("vpn:host", "panel:host", "health:panel_enabled"):
            self.assertTrue(any(p.endswith("values/" + key)
                                for p in self.paths("PUT")), key)
        # An unreadable DB is "clients unknown", never "delete them all".
        self.fail_key = None
        self.assertEqual(self.run_main([])[0], 0)
        sync.DB = os.path.join(self.tmp, "missing.db")
        with open(sync.PTLOG, "w") as f:
            f.write("Requesting new quick Tunnel\n"
                    "https://panel-new-example.trycloudflare.com\n")
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 1)
        self.assertTrue(any(p.endswith("values/panel:host")
                            for p in self.paths("PUT")))
        self.assertFalse(any("values/sub:" in p for p in self.paths("DELETE")))

    def test_corrupt_typed_state_and_private_atomic_write(self):
        with open(sync.HASHFILE, "w") as f:
            json.dump({"hash": [], "uuids": "nope", "names": [1, None],
                       "sub_digests": [], "panel_host": 7,
                       "panel_enabled": "yes", "last_run": "soon",
                       "subjson": {"x": 1}}, f)
        tmp = f"{sync.HASHFILE}.tmp.{os.getpid()}"
        with open(tmp, "w") as f:
            f.write("stale")
        os.chmod(tmp, 0o644)
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(oct(os.stat(sync.HASHFILE).st_mode & 0o777), "0o600")

    def test_lock_waits_bounded_then_skips(self):
        old = sync.LOCK_TIMEOUT_SECONDS
        sync.LOCK_TIMEOUT_SECONDS = 0.05
        try:
            with sync._sync_lock() as acquired:
                self.assertTrue(acquired)
                code, out = self.run_main([])
            self.assertEqual(code, 1)
            self.assertIn("another sync", out)
            self.assertEqual(self.requests, [])
        finally:
            sync.LOCK_TIMEOUT_SECONDS = old
        self.assertEqual(self.run_main([])[0], 0)

    def test_no_vpn_hostname_still_publishes_panel_and_health(self):
        with open(sync.TLOG, "w"):
            pass
        self.assertEqual(self.run_main([])[0], 0)
        for key in ("panel:host", "health:panel_enabled"):
            self.assertTrue(any(p.endswith("values/" + key)
                                for p in self.paths("PUT")), key)
        self.assertEqual(self.state()["last_error"], "no tunnel hostname yet")

    def test_pre_digest_state_is_not_rewritten_on_upgrade(self):
        self.assertEqual(self.run_main([])[0], 0)
        state = self.state(); del state["sub_digests"]
        with open(sync.HASHFILE, "w") as f:
            json.dump(state, f)
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        # Existing subscription keys are not rewritten; only the new
        # meta:* usage keys (absent from pre-1.6.3 state) are published.
        self.assertTrue(all("values/meta" in r[1] for r in self.requests),
                        self.requests)
        self.assertTrue(self.state()["sub_digests"])

    def test_rotated_vpn_log_keeps_the_confirmed_host_and_writes_nothing(self):
        # logrotate copytruncate: the active tunnel's log is suddenly
        # empty. Absence of evidence keeps the last confirmed host, so
        # the digest is unchanged and the path-unit sync writes no KV.
        self.assertEqual(self.run_main([])[0], 0)
        host = self.state()["vpn_host"]
        self.assertTrue(host)
        with open(sync.TLOG, "w"):
            pass
        with open(sync.PTLOG, "w"):
            pass
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(self.requests, [], "rotation alone writes no KV")
        self.assertEqual(self.state()["vpn_host"], host)
        self.assertIsNone(self.state()["last_error"])

    def test_new_vpn_request_without_url_never_reuses_the_dead_host(self):
        self.assertEqual(self.run_main([])[0], 0)
        with open(sync.TLOG, "a") as f:
            f.write("Requesting new quick Tunnel\n")
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertFalse(any(p.endswith("values/vpn:host")
                             for p in self.paths("PUT")),
                         "the dead host is not republished")
        self.assertFalse(any("values/sub:" in p for p in self.paths()),
                         "no subscription is rewritten or deleted")
        self.assertIsNone(self.state()["vpn_host"],
                          "the local cache is forgotten, so a later "
                          "rotated log cannot resurrect it")
        # And a hand-edited cache in the wrong shape is never trusted.
        state = self.state()
        state["vpn_host"] = "not-a-tunnel.example.invalid"
        state["panel_host"] = "https://x.trycloudflare.com/evil"
        with open(sync.HASHFILE, "w") as f:
            json.dump(state, f)
        with open(sync.TLOG, "w"):
            pass
        with open(sync.PTLOG, "w"):
            pass
        self.requests.clear()
        self.assertEqual(self.run_main([])[0], 0)
        self.assertFalse(any("example.invalid" in str(body) or "evil" in str(body)
                             for _, _, body in self.requests))

    def test_newer_watchdog_cache_wins_and_keeps_evidence_time(self):
        now = int(time.time())
        with open(sync.TLOG, "w"):
            pass
        with open(sync.HASHFILE, "w") as f:
            json.dump({"vpn_host": "dead-a.trycloudflare.com",
                       "vpn_host_at": now - 1000}, f)
        with open(sync.WATCHDOG_STATE, "w") as f:
            json.dump({"vpn": {"url": "https://live-b.trycloudflare.com",
                               "url_at": now - 10}}, f)
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(self.state()["vpn_host"], "live-b.trycloudflare.com")
        self.assertEqual(self.state()["vpn_host_at"], now - 10,
                         "fallback reuse never refreshes evidence time")

    def test_lost_marker_unit_start_guard_rejects_dead_cache(self):
        now = int(time.time())
        with open(sync.TLOG, "w"):
            pass
        with open(sync.HASHFILE, "w") as f:
            json.dump({"vpn_host": "dead-a.trycloudflare.com",
                       "vpn_host_at": now - 1000}, f)
        sync._unit_start = lambda unit: now - 10
        self.assertEqual(self.run_main([])[0], 0)
        self.assertIsNone(self.state()["vpn_host"])
        self.assertFalse(any(p.endswith("values/vpn:host")
                             for p in self.paths("PUT")))

    def test_legacy_cache_kept_without_systemctl(self):
        calls = []
        sync._unit_start = lambda unit: calls.append(unit)
        with open(sync.TLOG, "w"):
            pass
        with open(sync.HASHFILE, "w") as f:
            json.dump({"vpn_host": "legacy.trycloudflare.com"}, f)
        self.assertEqual(self.run_main([])[0], 0)
        self.assertEqual(self.state()["vpn_host"], "legacy.trycloudflare.com")
        self.assertEqual(calls, [])

    def test_missing_cf_keys_still_clear_dead_cache(self):
        self.assertEqual(self.run_main([])[0], 0)
        self.assertGreater(self.state()["vpn_host_at"], 0)
        with open(sync.TLOG, "a") as f:
            f.write("Requesting new quick Tunnel\n")
        with open(sync.STATE, "w") as f:
            f.write("CF_ACCOUNT_ID=acct1\nKV_NAMESPACE_ID=ns1\n")
        self.assertEqual(self.run_main([])[0], 1)
        self.assertIsNone(self.state()["vpn_host"])
        self.assertEqual(self.state()["vpn_host_at"], 0)

if __name__ == "__main__":
    unittest.main(verbosity=2)
