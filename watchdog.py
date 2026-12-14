#!/usr/bin/env python3
"""Lightweight quick-tunnel watchdog for filtersui.

Run by a systemd timer every two minutes. The panel and sing-box core are
never restarted or signalled: this script only proves the local origins and
their public quick tunnels still answer, and restarts a tunnel after three
consecutive public failures.

Tiny-VPS rules are part of the design, not an afterthought:

* checks are sequential, with one short timeout each and no retry loop;
* a healthy run makes four bounded GETs (local/public VPN, the light
  local panel root 404, and one public panel login), reads at most the
  last 256 KiB of each tunnel log, and does no
  Cloudflare connectivity check, sync, or KV write;
* the outbound-connectivity gate runs only when a tunnel has already
  reached the failure threshold, so a provider outage cannot cause
  hostname churn;
* at most one tunnel is restarted per run, followed by one sync only when
  a new hostname actually appeared;
* disabled, masked, inactive, activating, and deactivating units are left
  alone. In particular, ``panel-off`` disables the panel tunnel and the
  watchdog never resurrects it.

State (mode 600) contains failure counters, restart timestamps, and the
last known tunnel URL for each tunnel. A quick-tunnel hostname is not a
secret, but it is still never printed; the cache exists so error spam
pushing the URL beyond the bounded log tail cannot by itself restart a
healthy tunnel. The secret panel path and every other secret stay out of
both state and journal. Stdlib plus curl, which the installer already requires: curl's
--max-time bounds DNS too, whereas urllib's socket timeout does not
cover getaddrinfo (the 2026-12-13 outage hung whole runs in DNS).
"""

import fcntl
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone

try:
    import alerts
except Exception:  # alerts are optional; recovery must never depend on them
    alerts = None

DIR = os.path.dirname(os.path.abspath(__file__))
STATE_ENV = os.path.join(DIR, "state.env")
STATE_FILE = os.path.join(DIR, "watchdog-state.json")
LOCK_FILE = os.path.join(DIR, "watchdog.lock")
TLOG = os.path.join(DIR, "tunnel.log")
PTLOG = os.path.join(DIR, "panel-tunnel.log")
SYNC_STATE = os.path.join(DIR, "sync-state.json")

FAILURE_THRESHOLD = 3
COOLDOWN_SECONDS = 15 * 60
LOCAL_TIMEOUT = 2
PUBLIC_TIMEOUT = 5
GATE_TIMEOUT = 5
LOG_TAIL_BYTES = 256 * 1024
RESTART_WAIT_SECONDS = 45
RESTART_POLL_SECONDS = 2
CONNECTIVITY_URL = "https://www.cloudflare.com/cdn-cgi/trace"
SYSTEMCTL_SHOW_TIMEOUT = 5
SYSTEMCTL_RESTART_TIMEOUT = 30
SYNC_TIMEOUT = 60
ALERT_THRESHOLD = 2
ALERT_REMINDER_SECONDS = 6 * 60 * 60
SYNC_STALE_SECONDS = 600
# Telegram is notification, not recovery: cap attempts per run so a
# black-holed network can never eat the systemd budget. Pending
# messages stay pending for the next tick.
MAX_ALERT_ATTEMPTS_PER_RUN = 3
NOT_FOUND_MIN_LINES = 3
NOT_FOUND_RECENT_SECONDS = 5 * 60
NOT_FOUND_SPREAD_SECONDS = 90
ALERT_COMPONENTS = ("local_vpn", "local_panel", "outbound", "sync",
                    "tunnel_vpn", "tunnel_panel")
# Telegram delivery failure: retry next tick, then bounded backoff.
ALERT_RETRY_SECONDS = (90, 10 * 60, 30 * 60, 60 * 60)
# The VLESS WebSocket inbound answers its root with 404. 400/405 are the
# only other codes accepted as proof that the origin itself answered a
# plain GET; every 5xx (including Cloudflare 520-527/530/531), 1016, 0,
# redirects, and unexpected codes are unhealthy rather than "not listed".
HEALTHY_VPN_CODES = {400, 404, 405}
TUNNELS = ("vpn", "panel")
TUNNEL_URL_RE = re.compile(r"https://[a-z0-9-]+\.trycloudflare\.com")
HOSTNAME_RE = re.compile(
    r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.trycloudflare\.com")
# filtersui-capability: timestamped-tunnel-cache-v1
UNIT_START_TOLERANCE_SECONDS = 2


def vpn_healthy(code):
    return code in HEALTHY_VPN_CODES


def _curl_config_value(value):
    """One quoted curl-config value, or None for control characters."""
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        return None
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def http_status(url, timeout):
    """Return one HTTP status, or 0 on any network/timeout failure.

    curl, not urllib, deliberately. urllib's timeout is a socket
    timeout: getaddrinfo runs before any socket exists and is bounded
    only by the resolver (nameservers x attempts), and a multi-address
    answer can spend the timeout again per address. On 2026-12-13
    sequential DNS-black-holed probes and Telegram attempts hung
    watchdog runs to systemd's 240s kill, so counters were never saved
    and a dead tunnel was never restarted. curl --max-time is a hard
    whole-transfer deadline including DNS, connect, TLS and body; the
    subprocess timeout is a belt over that. The URL goes through stdin
    config, never argv, so the secret panel path stays out of ps.
    No redirects, at most 1 KiB of body, no page assets.
    """
    quoted = _curl_config_value(url)
    if quoted is None:
        return 0
    try:
        result = subprocess.run(
            ["curl", "-q", "-K", "-", "--silent", "--noproxy", "*",
             "--proto", "=http,https", "--max-redirs", "0",
             "--connect-timeout", str(timeout), "--max-time", str(timeout),
             "--max-filesize", "1024", "--output", os.devnull,
             "--write-out", "%{http_code}",
             "--user-agent", "filtersui-watchdog",
             "--header", "Accept-Encoding: identity",
             "--header", "Connection: close"],
            input=f"url = {quoted}\n", stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, timeout=timeout + 2,
            check=False)
        # 63 is --max-filesize (headers/status are real); a timeout or
        # transport error after headers is not health.
        if result.returncode not in (0, 63):
            return 0
        return int(result.stdout.strip() or 0)
    except Exception:
        return 0

def load_env(path=STATE_ENV):
    env = {}
    try:
        with open(path) as handle:
            for line in handle:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    key, value = line.split("=", 1)
                    env[key.strip()] = value.strip().strip('"').strip("'")
    except OSError:
        pass
    return env


def _port(env, key):
    """A configured port, or None. Never invent a default: on a shared
    VPS the default could belong to another service entirely."""
    try:
        value = int(str(env.get(key) or "").strip())
    except (TypeError, ValueError):
        return None
    return value if 1 <= value <= 65535 else None


def panel_base_path(env):
    base = env.get("PANEL_BASE_PATH") or "/app/"
    if not base.startswith("/"):
        base = "/" + base
    if not base.endswith("/"):
        base += "/"
    return base


def _safe_int(value):
    """A state counter/timestamp, or 0 when it is corrupt-typed."""
    if isinstance(value, bool):
        return 0
    try:
        return max(0, int(value))
    except (TypeError, ValueError, OverflowError):
        return 0


def _evidence_at(value, now=None):
    """A cache-evidence epoch, or 0 for legacy/corrupt/future values."""
    at = _safe_int(value)
    now = int(time.time()) if now is None else int(now)
    return at if at <= now + 300 else 0


def unit_start(unit):
    """ActiveEnterTimestamp as epoch seconds, or None.

    Fallback-only and bounded. No systemd, an old systemctl without
    ``--timestamp=unix``, or an inactive unit returns None and the
    caller uses cache timestamps alone.
    """
    try:
        out = _systemctl("show", unit, "-p", "ActiveEnterTimestamp",
                         "--value", "--timestamp=unix").stdout.strip()
        value = int(out)
    except Exception:
        return None
    return value if value > 0 else None


def tunnel_url_state(logfile, tail_bytes=LOG_TAIL_BYTES):
    """(URL, awaiting_new_URL) from a bounded log tail.

    Only the segment after the last quick-tunnel request in the tail is
    trusted when that marker is present. If error spam has pushed the
    marker out of the tail but a URL remains, the last URL is still the
    best bounded evidence; reading an unbounded log every two minutes is
    exactly what this watchdog must not do. `awaiting` separates "a new
    tunnel was requested and has no URL yet" -- when the cached old URL
    belongs to a dead process and must not be probed or trusted -- from
    mere absence of evidence, when the cache is exactly what saves a
    healthy tunnel from log spam.
    """
    try:
        size = os.path.getsize(logfile)
        with open(logfile, "rb") as handle:
            handle.seek(max(0, size - tail_bytes))
            text = handle.read(tail_bytes).decode(errors="replace")
    except OSError:
        return None, False
    marker = text.rfind("Requesting new quick Tunnel")
    segment = text[marker:] if marker >= 0 else text
    urls = TUNNEL_URL_RE.findall(segment)
    if urls:
        return urls[-1], False
    return None, marker >= 0


def tunnel_url(logfile, tail_bytes=LOG_TAIL_BYTES):
    return tunnel_url_state(logfile, tail_bytes)[0]


_NOT_FOUND_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})Z?\b.*"
    r"Unauthorized: Tunnel not found", re.M)


def tunnel_not_found_at(logfile, tail_bytes=LOG_TAIL_BYTES):
    """Epoch of the last definitive 'Tunnel not found', or None.

    A quick tunnel Cloudflare has forgotten can never register again;
    only a restart (a new tunnel) fixes it. Safeguards: only the
    segment after the last quick-tunnel request in the bounded tail,
    at least NOT_FOUND_MIN_LINES rejections, and none of them followed
    by a successful registration. Callers must still require a healthy
    local origin and an unhealthy public probe, so a stale log line
    alone can never restart a working tunnel. A rejection is also
    proof cloudflared reached Cloudflare at that moment.
    """
    try:
        size = os.path.getsize(logfile)
        with open(logfile, "rb") as handle:
            handle.seek(max(0, size - tail_bytes))
            text = handle.read(tail_bytes).decode(errors="replace")
    except OSError:
        return None
    marker = text.rfind("Requesting new quick Tunnel")
    if marker >= 0:
        text = text[marker:]
    registered = text.rfind("Registered tunnel connection")
    matches = [m for m in _NOT_FOUND_RE.finditer(text)
               if m.start() > registered]
    stamps = []
    for m in matches:
        try:
            stamps.append(int(datetime.strptime(
                m.group(1), "%Y-%m-%dT%H:%M:%S"
            ).replace(tzinfo=timezone.utc).timestamp()))
        except ValueError:
            continue
    # cloudflared has several connections, so one instant can print
    # several rejections during startup propagation. Require duration.
    if (len(stamps) < NOT_FOUND_MIN_LINES
            or max(stamps) - min(stamps) < NOT_FOUND_SPREAD_SECONDS):
        return None
    return max(stamps)


def default_state():
    state = {
        name: {"failures": 0, "last_restart": 0, "url": "", "url_at": 0}
        for name in TUNNELS
    }
    state["alerts"] = {
        name: {"failures": 0, "down": False, "notified": False,
               "last_alert": 0,
               "pending_kind": "", "pending_title": "",
               "pending_detail": "", "attempts": 0, "next_retry": 0,
               "failed_channels": []}
        for name in ALERT_COMPONENTS
    }
    return state


def load_state(path=STATE_FILE):
    state = default_state()
    try:
        with open(path) as handle:
            raw = json.load(handle)
    except (OSError, ValueError):
        return state
    if not isinstance(raw, dict):
        return state
    for name in TUNNELS:
        item = raw.get(name)
        if not isinstance(item, dict):
            continue
        for key in ("failures", "last_restart"):
            state[name][key] = _safe_int(item.get(key))
        url = item.get("url")
        if (isinstance(url, str) and url.startswith("https://")
                and HOSTNAME_RE.fullmatch(url[8:])):
            state[name]["url"] = url
            state[name]["url_at"] = _evidence_at(item.get("url_at"))
    raw_alerts = raw.get("alerts") if isinstance(raw.get("alerts"), dict) else {}
    for name in ALERT_COMPONENTS:
        item = raw_alerts.get(name)
        if not isinstance(item, dict):
            continue
        for key in ("failures", "last_alert", "attempts", "next_retry"):
            state["alerts"][name][key] = _safe_int(item.get(key))
        state["alerts"][name]["down"] = item.get("down") is True
        for key in ("pending_title", "pending_detail"):
            if isinstance(item.get(key), str):
                state["alerts"][name][key] = item[key][:200]
        if item.get("pending_kind") in ("down", "still down", "recovered"):
            state["alerts"][name]["pending_kind"] = item["pending_kind"]
        # State from before `notified`: a stamped last_alert is exactly
        # "a down message was delivered and no recovery has cleared it".
        state["alerts"][name]["notified"] = (
            item["notified"] is True if isinstance(item.get("notified"), bool)
            else state["alerts"][name]["last_alert"] > 0)
        failed = item.get("failed_channels")
        if isinstance(failed, list):
            state["alerts"][name]["failed_channels"] = [
                x for x in failed if x in ("telegram", "alert")]
    return state


def save_state(state, path=STATE_FILE):
    """Atomically replace the small state file, mode 600."""
    tmp = f"{path}.tmp.{os.getpid()}"
    # 600 from the first byte, fchmod'ed in case a loose temp file was
    # already sitting there: state names the tunnel URLs.
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            fd = None
            json.dump(state, handle, sort_keys=True)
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


def _systemctl(*args, timeout=SYSTEMCTL_SHOW_TIMEOUT):
    return subprocess.run(
        ["systemctl", *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=timeout,
        check=False,
    )


def service_state(service):
    """Return (active_state, unit_file_state), empty strings if unknown."""
    try:
        result = _systemctl(
            "show", service, "-p", "ActiveState", "-p", "UnitFileState"
        )
    except Exception:
        return "", ""
    values = {}
    for line in result.stdout.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value.strip()
    return values.get("ActiveState", ""), values.get("UnitFileState", "")


def service_may_be_checked(active_state, unit_file_state):
    """Only active/failed, non-disabled units are watchdog business.

    Inactive is respected even when enabled: an operator may have stopped
    a tunnel deliberately without disabling it. systemd's own
    Restart=on-failure owns ordinary process crashes; a unit left in
    ``failed`` is the one stopped state that is clearly not intentional.
    """
    if unit_file_state in ("disabled", "masked", "masked-runtime"):
        return False
    return active_state in ("active", "failed")


def restart_service(service):
    try:
        return _systemctl(
            "restart", service, timeout=SYSTEMCTL_RESTART_TIMEOUT
        ).returncode == 0
    except Exception:
        return False


def run_sync():
    try:
        result = subprocess.run(
            [sys.executable, os.path.join(DIR, "sync.py")],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=SYNC_TIMEOUT,
            check=False,
        )
    except Exception:
        return False
    # sync.py already masks secrets in its own output.
    for line in result.stdout.splitlines():
        print(line)
    return result.returncode == 0


class Watchdog:
    """One watchdog run, with injectable edges for tests."""

    def __init__(
        self,
        env=None,
        state=None,
        now=None,
        status_fn=http_status,
        service_state_fn=service_state,
        restart_fn=restart_service,
        sync_fn=run_sync,
        url_fn=tunnel_url,
        url_state_fn=None,
        sleep_fn=time.sleep,
        log_fn=print,
        tunnel_log=TLOG,
        panel_log=PTLOG,
        state_saver=None,
        alert_fn=None,
        alerts_config="auto",
        sync_state_path=SYNC_STATE,
        not_found_fn=tunnel_not_found_at,
        unit_start_fn=unit_start,
    ):
        self.env = load_env() if env is None else env
        self.state = load_state() if state is None else state
        self.now = int(time.time()) if now is None else int(now)
        self.status_fn = status_fn
        self.service_state_fn = service_state_fn
        self.restart_fn = restart_fn
        self.sync_fn = sync_fn
        self.url_fn = url_fn
        self.url_state_fn = url_state_fn or (
            tunnel_url_state if url_fn is tunnel_url
            else lambda path: (url_fn(path), False))
        self.sleep_fn = sleep_fn
        self.log_fn = log_fn
        self.tunnel_log = tunnel_log
        self.panel_log = panel_log
        self.state_saver = state_saver
        self._gate_result = None
        self.not_found_fn = not_found_fn
        self.unit_start_fn = unit_start_fn
        self._alert_attempts = 0
        self._persisted = None
        self._outbound_back = False
        self.sync_state_path = sync_state_path
        if alerts_config == "auto":
            alerts_config = alerts.load_config() if alerts else None
        self.alerts_config = alerts_config if isinstance(alerts_config, dict) else {}
        self.alert_fn = alert_fn
        self.alerts_enabled = alert_fn is not None or bool(
            self.alerts_config.get("enabled"))
        for _name in TUNNELS:
            if not isinstance(self.state.get(_name), dict):
                self.state[_name] = default_state()[_name]
            else:
                for _key, _value in default_state()[_name].items():
                    self.state[_name].setdefault(_key, _value)
        if not isinstance(self.state.get("alerts"), dict):
            self.state["alerts"] = default_state()["alerts"]
        for _name in ALERT_COMPONENTS:
            if not isinstance(self.state["alerts"].get(_name), dict):
                self.state["alerts"][_name] = default_state()["alerts"][_name]
            else:
                for _key, _value in default_state()["alerts"][_name].items():
                    self.state["alerts"][_name].setdefault(_key, _value)
        self._persisted = json.dumps(self.state, sort_keys=True)

    def _persist(self):
        """Save state now if it changed.

        Counters used to be saved only at the end of the run, so a run
        killed by systemd (or a reboot) forgot every failure it had
        seen and the next run started from zero -- forever, during a
        DNS black hole. The file is small and unchanged healthy state
        writes nothing.
        """
        if not self.state_saver:
            return
        snapshot = json.dumps(self.state, sort_keys=True)
        if snapshot != self._persisted:
            try:
                self.state_saver(self.state)
            except OSError:
                # Disk-full/read-only must not abort recovery; keep the
                # in-memory state and do not retry fsync all run.
                self.log_fn("watchdog: state write failed; continuing")
            self._persisted = snapshot

    def _alert(self, title, kind, detail):
        """Return {configured_channel: bool}; never raise into recovery."""
        if not self.alerts_enabled:
            return {}
        label = (self.alerts_config.get("label")
                 or self.env.get("SERVER_CODE") or "filtersui")
        when = datetime.fromtimestamp(self.now, timezone.utc).isoformat()
        text = (f"filtersui {kind}\nServer: {label}\nSource: server watchdog\n"
                f"Component: {title}\nStatus: {detail}\nTime: {when}")
        try:
            if self.alert_fn:
                result = self.alert_fn(f"[{label}] {title} {kind}", text)
                return result if isinstance(result, dict) else {"alert": True}
            if alerts:
                return alerts.send_alert(
                    f"[{label}] {title} {kind}", text,
                    config=self.alerts_config) or {}
        except Exception:
            return {"alert": False}
        return {}

    def _queue_alert(self, key, title, kind, detail):
        item = self.state["alerts"][key]
        if item.get("pending_kind") != kind:
            item.update(pending_kind=kind, pending_title=title,
                        pending_detail=detail, attempts=0, next_retry=0)
        else:
            item.update(pending_title=title, pending_detail=detail)
        self._deliver_pending(key)

    @staticmethod
    def _clear_pending(item):
        item.update(pending_kind="", pending_title="", pending_detail="",
                    attempts=0, next_retry=0)

    def _deliver_pending(self, key):
        try:
            self._deliver_pending_inner(key)
        finally:
            self._persist()

    def _deliver_pending_inner(self, key):
        item = self.state["alerts"][key]
        kind = item.get("pending_kind") or ""
        if not kind or self.now < _safe_int(item.get("next_retry")):
            return
        if (self.alerts_enabled
                and self._alert_attempts >= MAX_ALERT_ATTEMPTS_PER_RUN):
            return  # stays pending; next tick
        self._alert_attempts += 1
        self._persist()  # pending message survives a kill mid-send
        results = self._alert(item.get("pending_title") or key, kind,
                              item.get("pending_detail") or "")
        if not results:  # alerts on, but no server channel configured
            self._clear_pending(item)
            item.update(notified=False, failed_channels=[])
            return
        failed = sorted(name for name, ok in results.items() if not ok)
        item["failed_channels"] = failed
        if failed:
            self.log_fn("watchdog: alert channel failure: " + ",".join(failed))
        if any(results.values()):
            # `notified` is what the recipient actually knows: set only
            # when a down message lands, cleared only when a recovery
            # lands. An incident whose down message never got through
            # therefore produces no orphan "recovered" either.
            if kind in ("down", "still down"):
                item.update(last_alert=self.now, notified=True)
            elif kind == "recovered":
                item.update(last_alert=0, notified=False)
            self._clear_pending(item)
            return
        attempts = _safe_int(item.get("attempts")) + 1
        item["attempts"] = attempts
        delay = ALERT_RETRY_SECONDS[
            min(attempts - 1, len(ALERT_RETRY_SECONDS) - 1)]
        item["next_retry"] = self.now + delay

    def _supersede_recovery(self, item):
        """Drop an undelivered recovery that is no longer true.

        The original incident simply continues: the recipient already
        knows it is down, so only the reminder clock applies.
        """
        if item.get("pending_kind") != "recovered":
            return False
        self._clear_pending(item)
        item.update(down=True, failures=1)
        return True

    def _observe(self, key, title, healthy, detail, threshold=ALERT_THRESHOLD):
        """One component's alert state machine, fed every observation.

        Down once at the threshold, one reminder per reminder window,
        recovered once -- and only for an incident the recipient was
        actually told about. A pending recovery is superseded the
        moment the component is unhealthy again, so a stale "recovered"
        can never be delivered into a live outage.
        """
        item = self.state["alerts"][key]
        if healthy:
            was_down = item.get("down") is True
            item.update(failures=0, down=False)
            if item.get("pending_kind") == "recovered":
                item.update(pending_title=title, pending_detail=detail)
                self._deliver_pending(key)
            elif was_down and item.get("notified"):
                self._queue_alert(key, title, "recovered", detail)
            else:
                # Never notified (or no incident): drop any undelivered
                # down message instead of following it with a recovery
                # for an outage nobody heard about.
                self._clear_pending(item)
                item.update(notified=False, last_alert=0)
            self._persist()
            return
        if self._supersede_recovery(item):
            pass  # incident continues; see _supersede_recovery
        else:
            item["failures"] = min(threshold,
                                   _safe_int(item.get("failures")) + 1)
        if item["failures"] >= threshold and not item.get("down"):
            item.update(down=True, notified=False, last_alert=0)
            self._queue_alert(key, title, "down", detail)
        elif item.get("down") and item.get("pending_kind"):
            # Same incident, undelivered: retry only when backoff is due.
            item.update(pending_title=title, pending_detail=detail)
            self._deliver_pending(key)
        elif (item.get("down") and not item.get("notified")
              and item["failures"] >= threshold):
            # Down, but nobody was ever told (alerts were off or had no
            # channel when it started): say so now that we can.
            self._queue_alert(key, title, "down", detail)
        elif (item.get("down") and item.get("notified")
              and item["failures"] >= threshold
              and _safe_int(item.get("last_alert"))
              and self.now - _safe_int(item.get("last_alert"))
              >= ALERT_REMINDER_SECONDS):
            self._queue_alert(key, title, "still down", detail)
        self._persist()

    def _check_sync(self):
        # One small local file, no request and no panel load.
        try:
            with open(self.sync_state_path) as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            return
        if not isinstance(data, dict):
            return
        last_run = _safe_int(data.get("last_run"))
        age = self.now - last_run
        if isinstance(data.get("last_error"), str) and data["last_error"]:
            self._observe("sync", "Subscription sync", False,
                          "last sync reported an error")
        elif last_run and age > SYNC_STALE_SECONDS:
            self._observe("sync", "Subscription sync", False,
                          f"last sync {age}s ago")
        elif last_run:
            self._observe("sync", "Subscription sync", True, "sync fresh")

    def _fallback_url(self, name, spec):
        """Newer validated watchdog/sync cache, fallback-only.

        Called only when an active tunnel's bounded log tail has no
        URL and no new-tunnel marker, so a healthy run with log
        evidence reads no extra file and makes no extra systemctl
        call. Legacy timestamps are 0 (any timestamped cache wins; an
        exact tie keeps the watchdog). A timestamped cache from
        clearly before the unit started belongs to a previous process
        and is rejected; legacy caches cannot be judged that way and
        stay for upgrade compatibility. If systemd cannot answer, the
        timestamps alone decide. The adopted epoch is the original
        log-evidence time, never refreshed by reuse.
        """
        item = self.state[name]
        candidates = []
        url = item.get("url")
        if (isinstance(url, str) and url.startswith("https://")
                and HOSTNAME_RE.fullmatch(url[8:])):
            candidates.append((_evidence_at(item.get("url_at"), self.now), 1, url))
        try:
            if os.path.getsize(self.sync_state_path) <= 4 * 1024 * 1024:
                with open(self.sync_state_path) as handle:
                    data = json.load(handle)
                if isinstance(data, dict):
                    host = data.get(name + "_host")
                    if isinstance(host, str) and HOSTNAME_RE.fullmatch(host):
                        candidates.append((
                            _evidence_at(data.get(name + "_host_at"), self.now),
                            0, "https://" + host))
        except Exception:
            pass
        if candidates and any(at for at, _, _ in candidates):
            started = self.unit_start_fn(spec["service"])
            if started is not None:
                candidates = [c for c in candidates
                              if not c[0]
                              or started <= c[0] + UNIT_START_TOLERANCE_SECONDS]
        if not candidates:
            item.update(url="", url_at=0)
            return None
        at, _, url = max(candidates)
        item.update(url=url, url_at=at)
        return url

    def _specs(self):
        panel_port = _port(self.env, "PANEL_PORT")
        inbound_port = _port(self.env, "IN_PORT")
        base = panel_base_path(self.env)
        # Panel speed: the local check is the hidden root 404, not a
        # second login render. The one public secret-login 200 still
        # proves the real end-to-end path. A root-mounted panel has no
        # hidden root, so only that unusual shape checks login locally.
        if base == "/":
            panel_local_path, panel_local_code = "/login", 200
        else:
            panel_local_path, panel_local_code = "/", 404
        return {
            "vpn": {
                "service": "sui-tunnel",
                "log": self.tunnel_log,
                "port": inbound_port,
                "port_key": "IN_PORT",
                "local_url": (
                    f"http://127.0.0.1:{inbound_port}/"
                    if inbound_port else None
                ),
                "public_path": "/",
                "local_healthy": vpn_healthy,
                "public_healthy": vpn_healthy,
            },
            "panel": {
                "service": "sui-panel-tunnel",
                "log": self.panel_log,
                "port": panel_port,
                "port_key": "PANEL_PORT",
                "local_url": (
                    f"http://127.0.0.1:{panel_port}{panel_local_path}"
                    if panel_port else None
                ),
                "public_path": f"{base}login",
                "local_healthy": lambda code: code == panel_local_code,
                "public_healthy": lambda code: code == 200,
            },
        }

    def _connectivity_back(self):
        if self._gate_result is None:
            # Any HTTP answer at all -- 403/429 included -- proves the
            # outbound path works; only 000 (no answer) is an outage.
            self._gate_result = (
                self.status_fn(CONNECTIVITY_URL, GATE_TIMEOUT) != 0
            )
        return self._gate_result

    def _wait_for_new_url(self, logfile, old_url):
        waited = 0
        while waited < RESTART_WAIT_SECONDS:
            self.sleep_fn(RESTART_POLL_SECONDS)
            waited += RESTART_POLL_SECONDS
            url = self.url_fn(logfile)
            if url and url != old_url:
                return url
        return None

    def _maybe_restart(self, name, spec, old_url, outbound_proven=False):
        item = self.state[name]
        if _safe_int(item.get("failures")) < FAILURE_THRESHOLD:
            return False
        last = _safe_int(item.get("last_restart"))
        if last > self.now + 300:
            last = 0  # clock step, not a real cooldown
        if self.now - last < COOLDOWN_SECONDS:
            self.log_fn(f"watchdog: {name} tunnel still failing; cooldown")
            return False
        if not outbound_proven and not self._connectivity_back():
            self._observe("outbound", "Outbound network", False,
                          "Cloudflare connectivity check failed", threshold=1)
            self.log_fn(
                f"watchdog: {name} tunnel failing, but outbound "
                "Cloudflare connectivity is down; not restarting"
            )
            return False

        if not outbound_proven:
            self._outbound_back = True  # notified after recovery work
        # Stamp the cooldown before the attempt: a failed restart must not
        # become a restart loop on the next timer tick.
        item["last_restart"] = self.now
        self._persist()
        self.log_fn(f"watchdog: restarting {name} tunnel only")
        if not self.restart_fn(spec["service"]):
            self.log_fn(f"watchdog: {name} tunnel restart failed")
            return True
        # The old hostname belongs to the stopped process. Clear it
        # before waiting so a slow start cannot resurrect stale cache.
        item.update(url="", url_at=0)
        self._persist()
        new_url = self._wait_for_new_url(spec["log"], old_url)
        if not new_url:
            self.log_fn(f"watchdog: {name} tunnel has no new hostname yet")
            return True
        item.update(url=new_url, url_at=self.now)
        item["failures"] = 0
        self._persist()
        synced = self.sync_fn()
        # No "recovered" alert here: a fresh hostname is not proof the
        # tunnel answers. The alert state machine stays down until a
        # public probe actually observes it healthy (next tick, no
        # extra request now), and only then is recovery sent.
        if synced:
            self.log_fn(f"watchdog: {name} tunnel restarted and synced")
        else:
            self.log_fn(
                f"watchdog: {name} tunnel restarted; sync failed and "
                "the sync timer will retry"
            )
        return True

    def run(self):
        specs = self._specs()
        restarted = False
        # VPN first; at most one restart in a run keeps a tiny VPS calm and
        # bounds the runtime. The other tunnel is handled next tick.
        for name in TUNNELS:
            spec = specs[name]
            if spec["port"] is None:
                self.log_fn(
                    f"watchdog: {name} tunnel skipped; "
                    f"{spec['port_key']} missing or invalid in state.env"
                )
                self.state[name]["failures"] = 0
                continue
            active_state, unit_file_state = self.service_state_fn(spec["service"])
            if not service_may_be_checked(active_state, unit_file_state):
                self.state[name]["failures"] = 0
                continue

            local_code = self.status_fn(spec["local_url"], LOCAL_TIMEOUT)
            if not spec["local_healthy"](local_code):
                self.state[name]["failures"] = 0
                self._persist()
            self._observe(
                f"local_{name}",
                "Local VPN inbound" if name == "vpn" else "Local panel",
                spec["local_healthy"](local_code),
                f"HTTP {local_code or '000'}",
            )
            if not spec["local_healthy"](local_code):
                # A dead origin is never fixed by rotating a tunnel, and
                # the panel/core are explicitly outside this script. An
                # undelivered tunnel recovery is no longer true, though.
                self._supersede_recovery(self.state["alerts"][f"tunnel_{name}"])
                self.state[name]["failures"] = 0
                continue

            item = self.state[name]
            log_url, awaiting = (
                self.url_state_fn(spec["log"])
                if active_state == "active" else (None, False)
            )
            if log_url:
                # Stamp only a changed or legacy URL: the same log URL
                # every tick must not turn a healthy no-write run into
                # a state write every two minutes.
                if item.get("url") != log_url or not _evidence_at(
                        item.get("url_at"), self.now):
                    item.update(url=log_url, url_at=self.now)
                url = log_url
            elif awaiting:
                # A new tunnel was requested: the cached URL belongs to
                # the stopped process, so probing it could call a dead
                # hostname healthy (or churn on its failure).
                item.update(url="", url_at=0)
                url = None
            elif active_state == "active":
                # No log evidence only: newer sync/watchdog cache, with
                # the unit-start guard. Error spam alone should not
                # make a healthy active tunnel look absent.
                url = self._fallback_url(name, spec)
            else:
                url = None
            if url:
                public_code = self.status_fn(
                    url + spec["public_path"], PUBLIC_TIMEOUT
                )
                healthy = spec["public_healthy"](public_code)
                detail = f"public HTTP {public_code or '000'}"
            else:
                healthy = False
                detail = "no current tunnel hostname"
            # Definitive death is checked only on an unhealthy public
            # probe (healthy runs read nothing extra): Cloudflare
            # forgetting the quick tunnel will not heal by waiting out
            # the normal threshold.
            not_found_at = (self.not_found_fn(spec["log"])
                            if not healthy and active_state == "active"
                            else None)
            # Counters first, persisted, then notification: a slow or
            # killed Telegram attempt must never erase the failure or
            # block the restart decision below.
            if healthy:
                item["failures"] = 0
            elif not_found_at is not None:
                item["failures"] = FAILURE_THRESHOLD
                detail = "Cloudflare reports tunnel not found"
            else:
                item["failures"] = min(
                    FAILURE_THRESHOLD, _safe_int(item.get("failures")) + 1)
            self._persist()
            if healthy:
                self._observe(
                    f"tunnel_{name}",
                    "VPN tunnel" if name == "vpn" else "Panel tunnel",
                    True, detail)
                if self.state["alerts"]["outbound"].get("down"):
                    self._observe("outbound", "Outbound network", True,
                                  "public tunnel answers again", threshold=1)
                continue
            if not restarted:
                # A recent rejection proves cloudflared reached
                # Cloudflare, so a broken resolver for the gate hostname
                # cannot veto recovery. An old one still goes through
                # the gate: no churn in a true outbound outage, and the
                # persisted threshold retries every tick until it ends.
                recent = (not_found_at is not None
                          and 0 <= self.now - not_found_at
                          <= NOT_FOUND_RECENT_SECONDS)
                restarted = self._maybe_restart(
                    name, spec, url or item.get("url") or None,
                    outbound_proven=recent)
            # Recovery first, notification second. A fresh hostname is
            # still observed unhealthy here; recovery is only sent when
            # a later public probe proves it.
            self._observe(
                f"tunnel_{name}",
                "VPN tunnel" if name == "vpn" else "Panel tunnel",
                False, detail)
        if self._outbound_back:
            self._observe("outbound", "Outbound network", True,
                          "Cloudflare connectivity is back", threshold=1)
        self._check_sync()
        # Retry a due pending message even if its component was not
        # observed this tick; backoff prevents a second attempt this run.
        for key in ALERT_COMPONENTS:
            self._deliver_pending(key)
        self._persist()
        return self.state


def main():
    # systemd will not overlap a oneshot unit with itself; the lock also
    # covers a manual run racing the timer.
    lock = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("watchdog: another run is active; skipping")
        return 0
    watchdog = Watchdog(state_saver=save_state)
    watchdog.run()  # _persist writes only changed state
    return 0


if __name__ == "__main__":
    sys.exit(main())
