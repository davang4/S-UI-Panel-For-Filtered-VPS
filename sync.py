#!/usr/bin/env python3
"""Sync s-ui clients -> Cloudflare Workers KV subscription values.

Reads the s-ui sqlite DB (clients table) + current quick-tunnel hostname
(parsed from the cloudflared log), builds one vless link per enabled,
non-expired client, base64-encodes it, and PUTs it to KV key sub:<uuid>
via the Cloudflare API. Also PUTs the panel quick-tunnel hostname to KV
key panel:host so the worker can proxy the panel at a fixed address.
The VPN hostname is also published as dedicated vpn:host, only on change,
so the optional external monitor never reads subscription values.

Panel routing also syncs: the panel's client-side routing is read from
the same DB — from all three places s-ui keeps it (`subJsonExt`, the
`subJson` template, and the core config: `settings.config` route/dns
before s-ui 1.7.0, or that base config plus its `route_rules`,
`dns_rules` and `dns_servers` tables from 1.7.0) — and PUT to KV key
panel:subjson. The worker merges it into the sing-box profile it
builds, so a routing change made in the panel reaches clients within
~60s + one subscription update, with no manual step. When no source
holds routing, the key is deleted and the worker keeps its built-in
Iran bypass. Each key carries its own digest/confirmed state, so only
what changed is written (KV free-tier write limits): a panel or health
change rewrites no subscription, a failed write or delete is retried
next run, and --force writes every present key and deletes every
absent one. Runs are serialised with a bounded-wait exclusive lock.

A tunnel URL change triggers a sync at once (systemd path unit), and
every run records `last_run` + `last_error` in sync-state.json for
`install.sh status`. Log lines never print secrets: UUIDs are masked,
a failed KV write names the client by name, and the panel hostname is
not repeated in the journal. Stdlib only.

Usage:
  sync.py [--dry-run] [--hostname HOST]
Env (from state.env, sourced by caller or read via --state):
  CF_API_TOKEN, CF_ACCOUNT_ID, KV_NAMESPACE_ID, WS_PATH,
  WORKER_URL, SUB_SECRET (only used by --dry-run to print full sub links)
"""
import argparse
import base64
import contextlib
import fcntl
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.parse
import urllib.request

DIR = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(DIR, "state.env")
DB = os.path.join(DIR, "db", "s-ui.db")
TLOG = os.path.join(DIR, "tunnel.log")
PTLOG = os.path.join(DIR, "panel-tunnel.log")
HASHFILE = os.path.join(DIR, "sync-state.json")
LOCKFILE = os.path.join(DIR, "sync.lock")
CF_API = "https://api.cloudflare.com/client/v4"
LOG_TAIL_BYTES = 256 * 1024
LOCK_TIMEOUT_SECONDS = 30
META_WRITE_INTERVAL = 600  # seconds between meta:all KV writes
CF_TIMEOUT_SECONDS = 15
# Honour a server Retry-After, but never let one KV call stall a sync
# (and the watchdog waiting on it) for minutes.
RETRY_AFTER_CAP_SECONDS = 15
# A cached hostname is trusted only in exactly this shape. State files
# are ours and mode 600, but a hand edit or a half-corrupt file must
# never be published to KV as if cloudflared had said it.
HOSTNAME_RE = re.compile(
    r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.trycloudflare\.com")
# filtersui-capability: timestamped-tunnel-cache-v1
# install.sh looks for this marker (and the watchdog's) before it will
# write log rotation or oneshot caps over a partial upgrade.
WATCHDOG_STATE = os.path.join(DIR, "watchdog-state.json")
TUNNEL_UNITS = {"vpn": "sui-tunnel", "panel": "sui-panel-tunnel"}
# Cache and unit-start times are both whole seconds; only a unit start
# clearly after the evidence proves the cache is from a prior process.
UNIT_START_TOLERANCE_SECONDS = 2


def _atomic_write_json(path, data):
    """Replace `path` atomically; mode 600 from the first byte.

    The temp file is created 600 and fchmod'ed before anything is
    written, so a pre-existing loose temp file can never briefly
    expose state that names clients and tunnel hosts.
    """
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            fd = None
            json.dump(data, handle)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        if fd is not None:
            os.close(fd)
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def load_state():
    env = {}
    if os.path.exists(STATE):
        with open(STATE) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    env[k.strip()] = v.strip().strip('"').strip("'")
    for k in ("CF_API_TOKEN", "CF_ACCOUNT_ID", "KV_NAMESPACE_ID", "WS_PATH",
              "WORKER_URL", "SUB_SECRET"):
        if os.environ.get(k):
            env[k] = os.environ[k]
    return env


def tunnel_hostname_state(logfile=None, tail_bytes=LOG_TAIL_BYTES):
    """(hostname, awaiting_new_hostname) from a bounded log tail.

    Same rules as the watchdog: at most the last 256 KiB is read, and
    when a quick-tunnel request marker is in the tail only what follows
    it counts, so a stale URL from a previous cloudflared run is never
    reused. `awaiting` is True only for positive evidence that a new
    tunnel was requested and has no hostname yet -- a missing log or
    error spam that pushed everything out of the tail is *no evidence*,
    which callers must not treat as "the tunnel is gone".
    """
    logfile = logfile or TLOG
    try:
        size = os.path.getsize(logfile)
        with open(logfile, "rb") as handle:
            handle.seek(max(0, size - tail_bytes))
            text = handle.read(tail_bytes).decode(errors="replace")
    except OSError:
        return None, False
    idx = text.rfind("Requesting new quick Tunnel")
    segment = text[idx:] if idx >= 0 else text
    urls = re.findall(r"https://([a-z0-9-]+\.trycloudflare\.com)", segment)
    if urls:
        return urls[-1], False
    return None, idx >= 0


def tunnel_hostname(logfile=None):
    return tunnel_hostname_state(logfile)[0]


def _confirmed_host(value):
    """A previously confirmed tunnel hostname, or None.

    Log rotation (copytruncate) and error spam can both leave an active
    tunnel's log with no hostname in the bounded tail. That is absence
    of evidence, not a dead tunnel, so the last hostname this sync
    itself confirmed in KV stands -- but only in strict quick-tunnel
    shape, and callers must never use it once a new tunnel has been
    requested, when it belongs to a stopped process.
    """
    if isinstance(value, str) and HOSTNAME_RE.fullmatch(value):
        return value
    return None


def _evidence_at(value, now=None):
    """A cache-evidence epoch, or 0 for legacy/corrupt/future values."""
    at = max(0, _number(value))
    now = int(time.time()) if now is None else int(now)
    return at if at <= now + 300 else 0


def _unit_start(unit):
    """ActiveEnterTimestamp as epoch seconds, or None.

    Fallback-only and bounded. No systemd (tests, a container), an old
    systemctl without ``--timestamp=unix``, or an inactive unit all
    return None and callers fall back to cache timestamps alone --
    never to inventing a start time.
    """
    try:
        out = subprocess.run(
            ["systemctl", "show", unit, "-p", "ActiveEnterTimestamp",
             "--value", "--timestamp=unix"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, timeout=5, check=False).stdout.strip()
        value = int(out)
    except Exception:
        return None
    return value if value > 0 else None


def _watchdog_cache(tunnel):
    try:
        if os.path.getsize(WATCHDOG_STATE) > 256 * 1024:
            return None, 0
        with open(WATCHDOG_STATE) as handle:
            item = json.load(handle).get(tunnel)
    except Exception:
        return None, 0
    if not isinstance(item, dict):
        return None, 0
    url = item.get("url")
    host = url[8:] if isinstance(url, str) and url.startswith("https://") else None
    host = _confirmed_host(host)
    return (host, _evidence_at(item.get("url_at"))) if host else (None, 0)


def _fallback_host(tunnel, prev):
    """(host, evidence epoch) when the log has no evidence at all.

    The newer strictly validated cache across sync and watchdog wins,
    so a component that missed a tunnel restart cannot resurrect the
    dead hostname the other already replaced. A legacy cache has no
    timestamp (0): any timestamped cache beats it, and an exact tie
    keeps the watchdog, as the installer always did. A timestamped
    cache from before the unit clearly started belongs to a previous
    process and is rejected; a legacy cache cannot be judged that way
    and is kept for upgrade compatibility. The epoch returned is the
    original log-evidence time, never refreshed by reuse.
    """
    own = _confirmed_host(prev.get(tunnel + "_host"))
    candidates = []
    if own:
        candidates.append((_evidence_at(prev.get(tunnel + "_host_at")), 0, own))
    host, at = _watchdog_cache(tunnel)
    if host:
        candidates.append((at, 1, host))
    if not candidates:
        return None, 0
    if any(at for at, _, _ in candidates):
        started = _unit_start(TUNNEL_UNITS[tunnel])
        if started is not None:
            candidates = [c for c in candidates
                          if not c[0]
                          or started <= c[0] + UNIT_START_TOLERANCE_SECONDS]
    if not candidates:
        return None, 0
    at, _, host = max(candidates)
    return host, at


def panel_tunnel_enabled():
    """False only for a deliberately disabled/masked panel tunnel."""
    try:
        out = subprocess.run(
            ["systemctl", "show", "sui-panel-tunnel", "-p", "UnitFileState",
             "--value"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, timeout=5, check=False).stdout.strip()
    except Exception:
        return True
    return out not in ("disabled", "masked", "masked-runtime")


def _number(value):
    """A DB numeric field, or 0 when it is NULL/corrupt-typed."""
    if isinstance(value, bool):
        return 0
    try:
        return int(value)
    except (TypeError, ValueError, OverflowError):
        return 0


def _db_text(value):
    """A DB text field as str, or None.

    s-ui (Go/GORM) stores its JSON columns as SQLite BLOBs, so a real
    clients.config arrives as bytes, not str; other installs carry the
    same JSON as TEXT. Both are accepted, but bytes must be valid
    UTF-8 -- anything else stays invalid, never guessed at.
    """
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None


def _db_json(value):
    """Parsed JSON from a DB TEXT/BLOB field, or None when absent,
    not valid UTF-8, or not valid JSON."""
    text = _db_text(value)
    if text is None or not text.strip():
        return None
    try:
        return json.loads(text)
    except ValueError:
        return None


def read_clients():
    """Enabled clients. A bad row is skipped, never fatal to the rest;
    a DB that cannot be read at all raises, so the caller can publish
    the hosts without mistaking "unknown" for "no clients" (which
    would delete every subscription)."""
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    now = int(time.time())
    clients = []
    try:
        rows = list(con.execute(
            "SELECT name, enable, config, volume, expiry, up, down "
            "FROM clients"))
    finally:
        con.close()
    for row in rows:
        try:
            if not row["enable"]:
                continue
            expiry, volume = _number(row["expiry"]), _number(row["volume"])
            up, down = _number(row["up"]), _number(row["down"])
            active = not (0 < expiry <= now) and not (
                volume > 0 and (up + down) >= volume)
            cfg = _db_json(row["config"]) or {}
            vless = cfg.get("vless") if isinstance(cfg, dict) else None
            uuid = vless.get("uuid") if isinstance(vless, dict) else None
            name = _db_text(row["name"])
            if not (isinstance(name, str) and name
                    and isinstance(uuid, str) and uuid):
                continue
            clients.append({"name": name, "uuid": uuid.lower(),
                            "active": active, "up": int(up), "down": int(down),
                            "volume": int(volume), "expiry": int(expiry)})
        except Exception:
            continue  # one corrupt client must not block the others
    return sorted(clients, key=lambda c: c["uuid"])


def _panel_source(raw, keys):
    """Parse one panel routing source. Returns the picked keys or {}.
    `keys` are the top-level sing-box keys sync understands (dns, rules,
    rule_set, default_domain_resolver, final). Never raises.
    """
    obj = _db_json(raw)
    if not isinstance(obj, dict):
        return {}
    return {k: obj[k] for k in keys if k in obj}


class _RoutingReadError(Exception):
    """The 1.7.0 routing tables exist but cannot be read faithfully."""


# s-ui 1.7.0 panel metadata. The stored rule/server JSON is the sing-box
# object itself; id/name/position live in columns and stamp only in API
# responses. None of these may reach a client profile (sing-box refuses
# unknown rule keys), and an explicitly disabled object — should a
# future/other build carry such a flag — must not be published.
_ROUTING_METADATA = ("id", "name", "position", "stamp", "enable", "enabled")


def _routing_disabled(obj):
    return any(obj.get(k) is False or obj.get(k) == 0
               or (isinstance(obj.get(k), str)
                   and obj[k].strip().lower() in ("0", "false", "no", "off"))
               for k in ("enable", "enabled"))


def _clean_routing_object(obj):
    cleaned = {}
    for k, v in obj.items():
        if k in _ROUTING_METADATA:
            continue
        if k == "rules" and isinstance(v, list):
            v = [_clean_routing_object(item) if isinstance(item, dict)
                 else item for item in v]
        cleaned[k] = v
    return cleaned


def _table_columns(con, table):
    return {row[1] for row in con.execute(f"PRAGMA table_info({table})")}


def _read_rule_table(con, table):
    columns = _table_columns(con, table)
    required = {"id", "name", "position", "rule"}
    if not required.issubset(columns):
        raise _RoutingReadError(
            f"{table} has unexpected columns {sorted(columns)}")
    enable_col = next((c for c in ("enable", "enabled") if c in columns), None)
    select = "id, position, rule" + (f", {enable_col}" if enable_col else "")
    rules = []
    for row in con.execute(
            f"SELECT {select} FROM {table} ORDER BY position, id"):
        if enable_col and not row[3]:
            continue
        rule = _db_json(row[2])
        if not isinstance(rule, dict):
            raise _RoutingReadError(f"{table} row {row[0]} is not a JSON object")
        if _routing_disabled(rule):
            continue
        rules.append(_clean_routing_object(rule))
    return rules


def _read_dns_servers(con):
    columns = _table_columns(con, "dns_servers")
    required = {"id", "type", "tag", "options"}
    if not required.issubset(columns):
        raise _RoutingReadError(
            f"dns_servers has unexpected columns {sorted(columns)}")
    enable_col = next((c for c in ("enable", "enabled") if c in columns), None)
    select = "id, type, tag, options" + (f", {enable_col}" if enable_col else "")
    servers = []
    seen_tags = set()
    for row in con.execute(f"SELECT {select} FROM dns_servers ORDER BY id"):
        if enable_col and not row[4]:
            continue
        server_type, tag = _db_text(row[1]), _db_text(row[2])
        if not server_type or not tag:
            raise _RoutingReadError(
                f"dns_servers row {row[0]} has no type/tag")
        if tag in seen_tags:
            raise _RoutingReadError(f"dns_servers tag {tag!r} is duplicated")
        raw_options = row[3]
        if raw_options is None or _db_text(raw_options) in ("", "null"):
            options = {}
        else:
            options = _db_json(raw_options)
        if not isinstance(options, dict):
            raise _RoutingReadError(
                f"dns_servers row {row[0]} options are not a JSON object")
        if _routing_disabled(options):
            continue
        # Columns win over anything stale inside options, exactly as
        # s-ui's DnsServer.MarshalJSON rebuilds the sing-box object.
        server = _clean_routing_object(options)
        server["type"] = server_type
        server["tag"] = tag
        seen_tags.add(tag)
        servers.append(server)
    return servers


def _read_routing_tables(con):
    """s-ui >= 1.7.0 routing lists, or None on an older install.

    1.7.0 moved route.rules, dns.servers and dns.rules out of
    settings.config into route_rules / dns_servers / dns_rules. The
    rest of dns (final, strategy, ...) and route (final, rule_set,
    default_domain_resolver, ...) stayed in the base config. All
    three tables are created together; a partial set is a read error,
    never "no routing", so a healthy KV value is not cleared.
    """
    present = {row[0] for row in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name IN ('route_rules','dns_rules','dns_servers')")}
    if not present:
        return None
    if present != {"route_rules", "dns_rules", "dns_servers"}:
        raise _RoutingReadError(
            f"partial s-ui 1.7 routing tables: {sorted(present)}")
    return {
        "route_rules": _read_rule_table(con, "route_rules"),
        "dns_rules": _read_rule_table(con, "dns_rules"),
        "dns_servers": _read_dns_servers(con),
    }


def _read_panel_routes():
    """Read the panel's client-side routing for the worker's sing-box JSON.

    Every routing setting made in the panel applies — from all three
    places s-ui keeps it, in this priority order:
      1. `subJsonExt` — the subscription JSON extension (the panel's
         advanced interface / Rules page: dns, rules, rule_set,
         default_domain_resolver, final);
      2. `subJson` — the subscription JSON template, when the panel
         stores routing there instead;
      3. the core config — before s-ui 1.7.0 the `config` setting's
         route/dns; from 1.7.0 that base config (route.final,
         route.rule_set, route.default_domain_resolver, dns.final,
         dns.strategy, ...) plus the route_rules / dns_rules /
         dns_servers tables that replaced route.rules, dns.rules and
         dns.servers. Table lists replace any stale lists left in the
         base config, exactly as s-ui builds the core config.
    Single-value keys (dns, final, default_domain_resolver) come from
    the highest-priority source that sets them; `rules` and `rule_set`
    are concatenated from all sources, so a rule set in any place
    reaches the clients. The worker keeps its built-in Iran bypass
    first regardless, so a stock template rule routing Iran to the
    proxy can never undo it. Returns (routes_dict, source) where source
    names the contributing sources (e.g. "subJsonExt+config"), or
    (None, None). Never raises. A third value names a DB read error,
    so "unknown" is never mistaken for "no routing" and deleted from KV.
    """
    try:
        con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        try:
            rows = dict(con.execute(
                "SELECT key, value FROM settings "
                "WHERE key IN ('subJsonExt','subJson','config')"
            ).fetchall())
            tables = _read_routing_tables(con)
        finally:
            con.close()
    except Exception as e:
        return None, None, f"cannot read panel routing settings: {e}"
    single_keys = ("dns", "default_domain_resolver", "final")
    ext = _panel_source(rows.get("subJsonExt"), single_keys + ("rules", "rule_set"))
    tpl = _panel_source(rows.get("subJson"), single_keys + ("rules", "rule_set"))
    cfg = {}
    cfg_obj = _db_json(rows.get("config"))
    route = {}
    dns = {}
    if isinstance(cfg_obj, dict):
        if isinstance(cfg_obj.get("route"), dict):
            route = dict(cfg_obj["route"])
        if isinstance(cfg_obj.get("dns"), dict):
            dns = dict(cfg_obj["dns"])
    if tables is not None:
        # The tables are authoritative for the three moved lists, even
        # when empty: s-ui deletes the base-config key for an empty
        # list rather than falling back to a stale one.
        if tables["route_rules"]:
            route["rules"] = tables["route_rules"]
        else:
            route.pop("rules", None)
        if tables["dns_servers"]:
            dns["servers"] = tables["dns_servers"]
        else:
            dns.pop("servers", None)
        if tables["dns_rules"]:
            dns["rules"] = tables["dns_rules"]
        else:
            dns.pop("rules", None)
    for k in ("rules", "rule_set", "default_domain_resolver"):
        if route.get(k):
            cfg[k] = route[k]
    if dns:
        cfg["dns"] = dns
    cfg_label = "config/routing-tables" if tables is not None else "config"
    sources = [name for name, src in
               (("subJsonExt", ext), ("subJson", tpl), (cfg_label, cfg)) if src]
    if not sources:
        return None, None, None
    out = {}
    for key in single_keys:
        for src in (ext, tpl, cfg):
            if key in src:
                out[key] = src[key]
                break
    rules = []
    for src in (ext, tpl, cfg):
        if isinstance(src.get("rules"), list):
            rules.extend(src["rules"])
    if rules:
        out["rules"] = rules
    rule_sets = []
    seen_tags = set()
    for src in (ext, tpl, cfg):
        if isinstance(src.get("rule_set"), list):
            for rs in src["rule_set"]:
                tag = rs.get("tag") if isinstance(rs, dict) else None
                tag = tag if isinstance(tag, str) else None
                if tag and tag in seen_tags:
                    continue
                if tag:
                    seen_tags.add(tag)
                rule_sets.append(rs)
    if rule_sets:
        out["rule_set"] = rule_sets
    if not out:
        return None, None, None
    return out, "+".join(sources), None


def read_panel_routes():
    routes, source, error = _read_panel_routes()
    if error:
        print(f"sync: {error}")
    return routes, source


def build_link(client, hostname, ws_path):
    path = urllib.parse.quote(ws_path, safe="")
    remark = urllib.parse.quote(client["name"], safe="")
    return (
        f"vless://{client['uuid']}@{hostname}:443"
        f"?encryption=none&security=tls&sni={hostname}&type=ws"
        f"&path={path}&host={hostname}&fp=chrome#{remark}"
    )


def _retry_after(headers):
    """A numeric Retry-After in seconds, capped, or None."""
    try:
        value = float((headers or {}).get("Retry-After"))
    except (TypeError, ValueError, AttributeError):
        return None
    return max(0.0, min(value, RETRY_AFTER_CAP_SECONDS))


def _curl_config_value(value):
    return '"' + (value.replace("\\", "\\\\").replace('"', '\\"')
                  .replace("\n", "\\n").replace("\r", "\\r")
                  .replace("\t", "\\t")) + '"'


def _cf_http(env, method, path, body=None):
    """(status, headers, body bytes) with a hard deadline including DNS.

    urllib's socket timeout does not cover getaddrinfo, so a black-holed
    resolver could wedge a sync (and its lock) long after the watchdog
    restarted a tunnel. curl --max-time plus a subprocess belt bounds
    the whole transfer; token, URL and body go via stdin, never argv.
    """
    lines = [f"url = {_curl_config_value(CF_API + path)}",
             f"request = {_curl_config_value(method)}",
             "header = " + _curl_config_value(
                 "Authorization: Bearer " + env["CF_API_TOKEN"])]
    if body is not None:
        text = body if isinstance(body, str) else body.decode()
        lines.append(f"data-raw = {_curl_config_value(text)}")
    result = subprocess.run(
        ["curl", "-q", "-K", "-", "--silent", "--include", "--http1.1",
         "--noproxy", "*", "--proto", "=https", "--max-redirs", "0",
         "--connect-timeout", str(CF_TIMEOUT_SECONDS),
         "--max-time", str(CF_TIMEOUT_SECONDS),
         "--max-filesize", "1048576",
         "--header", "Content-Type: text/plain",
         "--header", "Expect:"],
        input=("\n".join(lines) + "\n").encode(),
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        timeout=CF_TIMEOUT_SECONDS + 2, check=False)
    head, _, payload = result.stdout.partition(b"\r\n\r\n")
    rows = head.decode(errors="replace").splitlines()
    if not rows or not rows[0].startswith("HTTP/"):
        raise OSError("no HTTP response")
    status = int(rows[0].split()[1])
    headers = {}
    for row in rows[1:]:
        if ":" in row:
            k, v = row.split(":", 1); headers[k.strip().title()] = v.strip()
    return status, headers, payload


def cf_request(env, method, path, body=None, attempts=3):
    # One Cloudflare API call, retried with backoff only on transient
    # failure (network blip, 408, 429, 5xx). Other 4xx -- 400 (bad
    # request), 401/403 (bad token), 404 (gone) -- will fail identically
    # on a retry, so report them at once instead of tripling the delay
    # on every key. The HTTP status rides along so a DELETE caller can
    # treat 404 as "already absent". Never raises.
    last = {"success": False,
            "errors": [{"code": -1, "message": "no attempt made"}]}
    for attempt in range(attempts):
        delay = 2 * (attempt + 1)
        try:
            status, headers, payload = _cf_http(env, method, path, body)
            try:
                result = json.loads(payload.decode())
                if not isinstance(result, dict):
                    raise ValueError
            except Exception:
                result = {"success": False, "errors": [
                    {"code": status, "message": "unreadable reply"}]}
            result.setdefault("http_status", status)
            if status < 400:
                return result
            last = result; last["success"] = False; last["http_status"] = status
            if 400 <= status < 500 and status not in (408, 429):
                return last
            retry_after = _retry_after(headers)
            if retry_after is not None:
                delay = retry_after
        except Exception as e:
            last = {"success": False,
                    "errors": [{"code": -1, "message": str(e)}]}
        if attempt < attempts - 1:
            time.sleep(delay)
    return last

def sub_key_path(ns, key):
    # A KV key is a URL path segment: percent-encode it. A client name
    # with a space (or any other special character) otherwise makes the
    # request itself invalid — "URL can't contain control characters" —
    # and the whole sync aborts, so the new client never reaches KV.
    # The key stored in KV keeps the original characters; only the URL
    # is encoded.
    return f"{ns}/values/sub:{urllib.parse.quote(key, safe='')}"


def kv_key_path(ns, full_key):
    return f"{ns}/values/{urllib.parse.quote(full_key, safe='')}"


def _mask(value, keep=8):
    # Shorten a credential for log output: first `keep` chars + "…".
    # The sync timer's stdout goes to the systemd journal, a persistent
    # log — full UUIDs, tunnel hostnames and sub links must never land
    # there. The real values stay in state.env, `show`, and --dry-run.
    value = str(value or "")
    return value[:keep] + "…" if len(value) > keep else value


def save_run_state(prev, last_error):
    # Record when the sync last ran and whether it failed, in the same
    # state file the installer/status reads. Preserves the previous
    # hash/uuids/etc. so a failed run still retries its KV writes next
    # time. Never raises.
    try:
        state = dict(prev or {})
        state["last_run"] = int(time.time())
        state["last_error"] = last_error
        _atomic_write_json(HASHFILE, state)
    except Exception:
        pass


def _load_prev():
    """Previous state, type-checked field by field.

    A hand-edited or half-corrupt state file (a list where a string
    belongs, a string counter) must degrade to "unknown", never crash
    the sync that would repair it. Unknown keys are dropped.
    """
    try:
        with open(HASHFILE) as handle:
            raw = json.load(handle)
    except Exception:
        return {}
    if not isinstance(raw, dict):
        return {}
    state = {}
    for key in ("hash", "server_id", "server_code"):
        if isinstance(raw.get(key), str):
            state[key] = raw[key]
    for key in ("vpn_host", "panel_host", "subjson", "routes_source",
                "last_error"):
        if raw.get(key) is None or isinstance(raw.get(key), str):
            if key in raw:
                state[key] = raw[key]
    for key in ("uuids", "names"):
        if isinstance(raw.get(key), list):
            state[key] = sorted({x for x in raw[key] if isinstance(x, str)})
    if isinstance(raw.get("sub_digests"), dict):
        state["sub_digests"] = {
            k: v for k, v in raw["sub_digests"].items()
            if isinstance(k, str) and isinstance(v, str)}
    if raw.get("panel_enabled") in ("0", "1"):
        state["panel_enabled"] = raw["panel_enabled"]
    if isinstance(raw.get("panel_host_absent"), bool):
        state["panel_host_absent"] = raw["panel_host_absent"]
    if "last_run" in raw:
        state["last_run"] = max(0, _number(raw["last_run"]))
    for key in ("meta_digest", "meta_limits_digest"):
        if isinstance(raw.get(key), str):
            state[key] = raw[key]
    if "meta_written_at" in raw:
        state["meta_written_at"] = max(0, _number(raw["meta_written_at"]))
    for key in ("vpn_host_at", "panel_host_at"):
        if key in raw:
            state[key] = _evidence_at(raw[key])
    return state


@contextlib.contextmanager
def _sync_lock(timeout=None):
    """Exclusive sync lock, waiting a bounded time.

    The timer, the tunnel path unit, the watchdog and a manual
    `sync-now` can all start a sync at once; without a lock two runs
    read the same old state and the loser's state write resurrects
    keys the winner deleted. Waiting (rather than skipping at once)
    means a run triggered by a hostname change still syncs the fresh
    hostname after the older run finishes; the bound means a wedged
    run cannot queue syncs forever.
    """
    if timeout is None:
        timeout = LOCK_TIMEOUT_SECONDS
    handle = open(LOCKFILE, "a+")
    acquired = False
    deadline = time.monotonic() + timeout
    try:
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                time.sleep(min(0.1, remaining))
        yield acquired
    finally:
        if acquired:
            fcntl.flock(handle, fcntl.LOCK_UN)
        handle.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true",
                    help="write to KV even if the digest is unchanged "
                         "(use after a Worker/KV move, or when the KV was "
                         "overwritten by another server sharing it)")
    ap.add_argument("--hostname", default=None)
    args = ap.parse_args()
    if args.dry_run:
        return _run(args)
    # Everything -- reading the old state included -- happens under the
    # lock, so a queued run always starts from the previous run's state.
    with _sync_lock() as acquired:
        if not acquired:
            print("sync: another sync is still running; skipping this run")
            return 1
        return _run(args)


def _run(args):
    env = load_state()
    prev = _load_prev()
    vpn_awaiting = False
    now = int(time.time())
    if args.hostname:
        hostname = args.hostname
        hostname_at = (_evidence_at(prev.get("vpn_host_at"), now)
                       if hostname == prev.get("vpn_host") else 0)
    else:
        # Same rule as the panel below: a new tunnel requested with no
        # hostname yet publishes nothing (the cached host is dead),
        # while a log with no evidence either way -- rotated away by
        # logrotate, missing, or spam past the bounded tail -- uses
        # the newer validated sync/watchdog cache (see _fallback_host),
        # so rotation alone should not blank every subscription.
        log_host, vpn_awaiting = tunnel_hostname_state(TLOG)
        if vpn_awaiting:
            hostname, hostname_at = None, 0
        elif log_host:
            hostname, hostname_at = log_host, now
        else:
            hostname, hostname_at = _fallback_host("vpn", prev)
    panel_enabled_bool = panel_tunnel_enabled()
    panel_enabled = "1" if panel_enabled_bool else "0"
    # A disabled panel tunnel, or one that has asked for a new tunnel
    # and has no hostname yet, must not leave its dead hostname in KV:
    # the fixed panel address would proxy to a tunnel that is gone.
    # A log with no evidence either way (missing, or spam past the
    # bounded tail) keeps the last confirmed hostname instead.
    panel_must_delete = False
    panel_awaiting = False
    if not panel_enabled_bool:
        panel_host, panel_host_at, panel_must_delete = None, 0, True
    else:
        log_host, panel_awaiting = tunnel_hostname_state(PTLOG)
        if panel_awaiting:
            panel_host, panel_host_at, panel_must_delete = None, 0, True
        elif log_host:
            panel_host, panel_host_at = log_host, now
        else:
            panel_host, panel_host_at = _fallback_host("panel", prev)
    ws_path = env.get("WS_PATH", "")
    if not ws_path.startswith("/"):
        ws_path = "/" + ws_path

    # No VPN hostname, or an unreadable DB, must not stop the panel
    # host/health keys publishing -- and "clients unknown" must never
    # be published as "no clients".
    clients, clients_error = [], None
    if hostname:
        try:
            clients = read_clients()
        except Exception as e:
            clients_error = f"cannot read clients: {e}"
    clients_known = bool(hostname) and clients_error is None
    uuid_name = {c["uuid"]: c["name"] for c in clients}

    def describe(key):
        # Log lines name the client by name; a bare UUID is a credential
        # (it is the password inside the vless link), so mask it.
        if key in uuid_name:
            return uuid_name[key]
        if re.fullmatch(r"[0-9a-fA-F-]{36}", key or ""):
            return _mask(key)
        return key

    # Stable identity of THIS server/install (first client's UUID). The
    # installer reads it back at deploy time: if a KV namespace already
    # carries another server's id, the two servers are sharing one
    # Worker + KV by mistake (see README: Multiple servers). The short
    # server code (first 8 chars) is stamped alongside it, so the
    # installer can recognise this server's namespace even when
    # state.env is gone.
    server_id = env.get("CLIENT_UUID", "")
    server_code = server_id[:8] if server_id else ""
    payload = {}
    name_keys = {}
    # Usage/expiry metadata for Subscription-Userinfo, published for
    # every enabled client (also expired/exhausted, whose sub key is
    # withheld) so status pages and apps show real limits. All clients
    # share ONE KV key (meta:all): per-client keys rewritten on every
    # traffic change exhaust the free-tier daily write cap (1,000/day)
    # within hours. The single key is rewritten at most every
    # META_WRITE_INTERVAL seconds, or immediately when a limit
    # (total/expire/client set) changes.
    meta_map = {}
    meta_limits = {}
    for c in clients:
        meta = {"upload": c.get("up", 0), "download": c.get("down", 0),
                "total": c.get("volume", 0), "expire": c.get("expiry", 0)}
        meta_map[c["uuid"]] = meta
        meta_limits[c["uuid"]] = [meta["total"], meta["expire"]]
        if "/" not in c["name"]:
            meta_map[c["name"]] = meta
            meta_limits[c["name"]] = [meta["total"], meta["expire"]]
    meta_json = json.dumps(meta_map, sort_keys=True)
    meta_digest = hashlib.sha256(meta_json.encode()).hexdigest()
    meta_limits_digest = hashlib.sha256(
        json.dumps(meta_limits, sort_keys=True).encode()).hexdigest()
    for c in clients:
        if not c.get("active", True):
            continue
        link = build_link(c, hostname, ws_path)
        b64 = base64.b64encode(link.encode()).decode()
        payload[c["uuid"]] = b64
        # s-ui builds the panel subscription link from the client NAME
        # (subURI + name), so publish the same value under sub:<name> too.
        # A name containing "/" would break the /sub/<id> path; skip it.
        if "/" not in c["name"]:
            name_keys[c["name"]] = b64
    routes, routes_source, routes_error = _read_panel_routes()
    routes_json = (json.dumps(routes, sort_keys=True, ensure_ascii=False)
                   if routes else None)

    digest = hashlib.sha256(
        json.dumps({"h": hostname, "ph": panel_host, "p": payload,
                    "n": name_keys, "r": routes_json, "s": server_id,
                    "c": server_code, "pe": panel_enabled},
                   sort_keys=True).encode()
    ).hexdigest()

    if args.dry_run:
        print(f"hostname: {hostname}")
        print(f"panel host: {panel_host}")
        print(f"clients: {len(clients)}")
        for error in (clients_error, routes_error):
            if error:
                print(f"sync: {error}")
        worker_url = env.get("WORKER_URL", "").rstrip("/")
        sub_secret = env.get("SUB_SECRET", "")
        for c in clients:
            print(f"  {c['name']} {c['uuid']}")
            print(f"    link: {build_link(c, hostname, ws_path)}")
            print(f"    sub(b64): {payload[c['uuid']]}")
            if worker_url:
                prefix = f"{worker_url}/sub/"
                if sub_secret:
                    prefix += sub_secret + "/"
                print(f"    sub by uuid: {prefix}{c['uuid']}")
                print(f"    sub by name: {prefix}{c['name']}")
            else:
                print(f"    sub by name: sub:{c['name']}")
        print(f"server id: {server_id or '(none)'}")
        print(f"panel routes: {routes_source or 'none (worker keeps built-in Iran bypass)'}")
        if routes_json:
            print(f"  {routes_json[:500]}")
        print(f"hash: {digest}")
        return 1 if (clients_error or routes_error) else 0

    state = dict(prev)
    if vpn_awaiting or not hostname:
        # A requested new tunnel, or fallback rejecting every cache,
        # means the local VPN cache is dead. Forget it even when the
        # Cloudflare keys below are missing, so a later rotated log
        # cannot resurrect it. KV is untouched by this local clearing.
        state.update(vpn_host=None, vpn_host_at=0)
    for key in ("CF_API_TOKEN", "CF_ACCOUNT_ID", "KV_NAMESPACE_ID"):
        if not env.get(key):
            print(f"sync: missing {key} in state.env, cannot write KV")
            if panel_awaiting or not panel_enabled_bool:
                # No KV delete can be attempted; at least the dead local
                # cache must not survive to a later rotated log. (With
                # keys present, a failed delete keeps the host tracked.)
                state.update(panel_host=None, panel_host_at=0)
            save_run_state(state, f"missing {key} in state.env")
            return 1
    if not hostname:
        print("sync: no tunnel hostname yet; publishing panel/health only")

    ns = f"/accounts/{env['CF_ACCOUNT_ID']}/storage/kv/namespaces/{env['KV_NAMESPACE_ID']}"
    # State moves only on a confirmed KV operation. A failed PUT keeps
    # the old value/digest, a failed DELETE keeps the key tracked, so
    # the next run retries exactly what did not land -- and every key
    # is attempted, so one bad client cannot block the hosts, health,
    # routing or the other clients. The overall hash is stamped only
    # on a fully successful run.
    sub_digests = dict(prev.get("sub_digests") or {})
    state["sub_digests"] = sub_digests
    errors = []
    operations = 0

    def put(path, value, error_prefix):
        nonlocal operations
        operations += 1
        r = cf_request(env, "PUT", path, value)
        if r.get("success"):
            return True
        errors.append(f"{error_prefix}: {r.get('errors')}")
        print(f"sync: {errors[-1]}")
        return False

    def delete(path, error_prefix):
        nonlocal operations
        operations += 1
        r = cf_request(env, "DELETE", path)
        # 404 is the desired end state: the key is already absent.
        if r.get("success") or r.get("http_status") == 404:
            return True
        errors.append(f"{error_prefix}: {r.get('errors')}")
        print(f"sync: {errors[-1]}")
        return False

    # Hosts and health first: they are what recovery depends on, and a
    # long client list must never delay or block them. --force writes
    # every present key and deletes every absent one, fixed keys
    # included, so a moved/shared KV ends up exactly as this server is.
    if hostname:
        if args.force or prev.get("vpn_host") != hostname:
            if put(f"{ns}/values/vpn:host", hostname,
                   "KV PUT vpn:host failed"):
                state.update(vpn_host=hostname, vpn_host_at=hostname_at)
                print("sync: VPN host updated")
        else:
            state.update(vpn_host=hostname, vpn_host_at=hostname_at)
    if panel_host:
        if (args.force or prev.get("panel_host") != panel_host
                or prev.get("panel_host_absent")):
            if put(f"{ns}/values/panel:host", panel_host,
                   "KV PUT panel:host failed"):
                state.update(panel_host=panel_host,
                             panel_host_at=panel_host_at,
                             panel_host_absent=False)
                # The address stays in panel-tunnel.log (and `show`); the
                # journal only needs to know that it changed.
                print("sync: panel host updated")
        else:
            state.update(panel_host=panel_host, panel_host_at=panel_host_at,
                         panel_host_absent=False)
    elif args.force or (panel_must_delete and (
            prev.get("panel_host") or not prev.get("panel_host_absent"))):
        if delete(f"{ns}/values/panel:host", "KV DELETE panel:host failed"):
            state.update(panel_host=None, panel_host_at=0, panel_host_absent=True)
            print("sync: panel host cleared")
    elif panel_must_delete:
        state.update(panel_host=None, panel_host_at=0, panel_host_absent=True)
    else:
        state.update(panel_host=None, panel_host_at=0)
    if args.force or prev.get("panel_enabled") != panel_enabled:
        if put(f"{ns}/values/health:panel_enabled", panel_enabled,
               "KV PUT health:panel_enabled failed"):
            state["panel_enabled"] = panel_enabled
    for field, kv_key, value in (("server_id", "server:id", server_id),
                                 ("server_code", "server:code", server_code)):
        if value:
            if args.force or prev.get(field) != value:
                if put(f"{ns}/values/{kv_key}", value,
                       f"KV PUT {kv_key} failed"):
                    state[field] = value
                    print(f"sync: {kv_key} stamped: "
                          f"{_mask(value) if field == 'server_id' else value}")
        elif args.force:
            # Only a force deletes identity keys: a missing CLIENT_UUID
            # in an ordinary run is more likely a broken state.env than
            # a request to un-stamp the namespace.
            if delete(f"{ns}/values/{kv_key}", f"KV DELETE {kv_key} failed"):
                state[field] = ""
    if routes_error:
        errors.append(routes_error)
        print(f"sync: {routes_error}")
    elif routes_json:
        if args.force or prev.get("subjson") != routes_json:
            if put(f"{ns}/values/panel:subjson", routes_json,
                   "KV PUT panel:subjson failed"):
                state.update(subjson=routes_json,
                             routes_source=routes_source)
                print(f"sync: panel routes updated (from {routes_source})")
        else:
            state.update(subjson=routes_json, routes_source=routes_source)
    elif args.force or prev.get("subjson"):
        if delete(f"{ns}/values/panel:subjson",
                  "KV DELETE panel:subjson failed"):
            state.update(subjson=None, routes_source=None)
            print("sync: panel routes cleared "
                  "(worker keeps built-in Iran bypass)")
    else:
        state.update(subjson=None, routes_source=None)

    if clients_error:
        errors.append(clients_error)
        print(f"sync: {clients_error}")
    if clients_known:
        sub_values = {**payload, **name_keys}
        if not sub_digests and prev.get("hash") == digest:
            # State from before per-key digests, with the overall hash
            # still matching: those keys are already in KV as-is.
            sub_digests.update(
                {k: hashlib.sha256(v.encode()).hexdigest()
                 for k, v in sub_values.items()})
        # Per-key digests: a panel host/health/routing change rewrites
        # no subscription, and one changed client rewrites only its own
        # keys. A VPN hostname change does rewrite them all -- the
        # hostname is inside every link.
        for key, value in sub_values.items():
            key_digest = hashlib.sha256(value.encode()).hexdigest()
            if not args.force and sub_digests.get(key) == key_digest:
                continue
            if put(sub_key_path(ns, key), value,
                   f"KV PUT failed for {describe(key)}"):
                sub_digests[key] = key_digest
        now = int(time.time())
        meta_due = (args.force
                    or prev.get("meta_digest") != meta_digest and (
                        prev.get("meta_limits_digest") != meta_limits_digest
                        or now - int(prev.get("meta_written_at") or 0)
                        >= META_WRITE_INTERVAL))
        if meta_due:
            if put(kv_key_path(ns, "meta:all"), meta_json,
                   "KV PUT failed for meta:all"):
                state["meta_digest"] = meta_digest
                state["meta_limits_digest"] = meta_limits_digest
                state["meta_written_at"] = now
        tracked = {"uuids": set(payload), "names": set(name_keys)}
        stale = {}
        for field in ("uuids", "names"):
            for key in prev.get(field, []):
                if key not in sub_values:
                    stale.setdefault(key, set()).add(field)
        retained = set()
        for key in sorted(stale):
            if delete(sub_key_path(ns, key),
                      f"KV DELETE failed for {describe(key)}"):
                sub_digests.pop(key, None)
            else:
                # Still in KV as far as anyone knows: stay tracked (and
                # keep the digest) so the delete is retried, not lost.
                retained.add(key)
                for field in stale[key]:
                    tracked[field].add(key)
        state["uuids"] = sorted(tracked["uuids"])
        state["names"] = sorted(tracked["names"])
        for key in list(sub_digests):
            if key not in sub_values and key not in retained:
                del sub_digests[key]

    if not errors and clients_known:
        state["hash"] = digest
    save_run_state(state, errors[0] if errors else
                   (None if hostname else "no tunnel hostname yet"))
    if errors:
        return 1
    if not hostname:
        return 0
    if not operations:
        print("sync: unchanged, no KV writes")
    else:
        # Hostnames stay in the tunnel logs and `show`; the journal
        # line does not repeat them.
        print(f"sync: {operations} KV update(s) "
              f"({len(payload)} subscription(s), "
              f"+{len(name_keys)} name keys)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
