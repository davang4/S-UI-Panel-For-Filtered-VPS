#!/usr/bin/env python3
"""Optional Telegram alerts for filtersui (stdlib plus curl).

Configuration lives in alerts.json beside this file, mode 600. Secrets are
entered with hidden prompts on the server, never on a command line and
never printed. The same file is read by the installer when it uploads
Worker secret bindings; no-alert installs have no file and are unchanged.

Telegram is the only channel, deliberately: one bot token + chat id,
shared by the external Worker monitor and the server watchdog.
Alert messages contain only a label/server code, component, status and
time -- never a tunnel hostname, subscription link, secret path, UUID or IP.
"""

import getpass
import json
import os
import subprocess
import sys
import urllib.request

DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG = os.path.join(DIR, "alerts.json")
TIMEOUT = 5


def load_config(path=CONFIG):
    """Config, type-checked: a corrupt-typed file degrades to
    "not configured" fields, never a crash in the watchdog."""
    try:
        with open(path) as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    chat = data.get("telegram_chat_id")
    if isinstance(chat, int) and not isinstance(chat, bool):
        chat = str(chat)  # a hand-edited numeric chat id still works
    return {
        "enabled": data.get("enabled") is True or data.get("enabled") == 1,
        "label": data["label"] if isinstance(data.get("label"), str) else "",
        "telegram_token": (data["telegram_token"]
                           if isinstance(data.get("telegram_token"), str) else ""),
        "telegram_chat_id": chat if isinstance(chat, str) else "",
    }


def _atomic_write_json(path, data, sort_keys=False):
    """Replace `path` atomically; mode 600 from the first byte, so a
    pre-existing loose temp file can never briefly expose a secret."""
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            fd = None
            json.dump(data, handle, sort_keys=sort_keys)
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


def save_config(config, path=CONFIG):
    _atomic_write_json(path, config, sort_keys=True)


def _curl_config_value(value):
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        return None
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _post_json(url, payload, headers=None, opener=None):
    """One POST with a hard whole-transfer deadline.

    urllib's timeout does not cover DNS (getaddrinfo), which hung
    watchdog runs to systemd's kill on 2026-12-13; curl --max-time
    covers DNS, connect, TLS and body, with the subprocess timeout as
    a belt. URL (it carries the bot token) and body go through stdin
    config, never argv. `opener` remains only as a test seam.
    """
    body = json.dumps(payload)
    if opener is not None:
        request = urllib.request.Request(
            url, data=body.encode(), method="POST",
            headers={"Content-Type": "application/json",
                     "User-Agent": "filtersui-alerts/1.0",
                     **(headers or {})})
        with opener(request, timeout=TIMEOUT) as response:
            response.read(1024)
            return 200 <= int(response.status) < 300
    quoted_url, quoted_body = _curl_config_value(url), _curl_config_value(body)
    if quoted_url is None or quoted_body is None or headers:
        return False
    result = subprocess.run(
        ["curl", "-q", "-K", "-", "--silent", "--noproxy", "*",
         "--proto", "=https", "--max-redirs", "0",
         "--connect-timeout", str(TIMEOUT), "--max-time", str(TIMEOUT),
         "--max-filesize", "4096", "--output", os.devnull,
         "--write-out", "%{http_code}",
         "--user-agent", "filtersui-alerts/1.0",
         "--header", "Content-Type: application/json"],
        input=f"url = {quoted_url}\ndata-raw = {quoted_body}\n",
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        timeout=TIMEOUT + 2, check=False)
    return 200 <= int(result.stdout.strip() or 0) < 300


def send_telegram(config, text, opener=None):
    if not isinstance(config, dict):
        return False
    token = config.get("telegram_token")
    chat = config.get("telegram_chat_id")
    token = token if isinstance(token, str) else ""
    chat = chat if isinstance(chat, (str, int)) else ""
    if not token or not chat:
        return False
    return _post_json(
        f"https://api.telegram.org/bot{token}/sendMessage",
        {"chat_id": chat, "text": text, "disable_web_page_preview": True},
        opener=opener,
    )


def send_alert(subject, text, config=None):
    """Send the one Telegram message. Returns {"telegram": bool} or {}.

    Subject is already the first line context callers choose; Telegram has
    no subject field, so include it explicitly. A provider failure never
    raises into the watchdog.
    """
    config = load_config() if config is None else config
    if not isinstance(config, dict) or not config.get("enabled"):
        return {}
    if not (config.get("telegram_token") and config.get("telegram_chat_id")):
        return {}
    try:
        return {"telegram": bool(send_telegram(config, subject + "\n" + text))}
    except Exception:
        return {"telegram": False}

def _ask(label, current="", hidden=False):
    suffix = " [keep current]" if current else ""
    prompt = f"{label}{suffix}: "
    value = getpass.getpass(prompt) if hidden else input(prompt)
    return value.strip() or current


def setup(path=CONFIG):
    old = load_config(path) or {}
    print("Telegram alerts are optional; a bot token and chat ID are required.")
    print("Secrets are hidden, stored mode 600 on this server, and never printed.")
    config = {"enabled": True}
    config["label"] = _ask("Server label (non-secret, e.g. main)", old.get("label", ""))
    config["telegram_token"] = _ask("Telegram bot token", old.get("telegram_token", ""), True)
    config["telegram_chat_id"] = _ask("Telegram chat ID", old.get("telegram_chat_id", ""))
    if not (config["telegram_token"] and config["telegram_chat_id"]):
        print("Telegram bot token and chat ID are required; nothing saved.")
        return 1
    save_config(config, path)
    print("alerts configured (secrets not shown)")
    return 0


def status_text(config=None):
    config = load_config() if config is None else config
    if not isinstance(config, dict) or not config:
        return "alerts: not configured"
    if not config.get("enabled"):
        return "alerts: off"
    telegram = bool(config.get("telegram_token") and config.get("telegram_chat_id"))
    return f"alerts: on (telegram={'yes' if telegram else 'no'})"

def _state_env(path):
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


def worker_metadata(meta_path, namespace_id, state_path, config_path=CONFIG):
    """Write Worker upload metadata without secrets on argv or stdout."""
    env = _state_env(state_path)
    if namespace_id == "-":
        # The installer passes no namespace id on argv; state.env has it.
        namespace_id = env.get("KV_NAMESPACE_ID", "")
    bindings = [{"type": "kv_namespace", "name": "SUB_KV",
                 "namespace_id": namespace_id}]
    if env.get("SUB_SECRET"):
        # secret_text, not plain_text: it is the subscription URL
        # secret, and plain bindings are readable back in the
        # Cloudflare dashboard/API. The worker reads it identically.
        bindings.append({"type": "secret_text", "name": "SUB_SECRET",
                         "text": env["SUB_SECRET"]})
    config = load_config(config_path)
    if config and config.get("enabled"):
        plain = {
            "ALERTS_ENABLED": "1",
            "ALERT_LABEL": config.get("label") or "",
            "ALERT_TELEGRAM_CHAT_ID": config.get("telegram_chat_id") or "",
        }
        secret = {
            "ALERT_TELEGRAM_TOKEN": config.get("telegram_token") or "",
        }
        bindings += [{"type": "plain_text", "name": k, "text": v}
                     for k, v in plain.items() if v]
        bindings += [{"type": "secret_text", "name": k, "text": v}
                     for k, v in secret.items() if v]
    # Reviewed 2026-12-12: the Worker uses only standard runtime APIs,
    # so a newer date would only switch on Node.js compatibility and
    # the new module registry for no benefit (docs/LEAKS_AND_UPDATES.md).
    doc = {"main_module": "worker.js", "bindings": bindings,
           "compatibility_date": "2025-01-01"}
    _atomic_write_json(meta_path, doc)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    command = argv[0] if argv else "status"
    if command == "setup":
        return setup()
    if command == "status":
        print(status_text())
        return 0
    if command == "enabled":
        config = load_config()
        return 2 if config is None else (0 if config.get("enabled") else 1)
    if command == "off":
        config = load_config()
        if config:
            config["enabled"] = False
            save_config(config)
        print("alerts: off")
        return 0
    if command == "test":
        config = load_config()
        if not config or not config.get("enabled"):
            print("alerts are not configured")
            return 1
        label = config.get("label") or "filtersui"
        results = send_alert(
            f"[{label}] filtersui alert test",
            f"filtersui alert test\nServer: {label}\nSource: server\n"
            "This is only a test; no service was changed.",
            config=config,
        )
        for name, ok in results.items():
            print(f"{name}: {'sent' if ok else 'not configured or failed'}")
        return 0 if any(results.values()) else 1
    if command == "worker-metadata" and len(argv) == 4:
        worker_metadata(argv[1], argv[2], argv[3])
        return 0
    print("usage: alerts.py setup|test|status|off", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
