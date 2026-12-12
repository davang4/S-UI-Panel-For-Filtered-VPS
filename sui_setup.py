#!/usr/bin/env python3
"""Create the VLESS-WS inbound + first client in s-ui via its panel API.

Idempotent: if an inbound with our tag already exists and matches
state.env (type/listen/port/WS path), nothing is changed; a mismatch,
or a first client whose UUID differs, fails loudly instead of silently
leaving subscriptions pointing at a different inbound or credential.
Stdlib only. Reads PANEL_USER/PANEL_PASS/WS_PATH/CLIENT_UUID/CLIENT_NAME/
PANEL_BASE_PATH/PANEL_PORT/IN_PORT from state.env next to this script
(or environment). The panel API lives under the secret base path:
<base>api (default /app/api).
"""
import json
import os
import sqlite3
import sys
import urllib.parse
import urllib.request
from http.cookiejar import CookieJar

DIR = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(DIR, "db", "s-ui.db")
TAG = "vless-ws-tunnel"


def load_state():
    env = {}
    p = os.path.join(DIR, "state.env")
    if os.path.exists(p):
        for line in open(p):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip('"').strip("'")
    env.update({k: v for k, v in os.environ.items() if k in
                ("PANEL_USER", "PANEL_PASS", "WS_PATH", "CLIENT_UUID",
                 "CLIENT_NAME", "PANEL_BASE_PATH", "PANEL_PORT", "IN_PORT")})
    return env


def _port(env, key, default):
    raw = env.get(key)
    if raw is None or raw == "":
        return default
    try:
        value = int(str(raw).strip())
    except (TypeError, ValueError):
        raise ValueError(f"{key} is not a numeric port: {raw!r}") from None
    if not 1 <= value <= 65535:
        raise ValueError(f"{key} is not a valid port: {value}")
    return value


def panel_port(env):
    return _port(env, "PANEL_PORT", 2095)


def panel_api_base(env):
    base = env.get("PANEL_BASE_PATH") or "/app/"
    if not base.startswith("/"):
        base = "/" + base
    if not base.endswith("/"):
        base += "/"
    return f"http://127.0.0.1:{panel_port(env)}" + base + "api"


def inbound_port(env):
    return _port(env, "IN_PORT", 10087)


def _json_dict(value):
    """A dict, a JSON-object string/UTF-8 bytes, or {} -- the panel API
    has carried nested options/config in both shapes, and s-ui stores
    those JSON columns as SQLite BLOBs. Invalid UTF-8 or JSON is {}."""
    if isinstance(value, dict):
        return value
    if isinstance(value, (bytes, bytearray)):
        try:
            value = bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return {}
    if isinstance(value, str):
        try:
            parsed = json.loads(value)
        except ValueError:
            return {}
        return parsed if isinstance(parsed, dict) else {}
    return {}


def inbound_mismatches(inbound, env, ws_path):
    """Why an existing tagged inbound is not the one state.env describes.

    Empty means it matches. Nothing is reconciled silently: rewriting a
    live inbound under existing clients (or guessing which side is
    right) is exactly how a re-run breaks a working panel, so the
    caller fails loudly and a human picks the side to fix. Fields the
    panel API does not expose are not guessed at (DB reconciliation in
    install.sh already verified the port); only present-and-wrong
    values fail. The WS path
    itself is never printed, only that it differs.
    """
    if not isinstance(inbound, dict):
        return ["inbound is not an object"]
    # Flat fields, with a nested `options` object/string winning.
    fields = {**inbound, **_json_dict(inbound.get("options"))}
    problems = []
    if "type" in fields and fields.get("type") != "vless":
        problems.append(f"type is {fields.get('type')!r}, expected 'vless'")
    if fields.get("enable") in (False, 0):
        problems.append("inbound is disabled")
    if fields.get("listen") not in (None, "", "127.0.0.1"):
        problems.append(
            f"listen is {fields.get('listen')!r}, expected '127.0.0.1'")
    try:
        port = int(fields.get("listen_port"))
    except (TypeError, ValueError):
        port = None
    if port is not None and port != inbound_port(env):
        problems.append(
            f"listen_port is {fields.get('listen_port')!r}, "
            f"expected {inbound_port(env)} (IN_PORT)")
    transport = _json_dict(fields.get("transport"))
    if transport and transport.get("type") not in (None, "ws"):
        problems.append(
            f"transport type is {transport.get('type')!r}, expected 'ws'")
    if transport.get("path") not in (None, "", ws_path):
        problems.append("transport WS path does not match WS_PATH")
    return problems


def client_uuid(client):
    if not isinstance(client, dict):
        return ""
    vless = _json_dict(_json_dict(client.get("config")).get("vless"))
    uuid = vless.get("uuid")
    return uuid.lower() if isinstance(uuid, str) else ""


class _DatabaseError(Exception):
    """The panel DB could not prove a client credential."""


def _db_text(value):
    if isinstance(value, str):
        return value
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return None


def _db_clients():
    """(exact name, readable VLESS UUID) rows, read-only.

    A live s-ui omits `config` from GET /clients entirely while storing
    it in SQLite (as a BLOB), so the DB is the only place an existing
    client's credential can be verified. Names and JSON may be TEXT or
    strict-UTF-8 BLOB; anything unreadable stays unreadable.
    """
    if not os.path.isfile(DB):
        raise _DatabaseError("the s-ui database is missing")
    try:
        con = sqlite3.connect(
            "file:" + urllib.parse.quote(DB) + "?mode=ro", uri=True)
        try:
            rows = list(con.execute("SELECT name, config FROM clients"))
        finally:
            con.close()
    except sqlite3.Error:
        raise _DatabaseError(
            "the s-ui database could not be read") from None
    return [(_db_text(name), client_uuid({"config": config}))
            for name, config in rows]


def _db_client_error(name, expected_uuid):
    """Why the DB does not prove `name` holds `expected_uuid`, or None."""
    try:
        rows = _db_clients()
    except _DatabaseError as e:
        return str(e)
    matches = [uuid for row_name, uuid in rows if row_name == name]
    if not matches:
        return "the client is not in the s-ui database"
    if len(matches) > 1:
        return "the s-ui database has multiple clients with that name"
    if not matches[0]:
        return "its database config has no readable VLESS UUID"
    if matches[0] != expected_uuid:
        return "its database VLESS UUID differs from CLIENT_UUID"
    return None


def main():
    env = load_state()
    try:
        base = panel_api_base(env)
        inbound_port(env)  # validate before logging in anywhere
        origin = f"http://127.0.0.1:{panel_port(env)}"
    except ValueError as e:
        print(f"setup: {e}")
        return 1
    ws_path = env.get("WS_PATH", "")
    if not ws_path.startswith("/"):
        ws_path = "/" + ws_path
    cj = CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))

    def call(method, path, form=None):
        data = urllib.parse.urlencode(form).encode() if form else None
        req = urllib.request.Request(base + path, data=data, method=method)
        # s-ui's SameOrigin guard rejects POSTs whose Origin host differs
        # from the Host header, so it must match the panel's real address.
        req.add_header("Origin", origin)
        req.add_header("X-Requested-With", "XMLHttpRequest")
        with opener.open(req, timeout=30) as r:
            return json.loads(r.read().decode())

    r = call("POST", "/login", {"user": env["PANEL_USER"], "pass": env["PANEL_PASS"]})
    if not r.get("success"):
        print(f"setup: panel login failed: {r}")
        return 1

    existing = call("GET", "/inbounds")
    inbounds = (existing.get("obj") or {}).get("inbounds") or []
    inbound_id = None
    existing_inbound = None
    for ib in inbounds:
        if isinstance(ib, dict) and ib.get("tag") == TAG:
            inbound_id = ib.get("id")
            existing_inbound = ib
            break
    if existing_inbound is not None:
        problems = inbound_mismatches(existing_inbound, env, ws_path)
        if inbound_id is None:
            problems.append("inbound has no id")
        if problems:
            print(f"setup: existing inbound {TAG} does not match state.env: "
                  + "; ".join(problems)
                  + ". Nothing was changed; fix the inbound in the panel "
                    "or correct state.env, then re-run.")
            return 1

    if inbound_id is None:
        inbound = {
            "type": "vless",
            "tag": TAG,
            "listen": "127.0.0.1",
            "listen_port": inbound_port(env),
            "transport": {"type": "ws", "path": ws_path},
        }
        r = call("POST", "/save", {
            "object": "inbounds", "action": "new",
            "data": json.dumps(inbound), "initUsers": "",
        })
        if not r.get("success"):
            print(f"setup: inbound save failed: {r}")
            return 1
        existing = call("GET", "/inbounds")
        for ib in (existing.get("obj") or {}).get("inbounds") or []:
            if isinstance(ib, dict) and ib.get("tag") == TAG:
                inbound_id = ib.get("id")
        if inbound_id is None:
            print("setup: inbound created but id not found")
            return 1
        print(f"setup: inbound {TAG} created (id={inbound_id})")
    else:
        print(f"setup: inbound {TAG} already exists (id={inbound_id})")

    clients_r = call("GET", "/clients")
    clients = (clients_r.get("obj") or {}).get("clients") or []
    clients = [c for c in clients if isinstance(c, dict)]
    expected_uuid = str(env.get("CLIENT_UUID") or "").lower()
    named = [c for c in clients if c.get("name") == env["CLIENT_NAME"]]
    if len(named) > 1:
        print(f"setup: the panel has multiple clients named "
              f"{env['CLIENT_NAME']}. Nothing was changed; reconcile "
              "them in the panel, then re-run.")
        return 1
    if named:
        c = named[0]
        existing_uuid = client_uuid(c)
        if existing_uuid:
            # A present API credential is authoritative: the DB must
            # never override a mismatch the API already proved.
            if existing_uuid != expected_uuid:
                # The UUID is a credential: say it differs, never print it.
                print(f"setup: existing client {env['CLIENT_NAME']} has a "
                      "different VLESS UUID than CLIENT_UUID in state.env. "
                      "Nothing was changed; fix the client in the panel or "
                      "correct state.env, then re-run.")
                return 1
        elif c.get("config") is None:
            # Live s-ui omits config from GET /clients. Verify the exact
            # client read-only in SQLite instead of blocking a healthy
            # install -- or, worse, trusting the name alone.
            problem = _db_client_error(env["CLIENT_NAME"], expected_uuid)
            if problem:
                print(f"setup: existing client {env['CLIENT_NAME']} has no "
                      f"readable VLESS UUID via the panel API, and {problem}. "
                      "Nothing was changed; fix the client in the panel or "
                      "correct state.env, then re-run.")
                return 1
        else:
            # Config was supplied but holds no readable credential: that
            # is a broken client, not an API shape to work around.
            print(f"setup: existing client {env['CLIENT_NAME']} has no "
                  "readable VLESS UUID in its config. Nothing was "
                  "changed; fix the client in the panel, then re-run.")
            return 1
        print(f"setup: client {env['CLIENT_NAME']} already exists")
        return 0
    if expected_uuid:
        duplicate = any(client_uuid(c) == expected_uuid for c in clients)
        if not duplicate and any(c.get("config") is None for c in clients):
            # Config-less API clients could already hold CLIENT_UUID
            # under another name; check the DB before creating a second
            # client with the same credential.
            try:
                duplicate = any(uuid == expected_uuid
                                for _name, uuid in _db_clients())
            except _DatabaseError as e:
                print(f"setup: cannot verify existing clients before "
                      f"creating one: {e}. Nothing was changed.")
                return 1
        if duplicate:
            print("setup: CLIENT_UUID already belongs to a differently "
                  "named client. Nothing was changed; reconcile the "
                  "client name in the panel or state.env, then re-run.")
            return 1

    client = {
        "name": env["CLIENT_NAME"],
        "enable": True,
        "config": {"vless": {"uuid": env["CLIENT_UUID"]}},
        "inbounds": [inbound_id],
        "links": [],
        "volume": 0,
        "expiry": 0,
    }
    r = call("POST", "/save", {
        "object": "clients", "action": "new", "data": json.dumps(client),
    })
    if not r.get("success"):
        print(f"setup: client save failed: {r}")
        return 1
    print(f"setup: client {env['CLIENT_NAME']} created")
    return 0


if __name__ == "__main__":
    sys.exit(main())
