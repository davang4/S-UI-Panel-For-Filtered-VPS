#!/usr/bin/env bash
# S-UI-Panel-For-Filtered-VPS — s-ui panel + Cloudflare quick tunnels + Workers subscription.
# Isolated install: ~/sui-vpn + units sui-panel / sui-tunnel / sui-panel-tunnel /
# sui-sync(.timer). Panel binds 127.0.0.1 only and is reachable from the
# internet only through its own quick tunnel under a secret base path
# (webPath, generated on-server). Inbound binds 127.0.0.1 only.
# Opens NO public ports, changes NO firewall, touches nothing else on the server.
# Ports are overridable: PANEL_PORT / SUB_PORT / IN_PORT env vars.
# If a port is already taken by another program, the installer says so
# and lets you type a different one (Enter = a random free port), or
# picks one itself when stdin is not a terminal (e.g. pasted into tmux).
# Resolved ports are saved in state.env, so re-runs keep them.
# s-ui is fetched from its GitHub releases and defaults to the NEWEST
# release (latest/download), so a fresh install always gets the current
# version. Set SUI_VERSION=x.y.z to pin one deliberately instead, e.g.
# after a new release breaks something. cloudflared is checked the
# same way and updated only from a SHA-256-verified GitHub release
# (CFD_VERSION=x.y.z pins it). Every maintenance change runs both
# checks: see check_and_update_binaries and docs/LEAKS_AND_UPDATES.md.
set -u
# Secrets live all over this install (state, DB, backups, logs): default
# everything we create to owner-only. Binaries/scripts get an explicit
# chmod +x/700, and systemd (root) reads 600 units fine. Existing files
# keep their mode, so a re-run changes nothing already on disk.
umask 077

PANEL_PORT="${PANEL_PORT:-2095}"
SUB_PORT="${SUB_PORT:-2096}"
IN_PORT="${IN_PORT:-10087}"
CFD_VERSION_FALLBACK="2026.11.2"
CFD_VERSION_REQ="${CFD_VERSION:-}"
# filtersui's own version (semver). Bump on every behaviour-changing
# release: PATCH for fixes, MINOR for new features, MAJOR for breaking
# changes. Shown by the menu banner, `show`, `status`, `help`, the
# SAVE block, and the `version` command.
FILTERSUI_VERSION="1.5.0"
if [ -n "${SUI_VERSION:-}" ]; then
  SUI_URL="https://github.com/alireza0/s-ui/releases/download/v${SUI_VERSION}/s-ui-linux-amd64.tar.gz"
else
  SUI_URL="https://github.com/alireza0/s-ui/releases/latest/download/s-ui-linux-amd64.tar.gz"
fi
# One Worker + KV namespace serves exactly ONE server. A second server
# MUST use different names (same account and token are fine):
#   WORKER_NAME=example-panel-2 KV_TITLE=example-panel-2 sudo -E bash install.sh install
# Sharing one Worker + KV between servers mixes their panel URLs,
# subscription keys and SUB_SECRET — the symptom is a panel that
# "doesn't come up" while the VPN configs keep working.
# Names are custom and per-user on purpose: the Worker name and the
# workers.dev subdomain are the two labels of the fixed address, so a
# shared default (the same name for every repo user) would be one
# filter rule away from blocking all of them at once. Fresh installs
# ask the user for a custom Worker name (or take a random one), and
# register a custom workers.dev subdomain the same way.
WORKER_NAME_REQ="${WORKER_NAME:-}"
KV_TITLE_REQ="${KV_TITLE:-}"
# Fallback only — a fresh install replaces this via prompt_worker_name
# (custom or random); a re-install uses the stored names.
WORKER_NAME="${WORKER_NAME_REQ:-sui-sub}"
KV_TITLE="${KV_TITLE_REQ:-sui-sub}"
# Global command: after install, `sudo sui-vpn <command>` works from any
# directory (no cd). Overridable for tests: SUI_VPN_LINK.
GLOBAL_LINK="${SUI_VPN_LINK:-/usr/local/bin/sui-vpn}"
FILTERSUI_LINK="${SUI_FILTERSUI_LINK:-/usr/local/bin/filtersui}"
# One-click token creation: opens the dashboard with the exact permissions
# this installer needs already ticked (Workers Scripts Edit, Workers KV
# Storage Edit, Account Settings Read, all accounts, all zones) — the
# user only presses "Continue to summary" and "Create Token", then pastes
# the token below.
TOKEN_LINK="https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22workers_scripts%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22workers_kv_storage%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22account_settings%22%2C%22type%22%3A%22read%22%7D%5D&accountId=*&zoneId=all&name=SUI-Panel-Sub"
CF_API="https://api.cloudflare.com/client/v4"
# Env-supplied Cloudflare credentials, captured before state.env (sourced
# later) can overwrite them: an explicit new token must win over a stored
# bad one, and is persisted only after it verifies (see deploy_worker).
CF_API_TOKEN_REQ="${CF_API_TOKEN:-}"
CF_ACCOUNT_ID_REQ="${CF_ACCOUNT_ID:-}"

if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
  TARGET_HOME=$(getent passwd "${SUDO_USER}" | cut -d: -f6)
  [ -n "${TARGET_HOME}" ] || TARGET_HOME="${HOME:-/root}"
else
  TARGET_HOME="${HOME:-/root}"
fi
DIR="${TARGET_HOME}/sui-vpn"
BIN="${DIR}/bin"
STATE="${DIR}/state.env"
TLOG="${DIR}/tunnel.log"
PTLOG="${DIR}/panel-tunnel.log"
DBFILE="${DIR}/db/s-ui.db"
# Resolve symlinks: when run as `sui-vpn` (/usr/local/bin/sui-vpn ->
# ~/sui-vpn/install.sh), $0 points at the link, not the real script.
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || echo "$0")"
BUNDLE_DIR="$(cd "$(dirname "${SCRIPT_PATH}")" && pwd)"
PANEL_UNIT="/etc/systemd/system/sui-panel.service"
TUN_UNIT="/etc/systemd/system/sui-tunnel.service"
PANEL_TUN_UNIT="/etc/systemd/system/sui-panel-tunnel.service"
SYNC_UNIT="/etc/systemd/system/sui-sync.service"
TIMER_UNIT="/etc/systemd/system/sui-sync.timer"
PATH_UNIT="/etc/systemd/system/sui-sync.path"
WATCHDOG_UNIT="/etc/systemd/system/sui-watchdog.service"
WATCHDOG_TIMER_UNIT="/etc/systemd/system/sui-watchdog.timer"
# Our own logrotate config, for our two tunnel logs only. Overridable
# only so tests never touch /etc.
LOGROTATE_FILE="${SUI_LOGROTATE_FILE:-/etc/logrotate.d/sui-vpn}"
# Overridable only so tests can prove running-process inspection without
# touching a real process.
PROC_ROOT="${SUI_PROC_ROOT:-/proc}"
DB_PANEL_PORT=0
DB_SUB_PORT=0
DB_IN_PORT=0

die() { echo "ERROR: $*" >&2; exit 1; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "run with sudo: sudo bash install.sh $*"
  fi
}

port_in_use() {
  # port_in_use PORT — 0 if something listens on it (TCP). No ss → assume free.
  command -v ss >/dev/null 2>&1 || return 1
  ss -ltn 2>/dev/null | grep -q ":${1} "
}

port_listener() {
  # port_listener PORT — process name listening on it, or empty.
  ss -ltnp 2>/dev/null | grep ":${1} " | head -1 \
    | sed -n 's/.*users:(("\([^"]*\)".*/\1/p'
}

valid_port_value() {
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 5 ] || return 1
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

validate_ports() {
  # Fresh/env/state ports, before anything is created or changed: each
  # numeric and in range, and all three distinct (numerically, so 02095
  # still collides with 2095). DB ports are checked the same way in
  # load_db_ports; resolve_port only moves a port that is already valid.
  local v
  for v in PANEL_PORT SUB_PORT IN_PORT; do
    valid_port_value "${!v}" \
      || die "${v}=${!v} is not a valid port (1-65535)"
  done
  if [ "$((10#${PANEL_PORT}))" = "$((10#${SUB_PORT}))" ] \
     || [ "$((10#${PANEL_PORT}))" = "$((10#${IN_PORT}))" ] \
     || [ "$((10#${SUB_PORT}))" = "$((10#${IN_PORT}))" ]; then
    die "panel/subscription/inbound ports must be distinct: ${PANEL_PORT}/${SUB_PORT}/${IN_PORT}"
  fi
}

valid_free_port() {
  # valid_free_port CANDIDATE OTHER1 OTHER2 — numeric, 1024-65535,
  # not listening, and not one of the other two ports.
  local c="$1"
  case "${c}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${c}" -ge 1024 ] && [ "${c}" -le 65535 ] || return 1
  [ "${c}" != "${2:-}" ] && [ "${c}" != "${3:-}" ] || return 1
  port_in_use "${c}" && return 1
  return 0
}

random_free_port() {
  # random_free_port OTHER1 OTHER2 — print a random free port (20000-59999).
  local i p
  for i in $(seq 1 100); do
    p=$((20000 + RANDOM % 40000))
    if valid_free_port "${p}" "${1:-}" "${2:-}"; then echo "${p}"; return 0; fi
  done
  return 1
}

resolve_port() {
  # resolve_port VAR LABEL OTHER1 OTHER2 — if $VAR is taken by a foreign
  # process, ask for another port (interactive) or auto-pick a random
  # free one (non-interactive, e.g. pasted into tmux). A port our own
  # s-ui listens on is kept silently (re-run safety).
  local var="$1" label="$2" o1="$3" o2="$4" port owner suggestion answer
  port="${!var}"
  port_in_use "${port}" || return 0
  owner=$(port_listener "${port}")
  case "${owner}" in
    sui|sing-box|xray)
      echo "port ${port} (${label}) already used by our s-ui — keeping it"
      return 0 ;;
  esac
  echo "port ${port} (${label}) is already in use${owner:+ by ${owner}}; the install needs a different one."
  suggestion=$(random_free_port "${o1}" "${o2}") \
    || die "could not find a free port for ${label}; set one explicitly, e.g. ${var}=12345 sudo -E bash install.sh install"
  if [ -t 0 ]; then
    while :; do
      printf 'Enter a different port for %s (1024-65535), or press Enter to use %s: ' "${label}" "${suggestion}"
      read -r answer || answer=""
      if [ -z "${answer}" ]; then port="${suggestion}"; else port="${answer}"; fi
      if valid_free_port "${port}" "${o1}" "${o2}"; then break; fi
      echo "port ${port} is not usable (must be 1024-65535, free, and different from ${o1}/${o2})."
      suggestion=$(random_free_port "${o1}" "${o2}") \
        || die "could not find a free port for ${label}; set one explicitly, e.g. ${var}=12345 sudo -E bash install.sh install"
    done
  else
    echo "non-interactive shell: using free port ${suggestion} for ${label} automatically."
    port="${suggestion}"
  fi
  printf -v "${var}" '%s' "${port}"
  echo "${label} port: ${port}"
}

preflight() {
  validate_ports
  if [ -r /etc/os-release ]; then
    . /etc/os-release
    case "${ID:-}" in
      ubuntu|debian) : ;;
      *) die "only Ubuntu/Debian supported (found ID=${ID:-unknown})" ;;
    esac
  else
    die "cannot read /etc/os-release"
  fi
  local avail_kb
  avail_kb=$(df -Pk "${TARGET_HOME}" | awk 'NR==2{print $4}')
  [ -n "${avail_kb}" ] || die "cannot check free disk"
  if [ "${avail_kb}" -lt 1048576 ]; then
    die "less than 1GB free disk on ${TARGET_HOME} (free: $((avail_kb/1024))MB)"
  fi
  # A port read from an existing s-ui DB is never silently moved because
  # something happens to listen on it: the DB, state and units must stay
  # one truth. The panel-squatter guard names that conflict later.
  [ "${DB_PANEL_PORT}" = "1" ] || resolve_port PANEL_PORT panel "${SUB_PORT}" "${IN_PORT}"
  [ "${DB_SUB_PORT}" = "1" ] || resolve_port SUB_PORT "subscription server" "${PANEL_PORT}" "${IN_PORT}"
  [ "${DB_IN_PORT}" = "1" ] || resolve_port IN_PORT "VLESS inbound" "${PANEL_PORT}" "${SUB_PORT}"
  command -v curl >/dev/null 2>&1 || die "curl is required"
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
  command -v systemctl >/dev/null 2>&1 || die "systemd is required"
}

download_sui() {
  # Fetch the newest s-ui release from GitHub into ${BIN}/sui.new and
  # verify it runs. Does NOT swap it in — the caller does that, so a
  # failed download can never leave a broken or missing binary behind.
  # Returns 0 on success, 1 on failure.
  local tmptgz="${DIR}/s-ui.tar.gz" url="${SUI_URL}"
  # A known target is downloaded by its own tag, so a release landing
  # between the check and the download cannot swap in another version.
  [ -n "${1:-}" ] && url="https://github.com/alireza0/s-ui/releases/download/v${1}/s-ui-linux-amd64.tar.gz"
  mkdir -p "${BIN}" "${DIR}"
  curl -fL --retry 3 -o "${tmptgz}" "${url}" || { echo "s-ui download failed: ${url}" >&2; return 1; }
  tar xzf "${tmptgz}" -C "${DIR}" s-ui/sui >/dev/null 2>&1 || { echo "s-ui extract failed" >&2; return 1; }
  mv "${DIR}/s-ui/sui" "${BIN}/sui.new"
  rmdir "${DIR}/s-ui" 2>/dev/null || true
  chmod +x "${BIN}/sui.new"
  rm -f "${tmptgz}"
  "${BIN}/sui.new" -v >/dev/null 2>&1 || { echo "downloaded sui binary does not run" >&2; rm -f "${BIN}/sui.new"; return 1; }
  echo "downloaded s-ui: $("${BIN}/sui.new" -v 2>/dev/null | head -1)"
  return 0
}

cloudflared_release_info() {
  # cloudflared_release_info [TAG] — print "<version>\t<sha256>" for the
  # latest (or tagged) GitHub release, or nothing. The checksum is the
  # GitHub API's digest for the exact cloudflared-linux-amd64 asset, or
  # the exact checksum line for that asset in the release notes. There
  # is no .sha256 sidecar to hope for: no verified checksum, no update.
  local url="https://api.github.com/repos/cloudflare/cloudflared/releases/latest"
  if [ -n "${1:-}" ]; then
    printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$' || return 1
    url="https://api.github.com/repos/cloudflare/cloudflared/releases/tags/${1}"
  fi
  curl -fsSL --max-time 15 -H "Accept: application/vnd.github+json" "${url}" 2>/dev/null \
    | python3 -c '
import json, re, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(1)
version = str(doc.get("tag_name") or "").lstrip("v")
if not re.fullmatch(r"[0-9]+\.[0-9]+(\.[0-9]+)?", version):
    sys.exit(1)
sha = ""
for asset in doc.get("assets") or []:
    if isinstance(asset, dict) and asset.get("name") == "cloudflared-linux-amd64":
        m = re.fullmatch(r"sha256:([0-9a-f]{64})", str(asset.get("digest") or ""))
        if m:
            sha = m.group(1)
if not sha:
    m = re.search(r"(?m)^cloudflared-linux-amd64:\s*([0-9a-f]{64})\s*$",
                  str(doc.get("body") or ""))
    sha = m.group(1) if m else ""
if not sha:
    sys.exit(1)
print(version + "\t" + sha)
' 2>/dev/null
}

download_cloudflared() {
  # download_cloudflared VERSION SHA256 — fetch that exact release into
  # cloudflared.new and verify it before any caller may swap it in:
  # SHA-256 must match, the binary must run, and it must report the
  # version that was asked for. Any failure deletes the download and
  # leaves an existing binary untouched.
  local version="${1:-}" want="${2:-}" new="${BIN}/cloudflared.new" got
  case "${version}" in ''|*[!0-9.]*) echo "cloudflared: no valid version" >&2; return 1 ;; esac
  case "${want}" in *[!0-9a-f]*|'') echo "cloudflared: no verified checksum" >&2; return 1 ;; esac
  [ "${#want}" = "64" ] || { echo "cloudflared: no verified checksum" >&2; return 1; }
  mkdir -p "${BIN}"
  echo "downloading cloudflared ${version}..."
  curl -fL --retry 3 -o "${new}" \
    "https://github.com/cloudflare/cloudflared/releases/download/${version}/cloudflared-linux-amd64" \
    || { rm -f "${new}"; echo "cloudflared download failed" >&2; return 1; }
  got=$(sha256sum "${new}" | awk '{print $1}')
  if [ "${got}" != "${want}" ]; then
    rm -f "${new}"
    echo "cloudflared checksum mismatch — download deleted, refusing to install" >&2
    return 1
  fi
  echo "cloudflared checksum OK"
  chmod +x "${new}"
  if ! "${new}" --version 2>/dev/null | head -1 | grep -Fq -- "${version}"; then
    rm -f "${new}"
    echo "downloaded cloudflared does not run as ${version}" >&2
    return 1
  fi
}

download_binaries() {
  mkdir -p "${BIN}"
  if [ ! -x "${BIN}/sui" ]; then
    echo "downloading s-ui (latest release)..."
    download_sui || die "s-ui download failed"
    mv "${BIN}/sui.new" "${BIN}/sui"
  fi
  if [ ! -x "${BIN}/cloudflared" ]; then
    # Fresh: the newest verified release, or the known fallback tag
    # (still verified) when the latest check is unavailable. Never an
    # unverified binary.
    local info version sha
    info=$(cloudflared_release_info "${CFD_VERSION_REQ:-}") || info=""
    if [ -z "${info}" ] && [ -z "${CFD_VERSION_REQ:-}" ]; then
      info=$(cloudflared_release_info "${CFD_VERSION_FALLBACK}") || info=""
    fi
    [ -n "${info}" ] || die "could not get a verified cloudflared release from GitHub; nothing unverified was installed (check the network and re-run)"
    version="${info%%$'\t'*}"; sha="${info##*$'\t'}"
    download_cloudflared "${version}" "${sha}" || die "cloudflared download failed"
    mv "${BIN}/cloudflared.new" "${BIN}/cloudflared"
  fi
  "${BIN}/sui" -v >/dev/null 2>&1 || die "sui binary does not run"
  "${BIN}/cloudflared" --version >/dev/null 2>&1 || die "cloudflared binary does not run"
  echo "binaries OK: s-ui $("${BIN}/sui" -v 2>/dev/null | head -1) / $("${BIN}/cloudflared" --version 2>/dev/null | head -1)"
}

db_recovery_state() {
  # Existing DB, no state.env: print the identity that must be reused
  # (client UUID/name, WS path, panel path, subscription secret, and
  # whether a subURI existed), tab-separated. Return 1 when there is no
  # existing client (a genuinely fresh install), 2 when clients exist
  # but their identity cannot be proven -- the caller then stops rather
  # than generating new values over addresses already in users' hands.
  [ -f "${DBFILE}" ] || return 1
  python3 - "${DBFILE}" <<'PYEOF'
import json, re, sqlite3, sys

def text(value):
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None

def obj(value):
    try:
        parsed = json.loads(text(value) or "{}")
    except Exception:
        return {}
    return parsed if isinstance(parsed, dict) else {}

try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    tables = {r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")}
    if "clients" not in tables:
        raise SystemExit(1)
    clients = []
    for name, config in con.execute("SELECT name, config FROM clients"):
        name = text(name) or ""
        vless = obj(config).get("vless")
        uuid = vless.get("uuid") if isinstance(vless, dict) else ""
        if isinstance(uuid, str) and uuid:
            clients.append((name, uuid.lower()))
    if not clients:
        raise SystemExit(1)
    safe = [(n, u) for n, u in clients
            if re.fullmatch(r"[A-Za-z0-9._-]+", n)
            and re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", u)]
    settings = {}
    if "settings" in tables:
        settings = {text(k): text(v) for k, v in
                    con.execute("SELECT key,value FROM settings")}
    ws = ""
    if "inbounds" in tables:
        cols = [r[1] for r in con.execute("PRAGMA table_info(inbounds)")]
        for row in con.execute("SELECT * FROM inbounds"):
            row = dict(zip(cols, row))
            options = obj(row.get("options")) or obj(row.get("config"))
            if text(row.get("tag")) == "vless-ws-tunnel" or options.get("tag") == "vless-ws-tunnel":
                transport = options.get("transport")
                if isinstance(transport, dict):
                    ws = transport.get("path") or ""
                break
    web = settings.get("webPath") or "/app/"
    uri = settings.get("subURI") or ""
    match = re.search(r"/sub/([^/]+)/?$", uri.rstrip("/"))
    secret = match.group(1) if match else ""
    if (not safe or not re.fullmatch(r"/[A-Za-z0-9._/-]+", ws or "")
            or not re.fullmatch(r"/[A-Za-z0-9._/-]*/", web)
            or not re.fullmatch(r"[A-Za-z0-9._-]*", secret)):
        raise SystemExit(2)
    name, uuid = safe[0]
    print("\t".join((uuid, name, ws, web, secret, "1" if uri else "0")))
except SystemExit:
    raise
except Exception:
    raise SystemExit(2)
PYEOF
}

gen_state() {
  if [ -f "${STATE}" ]; then
    echo "keeping existing state from ${STATE}"
    return 0
  fi
  local uuid rand pass user basepath secret first_client recovered rc ws_path
  recovered=$(db_recovery_state); rc=$?
  if [ "${rc}" = "2" ]; then
    die "an existing s-ui DB has clients but its identity could not be recovered safely; restore state.env or a backup instead of generating new subscription addresses (nothing was changed)"
  fi
  user="admin$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-4)"
  pass=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-20)
  if [ "${rc}" = "0" ]; then
    # State was lost, the panel was not: reuse its client, WS path,
    # panel path and subscription secret (empty stays empty for a
    # no-secret install). Only panel credentials are newly generated,
    # because the old password cannot be recovered from the DB.
    uuid=$(printf '%s' "${recovered}" | cut -f1)
    first_client=$(printf '%s' "${recovered}" | cut -f2)
    ws_path=$(printf '%s' "${recovered}" | cut -f3)
    basepath=$(printf '%s' "${recovered}" | cut -f4)
    secret=$(printf '%s' "${recovered}" | cut -f5)
    echo "recovered the existing panel identity from its DB; subscription addresses are unchanged (new panel credentials are in the SAVE block)"
  else
    uuid=$(cat /proc/sys/kernel/random/uuid)
    rand=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-12)
    ws_path="/${rand}-ws"
    basepath="/p-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-12)/"
    # Shared secret for subscription links (worker.js SUB_SECRET): s-ui
    # builds panel links from the client NAME, and plain names are
    # guessable, so the panel's subURI carries this secret and the
    # worker rejects links without it. A non-empty SUB_SECRET env value
    # overrides it; SUB_SECRET set but empty deliberately keeps plain
    # /sub/<id> links.
    secret="${SUB_SECRET-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-16)}"
    first_client="${FIRST_CLIENT_NAME:-main}"
  fi
  mkdir -p "${DIR}"
  {
    echo "WS_PATH=${ws_path}"
    echo "CLIENT_UUID=${uuid}"
    echo "SERVER_CODE=${uuid%%-*}"
    echo "CLIENT_NAME=${first_client}"
    echo "PANEL_USER=${user}"
    echo "PANEL_PASS=${pass}"
    echo "PANEL_BASE_PATH=${basepath}"
    echo "SUB_SECRET=${secret}"
    echo "PANEL_PORT=${PANEL_PORT}"
    echo "SUB_PORT=${SUB_PORT}"
    echo "IN_PORT=${IN_PORT}"
  } > "${STATE}"
  chmod 600 "${STATE}"
  echo "generated state (stored in ${STATE}, mode 600)"
}

load_state() {
  [ -f "${STATE}" ] || die "not installed yet (no ${STATE}); run: sudo bash install.sh install"
  . "${STATE}"
}

set_state() {
  # set_state KEY VALUE — update or append in state.env (keeps mode 600).
  # state.env is SOURCED by load_state, so a value may only contain
  # characters that are inert in an unquoted shell assignment: no
  # whitespace/newline, $, `, quotes, ; & | < > ( ) { } [ ] * ? ! # ~ \
  # or ^. Everything this installer stores fits (tokens, ids, URLs,
  # paths, ports, names, generated secrets); anything else is refused
  # by name, never echoed. The write itself is python (no sed | & \
  # injection), value in the environment not argv, one line per key,
  # atomic replace at mode 600.
  local key="$1" val="$2"
  case "${key}" in ''|[!A-Z_]*|*[!A-Z0-9_]*) die "refusing invalid state key" ;; esac
  case "${val}" in
    *[!A-Za-z0-9_@%+=:,./-]*)
      die "refusing to store ${key}: value contains characters that are unsafe in state.env" ;;
  esac
  STATE_KEY="${key}" STATE_VAL="${val}" python3 - "${STATE}" <<'PYEOF' \
    || die "could not write ${key} to ${STATE}"
import os, sys
path = sys.argv[1]
key, val = os.environ["STATE_KEY"], os.environ["STATE_VAL"]
lines = []
if os.path.exists(path):
    with open(path) as f:
        lines = f.read().splitlines()
out, done = [], False
for line in lines:
    if line.startswith(key + "="):
        if not done:
            out.append(f"{key}={val}"); done = True
    else:
        out.append(line)
if not done:
    out.append(f"{key}={val}")
os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write("\n".join(out) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PYEOF
}

load_db_ports() {
  # Existing-install reconciliation. When an s-ui DB is present it is the
  # source of truth for every port it contains, regardless of state.env or
  # environment defaults. This must run on every re-install: checking only
  # when PANEL_PORT was absent once left a custom inbound in the DB while
  # state and the tunnel unit fell back to the default, a mismatch that
  # stayed latent until the tunnel process restarted.
  #
  # Real s-ui schema: settings(key,value), and inbounds(id,type,tag,
  # enable,tls_id,addrs,out_json,options) with options.listen_port. Older
  # config/port JSON is accepted only as a fallback. No DB / no stored
  # ports returns 1; a present-but-unparseable port stops clearly instead
  # of silently inventing a default.
  [ -f "${DBFILE}" ] || return 1
  command -v python3 >/dev/null 2>&1 || die "python3 is required to read the existing s-ui DB"
  local out status web sub inb
  out=$(python3 - "${DBFILE}" <<'PYEOF'
import json, sqlite3, sys

db = sys.argv[1]
try:
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    tables = {r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")}
except Exception as exc:
    print(f"cannot read existing s-ui DB: {exc}", file=sys.stderr)
    raise SystemExit(3)

def text(value):
    # s-ui stores JSON columns as SQLite BLOBs; TEXT elsewhere. Bytes
    # must be valid UTF-8, anything else stays invalid.
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None

def checked(value, label):
    if isinstance(value, (bytes, bytearray)):
        value = text(value)
        if value is None:
            print(f"existing s-ui DB has an unparseable {label} port", file=sys.stderr)
            raise SystemExit(3)
    if value is None or str(value).strip() == "":
        return ""
    try:
        port = int(str(value).strip())
    except ValueError:
        print(f"existing s-ui DB has an unparseable {label} port", file=sys.stderr)
        raise SystemExit(3)
    if not 1 <= port <= 65535:
        print(f"existing s-ui DB has an out-of-range {label} port", file=sys.stderr)
        raise SystemExit(3)
    return str(port)

web = sub = inb = ""
if "settings" in tables:
    settings = {text(r[0]): r[1] for r in con.execute("SELECT key,value FROM settings")}
    web = checked(settings.get("webPort"), "panel")
    sub = checked(settings.get("subPort"), "subscription")

if "inbounds" in tables:
    rows = [dict(r) for r in con.execute("SELECT * FROM inbounds")]
    def parsed(row):
        for key in ("options", "config"):
            raw = row.get(key)
            if raw:
                raw = text(raw)
                if raw is None:
                    return None
                try:
                    value = json.loads(raw)
                except Exception:
                    return None
                if isinstance(value, dict):
                    return value
        return {}
    candidates = []
    for row in rows:
        opts = parsed(row)
        tag = text(row.get("tag")) or (opts or {}).get("tag")
        if tag == "vless-ws-tunnel":
            candidates.append((0 if row.get("enable") else 1, row, opts))
    if not candidates:
        # Pre-tag fallback only: an old VLESS config shape.
        for row in rows:
            opts = parsed(row)
            if opts and (opts.get("protocol") == "vless" or opts.get("type") == "vless"):
                candidates.append((0 if row.get("enable") else 1, row, opts))
    if candidates:
        candidates.sort(key=lambda item: item[0])
        opts = candidates[0][2]
        if not opts:
            print("existing vless-ws-tunnel inbound has unparseable options", file=sys.stderr)
            raise SystemExit(3)
        inb = checked(opts.get("listen_port") or opts.get("port"), "inbound")
        if not inb:
            print("existing vless-ws-tunnel inbound has no listen_port", file=sys.stderr)
            raise SystemExit(3)
print("\t".join((web, sub, inb)))
PYEOF
  )
  status=$?
  [ "${status}" = "0" ] || die "existing s-ui DB ports could not be reconciled; nothing was changed"
  # Restore pre-validation: the Python above has already proven every
  # stored port parseable; do not merge a backup DB into live globals.
  [ "${DB_PORTS_VALIDATE_ONLY:-0}" = "1" ] && return 0
  web=$(printf '%s' "${out}" | cut -f1)
  sub=$(printf '%s' "${out}" | cut -f2)
  inb=$(printf '%s' "${out}" | cut -f3)
  [ -n "${web}${sub}${inb}" ] || return 1
  if [ -n "${web}" ]; then PANEL_PORT="${web}"; DB_PANEL_PORT=1; fi
  if [ -n "${sub}" ]; then SUB_PORT="${sub}"; DB_SUB_PORT=1; fi
  if [ -n "${inb}" ]; then IN_PORT="${inb}"; DB_IN_PORT=1; fi
  valid_port_value "${PANEL_PORT}" && valid_port_value "${SUB_PORT}" \
    && valid_port_value "${IN_PORT}" \
    || die "reconciled panel/subscription/inbound ports are invalid"
  if [ "${PANEL_PORT}" = "${SUB_PORT}" ] || [ "${PANEL_PORT}" = "${IN_PORT}" ] \
     || [ "${SUB_PORT}" = "${IN_PORT}" ]; then
    die "existing panel/subscription/inbound ports are not distinct: ${PANEL_PORT}/${SUB_PORT}/${IN_PORT}"
  fi
  echo "keeping ports from the existing s-ui DB: ${PANEL_PORT}/${SUB_PORT}/${IN_PORT}"
  return 0
}

ship_runtime_scripts() {
  # Run from the install dir itself (sudo sui-vpn ...), the bundle IS
  # the destination: cp would refuse "same file", so just prove the
  # scripts are there. Otherwise copy the bundle's current ones in.
  if [ "${BUNDLE_DIR}" != "${DIR}" ]; then
    cp "${BUNDLE_DIR}/sync.py" "${BUNDLE_DIR}/sui_setup.py" \
       "${BUNDLE_DIR}/watchdog.py" "${BUNDLE_DIR}/alerts.py" "${BUNDLE_DIR}/doctor.py" \
       "${BUNDLE_DIR}/worker.js" "${BUNDLE_DIR}/tar-progress.sh" "${DIR}/" 2>/dev/null || return 1
  else
    local f
    for f in sync.py sui_setup.py watchdog.py alerts.py doctor.py worker.js tar-progress.sh; do
      [ -f "${DIR}/${f}" ] || return 1
    done
  fi
  chmod 700 "${DIR}/sync.py" "${DIR}/sui_setup.py" "${DIR}/watchdog.py" "${DIR}/alerts.py" \
            "${DIR}/doctor.py" "${DIR}/tar-progress.sh"
}

unit_file_state() {
  systemctl show -p UnitFileState --value "$1" 2>/dev/null || true
}

panel_tunnel_disabled() {
  case "$(unit_file_state sui-panel-tunnel)" in
    disabled|masked|masked-runtime) return 0 ;;
    *) return 1 ;;
  esac
}

running_tunnel_origin() {
  # Print the localhost origin port in the running cloudflared command,
  # or nothing when the process cannot be inspected. Never guesses.
  local pid
  pid=$(systemctl show -p MainPID --value "$1" 2>/dev/null || true)
  case "${pid}" in ''|0|*[!0-9]*) return 1 ;; esac
  [ -r "${PROC_ROOT}/${pid}/cmdline" ] || return 1
  tr '\0' ' ' < "${PROC_ROOT}/${pid}/cmdline" \
    | sed -n 's#.*http://127\.0\.0\.1:\([0-9][0-9]*\).*#\1#p'
}

ensure_tunnel_service() {
  # ensure_tunnel_service SERVICE DESIRED_PORT LABEL [stale-only]
  # Sets ENSURE_TUNNEL_STARTED=1 only when this call restarted/started it,
  # so callers can wait for a changed hostname instead of the old log URL.
  # enable --now alone leaves an already-running cloudflared on an old
  # origin after the unit file changes. Restart only that tunnel when the
  # running origin is proven different; if inspection is unavailable,
  # say so and leave the process alone rather than churn a hostname.
  local service="$1" desired="$2" label="$3" mode="${4:-}" origin
  ENSURE_TUNNEL_STARTED=0
  if systemctl is-active --quiet "${service}"; then
    origin=$(running_tunnel_origin "${service}" || true)
    if [ -n "${origin}" ] && [ "${origin}" != "${desired}" ]; then
      echo "${label} tunnel was running on stale origin port ${origin}; restarting it on ${desired}"
      systemctl restart "${service}" >/dev/null 2>&1 \
        || die "failed to restart ${service} on the reconciled port"
      ENSURE_TUNNEL_STARTED=1
    elif [ -z "${origin}" ]; then
      echo "warning: could not inspect the running ${label} tunnel origin; leaving it running"
    fi
    systemctl enable "${service}" >/dev/null 2>&1 || true
  elif [ "${mode}" = "stale-only" ]; then
    # Update paths fix a proven stale running tunnel; they do not
    # resurrect a tunnel the operator deliberately stopped.
    return 0
  else
    systemctl enable --now "${service}" >/dev/null 2>&1 \
      || die "failed to start ${service}"
    ENSURE_TUNNEL_STARTED=1
  fi
}

fix_db_bindings() {
  # The panel must stay localhost-only under its secret path even if the
  # DB drifted (panel UI edit, a migration resetting settings, a restore
  # from elsewhere). settings(key,value) is the known schema (see
  # init_panel_db); no DB / no settings table is a no-op. webPath is
  # pushed FROM state, exactly as install does — adopting a reset /app/
  # would throw the secret path away. Only a real change writes, and a
  # running panel is restarted so the fix takes effect now, not at the
  # next reboot (restore stops services first, so it is not started here).
  [ -f "${DBFILE}" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  local status=0
  python3 - "${DBFILE}" "${PANEL_BASE_PATH:-}" <<'PYEOF' || status=$?
import sqlite3, sys
db, web_path = sys.argv[1], sys.argv[2]
def text(value):
    # s-ui stores JSON columns as SQLite BLOBs; TEXT elsewhere. Bytes
    # must be valid UTF-8, anything else stays invalid.
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None

try:
    con = sqlite3.connect(db, timeout=5)
    tables = {r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")}
    if "settings" not in tables:
        raise SystemExit(0)
    have = {text(r[0]): text(r[1]) for r in con.execute("SELECT key,value FROM settings")}
    want = {"webListen": "127.0.0.1", "subListen": "127.0.0.1"}
    if web_path.startswith("/") and web_path.endswith("/") and len(web_path) > 1:
        want["webPath"] = web_path
    changed = [k for k, v in want.items() if have.get(k) != v]
    for k in changed:
        cur = con.execute("UPDATE settings SET value=? WHERE key=?", (want[k], k))
        if cur.rowcount == 0:
            con.execute("INSERT INTO settings(key,value) VALUES(?,?)", (k, want[k]))
    con.commit(); con.close()
except SystemExit:
    raise
except Exception as exc:
    print(f"warning: could not check panel bindings in the DB: {exc}", file=sys.stderr)
    raise SystemExit(1)
raise SystemExit(10 if changed else 0)
PYEOF
  if [ "${status}" = "10" ]; then
    echo "panel bindings in the DB were not localhost/secret-path; fixed"
    if systemctl is-active --quiet sui-panel; then
      systemctl restart sui-panel >/dev/null 2>&1 \
        || echo "warning: bindings fixed in the DB but sui-panel did not restart; restart it manually"
    fi
  fi
  return 0
}

reconcile_existing_install() {
  # Restore/update path: DB ports -> state -> units, in that order.
  # Bindings are fixed even when the DB carries no ports to adopt.
  local had_ports=1
  load_db_ports || had_ports=0
  fix_db_bindings
  [ "${had_ports}" = "1" ] || return 0
  set_state PANEL_PORT "${PANEL_PORT}"
  set_state SUB_PORT "${SUB_PORT}"
  set_state IN_PORT "${IN_PORT}"
  ship_runtime_scripts \
    || echo "warning: current runtime scripts could not be shipped; keeping the installed scripts (write_units will withhold log rotation and oneshot caps if they are old)" >&2
  write_units
}

ensure_base_path() {
  # Secret panel base path: generate once, keep across re-runs.
  # Covers state.env files written before this feature existed.
  load_state
  if [ -z "${PANEL_BASE_PATH:-}" ]; then
    PANEL_BASE_PATH="/p-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-12)/"
    set_state PANEL_BASE_PATH "${PANEL_BASE_PATH}"
    echo "generated secret panel base path (stored in ${STATE}, mode 600)"
  fi
  case "${PANEL_BASE_PATH}" in
    /*/) : ;;
    /*) PANEL_BASE_PATH="${PANEL_BASE_PATH}/" ;;
    *) PANEL_BASE_PATH="/${PANEL_BASE_PATH}/" ;;
  esac
  export PANEL_BASE_PATH
}

init_panel_db() {
  mkdir -p "${DIR}/db"
  # Creates the DB and sets first-admin credentials (idempotent).
  SUI_DB_FOLDER="${DIR}/db" "${BIN}/sui" admin -username "${PANEL_USER}" -password "${PANEL_PASS}" >/dev/null 2>&1 \
    || die "s-ui admin init failed"
  # Bind panel + built-in sub server to localhost only, and move the panel
  # under the secret base path (s-ui setting key: webPath, default /app/).
  python3 - "${DBFILE}" "${PANEL_PORT}" "${SUB_PORT}" "${PANEL_BASE_PATH}" <<'PYEOF' || die "failed to set localhost bindings in s-ui DB"
import sqlite3, sys
db, web_port, sub_port, web_path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
con = sqlite3.connect(db)
for k, v in (("webListen", "127.0.0.1"), ("subListen", "127.0.0.1"),
             ("webPort", web_port), ("subPort", sub_port),
             ("webPath", web_path)):
    cur = con.execute("UPDATE settings SET value=? WHERE key=?", (v, k))
    if cur.rowcount == 0:
        con.execute("INSERT INTO settings(key,value) VALUES(?,?)", (k, v))
con.commit(); con.close()
print("panel bindings set to 127.0.0.1")
PYEOF
}

runtime_scripts_current() {
  # Log rotation and the oneshot caps are only safe over scripts that
  # understand the timestamped shared tunnel cache. A partial upgrade
  # or an old restored backup (ship_runtime_scripts failed, or the
  # bundle is the restored tree itself) must keep working units, but
  # must not gain rotation that its sync cannot survive.
  grep -q 'filtersui-capability: timestamped-tunnel-cache-v1' \
    "${DIR}/sync.py" 2>/dev/null \
    && grep -q 'filtersui-capability: timestamped-tunnel-cache-v1' \
    "${DIR}/watchdog.py" 2>/dev/null
}

write_logrotate() {
  # Size-based rotation for our two tunnel logs only, written wherever
  # the units are (re)written. cloudflared error spam on a bad night
  # can otherwise grow a log without bound on a small disk.
  #
  # copytruncate, because systemd holds the log open with append: the
  # inode, owner and mode stay, no restart and no signal is needed, and
  # cloudflared keeps writing where it already is. The brief copy/truncate
  # window can lose a few log lines, never traffic. Losing the hostname
  # line itself was made recoverable first: sync, the watchdog and
  # _url_from_log share timestamped mode-600 caches (the newer validated
  # one wins, a cache from before the unit started is rejected, and a
  # requested new tunnel falls back nowhere). Legacy untimestamped
  # caches and a systemd that cannot answer are best-effort, not proof.
  # If every cache were also lost, the watchdog sees an active tunnel
  # with no hostname, counts it unhealthy and restarts it after its
  # normal threshold: self-healing, at the price of one new hostname.
  #
  # 5M and three copies, uncompressed: at the threshold that is about
  # 30 MB for both logs, no compression CPU on a tiny VPS, and the
  # evidence stays readable. logrotate itself runs daily, so a burst
  # can pass 5M before the next run; this bounds growth, it does not
  # promise a hard ceiling. A rotation changes the log, so the path
  # unit fires one sync, whose digest is unchanged: no KV writes.
  #
  # su root root because the install directory and logs are root-owned
  # (often under a mode-700 home), which logrotate would otherwise skip
  # as insecure. Mode 600: root's logrotate reads it, and the two paths
  # can name a home directory nobody else needs. Best effort: no logrotate, or
  # no directory to write in, must never fail an install -- the config
  # is simply inert until logrotate exists, and doctor says so.
  mkdir -p "$(dirname "${LOGROTATE_FILE}")" 2>/dev/null || return 0
  printf '%s\n' \
    "\"${TLOG}\" \"${PTLOG}\" {" \
    "    su root root" \
    "    size 5M" \
    "    rotate 3" \
    "    copytruncate" \
    "    missingok" \
    "    notifempty" \
    "    nocompress" \
    "}" > "${LOGROTATE_FILE}" 2>/dev/null || return 0
  chmod 600 "${LOGROTATE_FILE}" 2>/dev/null || true
  return 0
}

write_units() {
  local runtime_current=0 sync_caps="" watchdog_caps=""
  if runtime_scripts_current; then
    runtime_current=1
    sync_caps=$'MemoryMax=256M\nMemorySwapMax=128M\nTasksMax=64'
    watchdog_caps=$'MemoryMax=384M\nMemorySwapMax=192M\nTasksMax=64'
  fi
  cat > "${PANEL_UNIT}" <<EOF
[Unit]
Description=s-ui panel (sui-vpn, localhost only)
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=${DIR}
Environment=SUI_DB_FOLDER=${DIR}/db
ExecStart=${BIN}/sui
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  cat > "${TUN_UNIT}" <<EOF
[Unit]
Description=sui-vpn Cloudflare quick tunnel
After=network-online.target sui-panel.service
Wants=network-online.target

[Service]
ExecStart=${BIN}/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:${IN_PORT}
StandardOutput=append:${TLOG}
StandardError=append:${TLOG}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  cat > "${PANEL_TUN_UNIT}" <<EOF
[Unit]
Description=sui-vpn panel Cloudflare quick tunnel
After=network-online.target sui-panel.service
Wants=network-online.target

[Service]
ExecStart=${BIN}/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:${PANEL_PORT}
StandardOutput=append:${PTLOG}
StandardError=append:${PTLOG}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  cat > "${SYNC_UNIT}" <<EOF
[Unit]
Description=sui-vpn sync clients to Workers KV
After=network-online.target sui-tunnel.service

[Service]
Type=oneshot
WorkingDirectory=${DIR}
ExecStart=/usr/bin/python3 ${DIR}/sync.py
TimeoutStartSec=180
# A generous ceiling, not a throttle. A healthy sync is one Python
# process (tens of MB) plus one sequential curl at a time; 256M leaves
# several times that for a large client list or panel routing, while a
# runaway sync is bounded inside its own cgroup rather than growing
# without limit beside the panel, the tunnels and SSH. The timer
# simply retries a minute later. Page cache is reclaimable, so this
# does not slow a healthy run. No CPU weight change: sync speed stays.
# A 128M swap ceiling (half the RAM ceiling) is still generous for a
# tens-of-MB healthy run under pressure, but a runaway cannot simply
# move its whole excess into swap. Caps appear only with current scripts.
${sync_caps}
EOF
  cat > "${TIMER_UNIT}" <<EOF
[Unit]
Description=sui-vpn sync timer (every 60s, writes only on change)

[Timer]
OnBootSec=45
OnUnitActiveSec=60
Unit=sui-sync.service

[Install]
WantedBy=timers.target
EOF
  cat > "${PATH_UNIT}" <<EOF
[Unit]
Description=sui-vpn sync on tunnel URL change (quick tunnels get a new
hostname on every restart; waiting for the 60s timer would leave the
old address in KV for up to a minute)

[Path]
PathChanged=${TLOG}
PathChanged=${PTLOG}
Unit=sui-sync.service

[Install]
WantedBy=multi-user.target
EOF
  if [ -f "${DIR}/watchdog.py" ]; then
    cat > "${WATCHDOG_UNIT}" <<EOF
[Unit]
Description=sui-vpn lightweight quick-tunnel watchdog
After=network-online.target sui-panel.service
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${DIR}
ExecStart=/usr/bin/python3 ${DIR}/watchdog.py
# A tiny VPS first: low priority, one bounded run, no panel/core action.
# systemd does not overlap a oneshot unit with itself; watchdog.py also
# takes a non-blocking lock against a manual run.
Nice=10
CPUWeight=20
IOWeight=20
# Every network operation is hard-bounded including DNS (curl
# --max-time plus a subprocess belt; Telegram attempts capped per
# run). Worst case about 196s: shows, checks, gate, capped alerts,
# one restart, hostname wait, one sync.
TimeoutStartSec=240
# The same generous-ceiling idea as sui-sync, sized for what this unit
# actually contains: the watchdog runs sync.py as its own child after a
# restart, so this cgroup must hold watchdog + sync + one curl at once.
# 384M is several times a healthy run of all three, yet still a bound
# on a runaway; an OOM-killed run is retried
# by the timer two minutes later, with its counters already persisted.
# The panel and cloudflared deliberately get no caps at all: they carry
# the traffic, and a ceiling there could kill working connections.
# A 192M swap ceiling likewise. Honest bound: a separate sync plus this
# unit could together reach 640M RAM + 320M swap, so the caps bound a
# runaway; they do not guarantee headroom on every 1 GB machine.
${watchdog_caps}
# Root + NoNewPrivileges still talks to systemd over D-Bus; no setuid
# helper is involved. PrivateTmp does not hide the install directory.
NoNewPrivileges=true
PrivateTmp=true
EOF
    cat > "${WATCHDOG_TIMER_UNIT}" <<EOF
[Unit]
Description=sui-vpn tunnel watchdog timer (every 2 minutes)

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min
RandomizedDelaySec=15
AccuracySec=15
Unit=sui-watchdog.service

[Install]
WantedBy=timers.target
EOF
  fi
  if [ "${runtime_current}" = "1" ]; then
    write_logrotate
  else
    # An old restored/partial tree: remove our rotation config rather
    # than rotate logs its sync cannot recover from, and say so.
    rm -f "${LOGROTATE_FILE}" 2>/dev/null || true
    echo "warning: installed sync/watchdog are not current; log rotation and oneshot caps withheld until a full install/update ships them" >&2
  fi
  systemctl daemon-reload
}

backup_before_change() {
  # Snapshot the s-ui DB + state.env (+ sync/alert state) before a change
  # that could touch them (update-sui, reinstall). No-op on a fresh
  # install (nothing to back up). Keeps the last 5 snapshots, mode 600.
  # Same caveat as `backup`: a live SQLite copy, taken while the panel
  # runs — good enough to restore from, like the manual backup.
  # $1 (restore only) is a snapshot that must survive pruning: it is
  # the file about to be restored, and the oldest of five would
  # otherwise be deleted by the very snapshot taken to protect it.
  local files=() stamp dest keep="${1:-}"
  [ -f "${DBFILE}" ] && files+=(db/s-ui.db)
  [ -f "${STATE}" ] && files+=(state.env)
  [ -f "${DIR}/sync-state.json" ] && files+=(sync-state.json)
  # Alert credentials belong with the other mode-600 secrets; the whole
  # snapshot is chmod 600 below, like the manual whole-directory backup.
  [ -f "${DIR}/alerts.json" ] && files+=(alerts.json)
  [ "${#files[@]}" -gt 0 ] || return 0
  mkdir -p "${DIR}/backups" || return 1
  stamp=$(date +%Y%m%d-%H%M%S)
  dest="${DIR}/backups/pre-change-${stamp}.tar.gz"
  # Never overwrite a snapshot from the same second (e.g. the very
  # file a restore is about to read).
  [ -e "${dest}" ] && dest="${DIR}/backups/pre-change-${stamp}-$$.tar.gz"
  # Failure is the caller's to abort on: a change whose snapshot failed
  # must not proceed as if it were protected.
  tar czf "${dest}" -C "${DIR}" "${files[@]}" 2>/dev/null \
    || { rm -f "${dest}"; echo "pre-change backup failed" >&2; return 1; }
  chmod 600 "${dest}"
  echo "pre-change backup: ${dest}"
  ls -t "${DIR}"/backups/pre-change-*.tar.gz 2>/dev/null \
    | { if [ -n "${keep}" ]; then grep -Fvx -- "${keep}" || true; else cat; fi; } \
    | tail -n +6 | xargs -r rm -f || true
  return 0
}

_url_from_log() {
  # _url_from_log LOG [log-only]
  # The tunnel URL from a bounded log tail, marker-aware exactly like
  # sync and the watchdog. log-only is for waits after a restart: only
  # fresh log evidence counts, never a cache (an older cache different
  # from the pre-restart URL would otherwise be accepted as "new").
  # Otherwise (show/status), when the log has no evidence either way,
  # the newer strictly validated sync/watchdog cache wins; legacy
  # timestamps are 0, an exact tie keeps the watchdog, and a
  # timestamped cache from clearly before the unit started is rejected
  # (fallback-only bounded systemctl; if systemd cannot answer, the
  # timestamps alone decide). A requested new tunnel never falls back.
  python3 - "$1" "${2:-}" <<'PYEOF'
import json, os, re, subprocess, sys, time
log, mode = sys.argv[1], sys.argv[2]
text = ""
try:
    size = os.path.getsize(log)
    with open(log, "rb") as f:
        f.seek(max(0, size - 262144))
        text = f.read(262144).decode(errors="replace")
except OSError:
    pass
idx = text.rfind("Requesting new quick Tunnel")
seg = text[idx:] if idx >= 0 else text
urls = re.findall(r"https://[a-z0-9-]+\.trycloudflare\.com", seg)
if urls:
    print(urls[-1]); raise SystemExit(0)
if idx >= 0 or mode == "log-only":
    print(""); raise SystemExit(0)
tunnel = {"tunnel.log": "vpn", "panel-tunnel.log": "panel"}.get(
    os.path.basename(log))
if not tunnel:
    print(""); raise SystemExit(0)
host_re = re.compile(r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.trycloudflare\.com")
def cached(name):
    path = os.path.join(os.path.dirname(log), name)
    try:
        if os.path.getsize(path) > 4 * 1024 * 1024:
            return {}
        with open(path) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}
def evidence(value):
    if isinstance(value, bool):
        return 0
    try:
        at = max(0, int(value))
    except Exception:
        return 0
    return at if at <= int(time.time()) + 300 else 0
candidates = []
item = cached("watchdog-state.json").get(tunnel)
if isinstance(item, dict):
    url = item.get("url")
    if (isinstance(url, str) and url.startswith("https://")
            and host_re.fullmatch(url[8:])):
        candidates.append((evidence(item.get("url_at")), 1, url))
data = cached("sync-state.json")
host = data.get(tunnel + "_host")
if isinstance(host, str) and host_re.fullmatch(host):
    candidates.append((evidence(data.get(tunnel + "_host_at")), 0,
                       "https://" + host))
if candidates and any(at for at, _, _ in candidates):
    unit = "sui-tunnel" if tunnel == "vpn" else "sui-panel-tunnel"
    try:
        out = subprocess.run(
            ["systemctl", "show", unit, "-p", "ActiveEnterTimestamp",
             "--value", "--timestamp=unix"], stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, timeout=5,
            check=False).stdout.strip()
        started = int(out)
    except Exception:
        started = 0
    if started > 0:
        candidates = [c for c in candidates
                      if not c[0] or started <= c[0] + 2]
print(max(candidates)[2] if candidates else "")
PYEOF
}
tunnel_url() { _url_from_log "${TLOG}"; }

panel_tunnel_url() { _url_from_log "${PTLOG}"; }

wait_url() {
  # wait_url [OLD_URL] — with OLD_URL, the old log hostname never counts.
  local i u old="${1:-}"
  for i in $(seq 1 45); do
    u=$(_url_from_log "${TLOG}" log-only)
    [ -n "${u}" ] && [ "${u}" != "${old}" ] && return 0
    sleep 1
  done
  return 1
}

wait_panel_url() {
  local i u old="${1:-}"
  for i in $(seq 1 45); do
    u=$(_url_from_log "${PTLOG}" log-only)
    [ -n "${u}" ] && [ "${u}" != "${old}" ] && return 0
    sleep 1
  done
  return 1
}

ensure_reconciled_tunnels() {
  # Update paths: restart only a proven stale running tunnel, respect
  # panel-off and deliberately inactive units, wait for the changed
  # hostname, then sync once. Already-latest must not leave stale state.
  local old_vpn old_panel changed=0
  old_vpn=$(tunnel_url || true)
  ensure_tunnel_service sui-tunnel "${IN_PORT}" VPN stale-only
  if [ "${ENSURE_TUNNEL_STARTED:-0}" = "1" ]; then
    changed=1
    wait_url "${old_vpn}" || echo "warning: VPN tunnel restarted; new URL not ready yet"
  fi
  if ! panel_tunnel_disabled; then
    old_panel=$(panel_tunnel_url || true)
    ensure_tunnel_service sui-panel-tunnel "${PANEL_PORT}" panel stale-only
    if [ "${ENSURE_TUNNEL_STARTED:-0}" = "1" ]; then
      changed=1
      wait_panel_url "${old_panel}" || echo "warning: panel tunnel restarted; new URL not ready yet"
    fi
  fi
  if [ "${changed}" = "1" ]; then
    python3 "${DIR}/sync.py" || echo "sync failed; the sync timer will retry"
  fi
  systemctl enable --now sui-watchdog.timer >/dev/null 2>&1 || true
}

vpn_healthy_code() {
  # The WebSocket inbound root is 404; 400/405 also prove the origin.
  # Every 5xx (including Cloudflare 520-527/530/531), 1016, 000,
  # redirects, and unexpected codes fail.
  case "$1" in 400|404|405) return 0 ;; *) return 1 ;; esac
}

wait_panel() {
  local i code
  for i in $(seq 1 30); do
    code=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PANEL_PORT}${PANEL_BASE_PATH}login" 2>/dev/null || echo 000)
    [ "${code}" != "000" ] && return 0
    sleep 1
  done
  return 1
}

cf_api() {
  # cf_api METHOD PATH [json-body] -> response body on stdout
  local method="$1" path="$2" body="${3:-}"
  if [ -n "${body}" ]; then
    curl -s --max-time 30 -X "${method}" "${CF_API}${path}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}" \
      -H "Content-Type: application/json" --data "${body}"
  else
    curl -s --max-time 30 -X "${method}" "${CF_API}${path}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}"
  fi
}

resolve_worker_names() {
  # Effective Worker/KV names: an explicit env value wins, then the names
  # stored from a previous deploy (state.env), then the defaults.
  # Sets WORKER_NAME / KV_TITLE and remembers the stored KV title in
  # STORED_KV_TITLE for the reuse decision below.
  # NOTE: the stored values are read from the state FILE, not the shell
  # variables — an env value given on the command line is already in the
  # shell variables at this point, and mistaking it for "stored" made
  # the installer reuse the old shared namespace when moving a server
  # to new names (the worker got the new name, the KV did not).
  local stored_name="" stored_title=""
  if [ -f "${STATE}" ]; then
    stored_name=$(grep '^WORKER_NAME=' "${STATE}" 2>/dev/null | tail -n 1 | cut -d= -f2-)
    stored_title=$(grep '^KV_TITLE=' "${STATE}" 2>/dev/null | tail -n 1 | cut -d= -f2-)
  fi
  WORKER_NAME="${WORKER_NAME_REQ:-${stored_name:-sui-sub}}"
  KV_TITLE="${KV_TITLE_REQ:-${stored_title:-sui-sub}}"
  STORED_WORKER_NAME="${stored_name}"
  STORED_KV_TITLE="${stored_title}"
}

random_name() {
  # A random, prefix-free name: a letter + 10 hex chars, e.g. w0000000000.
  # No shared string, so no two repo users share a fingerprint in
  # their fixed address.
  printf 'w%s' "$(head -c 5 /dev/urandom | od -An -tx1 | tr -d ' \n')"
}

valid_subdomain() {
  # Cloudflare workers.dev subdomain: lowercase letters, digits,
  # hyphens; 1-63 chars; must not start or end with a hyphen.
  [ -n "$1" ] || return 1
  [ "${#1}" -le 63 ] || return 1
  case "$1" in *[!a-z0-9-]*) return 1 ;; esac
  case "$1" in -*) return 1 ;; esac
  case "$1" in *-) return 1 ;; esac
  return 0
}

valid_worker_name() {
  # Worker name: starts with a letter; letters, digits, hyphens,
  # underscores; 1-63 chars.
  [ -n "$1" ] || return 1
  [ "${#1}" -le 63 ] || return 1
  case "$1" in *[!a-zA-Z0-9_-]*) return 1 ;; esac
  case "$1" in [!a-zA-Z]*) return 1 ;; esac
  return 0
}

prompt_worker_name() {
  # Fresh install, no explicit name: let the user pick a custom Worker
  # name (interactive), or take a random one (non-interactive). The name
  # is the first label of the fixed address, so a shared default would
  # be a fingerprint one filter rule could block for every repo user.
  # Sets WORKER_NAME (and KV_TITLE, unless explicitly requested).
  # CURRENT_SUBDOMAIN (when set) is shown so the user sees the full
  # address shape: the address is ALWAYS <worker>.<subdomain>.workers.dev
  # — the subdomain belongs to the Cloudflare account, the worker name
  # to this server. There is no single-label <name>.workers.dev.
  local suggestion answer
  suggestion=$(random_name)
  if [ -n "${CURRENT_SUBDOMAIN:-}" ]; then
    echo "Your account's workers.dev subdomain is '${CURRENT_SUBDOMAIN}', so the fixed address will be https://<name>.${CURRENT_SUBDOMAIN}.workers.dev"
    echo "(to change the subdomain itself: sudo sui-vpn change-subdomain)"
  else
    echo "Your fixed address will be https://<name>.<subdomain>.workers.dev — you will pick the subdomain next."
  fi
  if [ -t 0 ]; then
    echo "Pick a Worker name for this server (first part of the address) — something unique, not 'sui-sub' — or press Enter to use ${suggestion}."
    printf 'Worker name (Enter for %s): ' "${suggestion}"
    read -r answer || answer=""
    if [ -z "${answer}" ]; then
      WORKER_NAME="${suggestion}"
    else
      WORKER_NAME="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z')"
    fi
    if ! valid_worker_name "${WORKER_NAME}"; then
      echo "'${WORKER_NAME}' is not a valid Worker name (starts with a letter; letters, digits, hyphens, underscores; up to 63 chars); using ${suggestion} instead."
      WORKER_NAME="${suggestion}"
    fi
  else
    echo "no Worker name given; using '${suggestion}' for this server (set WORKER_NAME to choose your own)."
    WORKER_NAME="${suggestion}"
  fi
  if [ -z "${KV_TITLE_REQ}" ]; then KV_TITLE="${WORKER_NAME}"; fi
  # Not persisted yet: deploy_worker stores the names only after they
  # are proven free (or this server's own), so a failed check cannot
  # leave unverified names in state for the next run to trust.
}

current_subdomain() {
  # Print the account's current workers.dev subdomain. Empty with
  # return 0 only when Cloudflare proves there is none (404, or a
  # successful empty result); return 2 when the call failed, so a
  # transient outage can never be read as "none" and register a new
  # subdomain over every existing address on the account.
  local body code
  body=$(curl -s --max-time 15 -w '
%{http_code}' \
    "${CF_API}/accounts/${CF_ACCOUNT_ID}/workers/subdomain" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" 2>/dev/null || echo "000")
  code=$(printf '%s' "${body}" | tail -1)
  case "${code}" in 200) : ;; 404) return 0 ;; *) return 2 ;; esac
  printf '%s' "${body}" | head -n -1 | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit(2)
if d.get('success') is not True:
    raise SystemExit(2)
print((d.get('result') or {}).get('subdomain',''))
" 2>/dev/null
}

put_subdomain() {
  # PUT a new workers.dev subdomain for the account. Returns 0 when
  # Cloudflare accepts it; on failure prints the API response.
  local resp ok
  resp=$(cf_api PUT "/accounts/${CF_ACCOUNT_ID}/workers/subdomain" "{\"subdomain\":\"$1\"}")
  ok=$(printf '%s' "${resp}" | python3 -c "import sys,json;print(json.load(sys.stdin).get('success'))" 2>/dev/null)
  if [ "${ok}" = "True" ]; then return 0; fi
  echo "${resp}"
  return 1
}

ask_keep_or_change_subdomain() {
  # SUBDOMAIN holds the account's current subdomain. On a fresh install
  # the user gets to keep it or type a custom one — never silently keep
  # a name they never chose. Changing it changes the fixed address of
  # EVERY worker on the account, so say so. Returns 0 on success.
  local answer resp
  echo "Your account's workers.dev subdomain is '${SUBDOMAIN}'."
  echo "Changing it changes the fixed address of EVERY worker on this account."
  echo "Press Enter to keep '${SUBDOMAIN}', or type a new custom subdomain."
  printf 'Subdomain (Enter to keep %s): ' "${SUBDOMAIN}"
  read -r answer || answer=""
  [ -z "${answer}" ] && return 0
  answer="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z')"
  valid_subdomain "${answer}" || { echo "'${answer}' is not a valid subdomain (lowercase letters, digits, hyphens; 1-63 chars). To change it later: sudo sui-vpn change-subdomain <name>"; return 1; }
  [ "${answer}" = "${SUBDOMAIN}" ] && return 0
  resp=$(put_subdomain "${answer}") || { echo "Cloudflare did not accept '${answer}': ${resp}. To change it later: sudo sui-vpn change-subdomain <name>"; return 1; }
  echo "workers.dev subdomain changed: ${SUBDOMAIN} -> ${answer}"
  SUBDOMAIN="${answer}"
  return 0
}

register_subdomain() {
  # Sets SUBDOMAIN (global) to the account's workers.dev subdomain.
  # If the account has none, registers one — an explicit
  # WORKERS_SUBDOMAIN, a custom name the user types, or a random one.
  # Never a shared/predictable name: one filter rule on a shared
  # address would block every repo user at once. Returns 0 on success.
  # If the account already HAS one, a fresh interactive install asks
  # keep-or-change instead of silently keeping a name the user never
  # chose; a re-install keeps it silently.
  local candidate tries suggestion answer rc
  SUBDOMAIN=$(current_subdomain); rc=$?
  if [ "${rc}" = "2" ]; then
    echo "could not check the account's workers.dev subdomain (Cloudflare unreachable or refused); refusing to guess or register a new one."
    return 1
  fi
  if [ -n "${SUBDOMAIN}" ]; then
    if [ "${FRESH_DEPLOY:-0}" = "1" ] && [ -t 0 ]; then
      ask_keep_or_change_subdomain || return 1
    fi
    return 0
  fi
  if [ "${FRESH_DEPLOY:-0}" != "1" ]; then
    # An existing install already has an address in users' hands. If
    # the account subdomain is gone, only an explicit change-subdomain
    # may pick its replacement -- an ordinary redeploy never does.
    echo "this account has no workers.dev subdomain, but this is an existing install; refusing to register a new address. Use: sudo sui-vpn change-subdomain <name>"
    return 1
  fi
  if [ -n "${WORKERS_SUBDOMAIN:-}" ]; then
    candidate="$(printf '%s' "${WORKERS_SUBDOMAIN}" | tr 'A-Z' 'a-z')"
    if valid_subdomain "${candidate}"; then
      if put_subdomain "${candidate}"; then
        SUBDOMAIN="${candidate}"; echo "registered workers.dev subdomain: ${SUBDOMAIN}"; return 0
      fi
      echo "WORKERS_SUBDOMAIN '${candidate}' was not accepted (taken or invalid)."
    else
      echo "WORKERS_SUBDOMAIN '${candidate}' is not a valid subdomain; ignoring it."
    fi
  fi
  if [ -t 0 ]; then
    echo "This Cloudflare account has no workers.dev subdomain yet. It becomes part of your fixed address — pick a custom, unique name, not a shared name or anything from this repo, so one filter rule can't block every user at once."
  fi
  tries=0
  while [ "${tries}" -lt 8 ]; do
    tries=$((tries + 1))
    if [ -t 0 ]; then
      suggestion=$(random_name)
      printf 'workers.dev subdomain (Enter for %s): ' "${suggestion}"
      read -r answer || answer=""
      if [ -z "${answer}" ]; then
        candidate="${suggestion}"
      else
        candidate="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z')"
      fi
      if ! valid_subdomain "${candidate}"; then
        echo "'${candidate}' is not a valid subdomain (lowercase letters, digits, hyphens; 1-63 chars)."
        continue
      fi
    else
      candidate=$(random_name)
    fi
    if put_subdomain "${candidate}"; then
      SUBDOMAIN="${candidate}"; echo "registered workers.dev subdomain: ${SUBDOMAIN}"; return 0
    fi
    echo "subdomain '${candidate}' was not accepted (taken or invalid); trying another..."
  done
  echo "could not register a workers.dev subdomain."
  echo "Register one in the dashboard (Workers & Pages) and re-run deploy-worker."
  return 1
}

worker_name_taken() {
  # worker_name_taken NAME — 0 taken, 1 free (404 only), 2 unknown.
  # 000/403/5xx must never read as "free": that is how a second server
  # would silently take over another server's Worker during an outage.
  local code
  code=$(curl -s --max-time 15 -o /dev/null -w '%{http_code}' \
    "${CF_API}/accounts/${CF_ACCOUNT_ID}/workers/scripts/${1}" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" 2>/dev/null || echo 000)
  case "${code}" in 200) return 0 ;; 404) return 1 ;; *) return 2 ;; esac
}

kv_title_taken() {
  # kv_title_taken TITLE — 0 taken, 1 free, 2 unknown (the list call
  # failed or did not say success; an empty-looking error is not free).
  local found
  found=$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces?per_page=100" 2>/dev/null \
    | KV_TITLE="$1" python3 -c "
import sys,json,os
d=json.load(sys.stdin)
if d.get('success') is not True or not isinstance(d.get('result'), list):
    print('unknown')
else:
    print(1 if any(n.get('title')==os.environ['KV_TITLE'] for n in d['result']) else 0)
" 2>/dev/null)
  case "${found}" in 1) return 0 ;; 0) return 1 ;; *) return 2 ;; esac
}

names_free() {
  # names_free WORKER [KV] — 0 both free, 1 either taken, 2 unknown.
  local rc
  worker_name_taken "$1"; rc=$?
  [ "${rc}" = "1" ] || return $((rc == 0 ? 1 : 2))
  kv_title_taken "${2:-$1}"; rc=$?
  [ "${rc}" = "1" ] || return $((rc == 0 ? 1 : 2))
  return 0
}

suggest_worker_names() {
  # Print the first free Worker/KV name, starting from the requested one
  # (example -> example-2 -> example-3 ...; example-2 -> example-3 ...).
  local stem tail suffix candidate
  tail="${WORKER_NAME##*-}"
  case "${tail}" in
    ''|*[!0-9]*) stem="${WORKER_NAME}"; suffix=1 ;;
    *) stem="${WORKER_NAME%-*}"; suffix="${tail}" ;;
  esac
  candidate="${WORKER_NAME}"
  local rc
  while :; do
    names_free "${candidate}"; rc=$?
    if [ "${rc}" = "0" ]; then echo "${candidate}"; return 0; fi
    [ "${rc}" = "2" ] && return 2
    suffix=$((suffix + 1))
    [ "${suffix}" -gt 60 ] && return 1
    candidate="${stem}-${suffix}"
  done
}

ensure_unique_worker_names() {
  # A fresh install must never silently reuse another server's Worker +
  # KV: if the requested names are taken, say so and pick the next free
  # pair — or let the user type a name when interactive. One API token
  # can therefore serve any number of panels (example, example-2, ...).
  # Unknown (000/403/5xx) fails closed: return 1 so the deploy stops
  # with its fallback instead of guessing a name is free.
  local suggestion answer requested="${WORKER_NAME}" requested_kv="${KV_TITLE}" rc
  while :; do
    names_free "${WORKER_NAME}" "${KV_TITLE}"; rc=$?
    [ "${rc}" = "0" ] && break
    if [ "${rc}" = "2" ]; then
      echo "could not verify whether Worker '${WORKER_NAME}' / KV '${KV_TITLE}' are free (Cloudflare unreachable or refused); refusing to guess."
      return 1
    fi
    suggestion=$(suggest_worker_names); rc=$?
    if [ "${rc}" != "0" ]; then
      echo "could not find a verified free Worker/KV name; check Cloudflare, or set WORKER_NAME and KV_TITLE explicitly"
      return 1
    fi
    echo "Worker name '${WORKER_NAME}' (or KV title '${KV_TITLE}') is already used by another install."
    if [ ! -t 0 ]; then
      echo "non-interactive shell: using '${suggestion}' for this server automatically."
      WORKER_NAME="${suggestion}"; KV_TITLE="${suggestion}"
      break
    fi
    printf 'Enter a Worker name for this server, or press Enter to use %s: ' "${suggestion}"
    read -r answer || answer=""
    if [ -z "${answer}" ]; then
      WORKER_NAME="${suggestion}"; KV_TITLE="${suggestion}"
      break
    fi
    answer="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z')"
    if ! valid_worker_name "${answer}"; then
      echo "'${answer}' is not a valid Worker/KV name (starts with a letter; letters, digits, hyphens, underscores; up to 63 chars)."
      continue
    fi
    WORKER_NAME="${answer}"; KV_TITLE="${answer}"
  done
  if [ "${WORKER_NAME}" != "${requested}" ] || [ "${KV_TITLE}" != "${requested_kv}" ]; then
    set_state WORKER_NAME "${WORKER_NAME}"
    set_state KV_TITLE "${KV_TITLE}"
    echo "this server will use Worker '${WORKER_NAME}' and KV '${KV_TITLE}'"
  fi
}

stored_ns_title() {
  # stored_ns_title NS_ID — print that namespace's title. Return 1 when
  # Cloudflare proves it gone (404), 2 when the call failed: an outage
  # must never look like a mismatched id and move a live Worker to a
  # different namespace.
  local body code
  body=$(curl -s --max-time 15 -w '
%{http_code}' \
    "${CF_API}/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces/${1}" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" 2>/dev/null || echo "000")
  code=$(printf '%s' "${body}" | tail -1)
  case "${code}" in 200) : ;; 404) return 1 ;; *) return 2 ;; esac
  printf '%s' "${body}" | head -n -1 | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit(2)
if d.get('success') is not True or not isinstance(d.get('result'), dict):
    raise SystemExit(2)
print(d['result'].get('title',''))
" 2>/dev/null
}

kv_reuse_allowed() {
  # 0 (reuse the stored KV namespace id) when the stored title matches
  # the effective one, or when neither an explicit title nor a stored
  # title exists (legacy same-server re-deploy).
  [ "${STORED_KV_TITLE}" = "${KV_TITLE}" ] && return 0
  [ -z "${KV_TITLE_REQ}" ] && [ -z "${STORED_KV_TITLE}" ] && return 0
  return 1
}

server_code() {
  # The server's short unique code on Cloudflare: the first 8 hex chars
  # of its identity UUID. Stable for the life of the install (the first
  # client is never recreated), unique per server, and stamped in KV as
  # server:code next to server:id — so the installer can recognise this
  # server's Worker + KV on Cloudflare even when state.env is gone.
  # Usage: server_code (reads CLIENT_UUID).
  local u="${CLIENT_UUID:-}"; printf '%s' "${u%%-*}"
}

local_client_uuids() {
  # Print every client UUID in the local panel DB (one per line), or
  # nothing when the DB is missing/unreadable. Read-only.
  [ -f "${DBFILE}" ] || return 0
  python3 - "${DBFILE}" <<'PYEOF' 2>/dev/null
import json, sqlite3, sys
def text(value):
    # s-ui stores JSON columns as SQLite BLOBs; TEXT elsewhere. Bytes
    # must be valid UTF-8, anything else stays invalid.
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None

try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    for (cfg,) in con.execute("SELECT config FROM clients"):
        try:
            obj = json.loads(text(cfg) or "{}")
            vless = obj.get("vless") if isinstance(obj, dict) else None
            uuid = vless.get("uuid") if isinstance(vless, dict) else ""
        except Exception:
            uuid = ""
        if isinstance(uuid, str) and uuid:
            print(uuid.lower())
except Exception:
    pass
PYEOF
}

panel_sub_secret() {
  # panel_sub_secret — print the SUB_SECRET recovered from the panel's
  # stored subURI setting (https://<worker>/sub/<secret>/), or nothing
  # when the panel has no secret. Used when state.env is lost: the
  # secret lives in the panel DB, not only in state.env.
  [ -f "${DBFILE}" ] || return 0
  python3 - "${DBFILE}" <<'PYEOF' 2>/dev/null
import re, sqlite3, sys
def text(value):
    # s-ui stores JSON columns as SQLite BLOBs; TEXT elsewhere. Bytes
    # must be valid UTF-8, anything else stays invalid.
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None

try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    row = con.execute("SELECT value FROM settings WHERE key='subURI'").fetchone()
    uri = text((row or [""])[0]) or ""
    m = re.search(r"/sub/([^/]+)/?$", uri.rstrip("/"))
    if m:
        print(m.group(1))
except Exception:
    pass
PYEOF
}

panel_sub_uri() {
  # Print the panel's stored subURI, or nothing. Read-only; BLOB-safe.
  [ -f "${DBFILE}" ] || return 0
  python3 - "${DBFILE}" <<'PYEOF' 2>/dev/null
import sqlite3, sys
try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    row = con.execute("SELECT value FROM settings WHERE key='subURI'").fetchone()
    value = (row or [""])[0]
    if isinstance(value, (bytes, bytearray)):
        value = bytes(value).decode("utf-8")
    if isinstance(value, str):
        print(value)
except Exception:
    pass
PYEOF
}

workers_dev_identity() {
  # workers_dev_identity URL — print "<worker> <subdomain>" for a
  # https://<worker>.<subdomain>.workers.dev[/...] address, else nothing.
  printf '%s' "${1:-}" \
    | sed -n 's#^https://\([A-Za-z0-9][A-Za-z0-9_-]*\)\.\([a-z0-9][a-z0-9-]*\)\.workers\.dev\(/.*\)\{0,1\}$#\1 \2#p'
}

reconcile_sub_secret() {
  # The subscription secret is never generated or rotated here. A
  # SUB_SECRET line in state.env (including an empty one) wins exactly
  # as stored -- an ambient env value must not leak into the subURI
  # while alerts.py builds the Worker binding from the file. A legacy
  # state file with no line recovers the secret from the panel subURI
  # (empty for plain /sub/ links) and records it, so the Worker binding
  # and the subURI always describe the same existing address.
  if grep -q '^SUB_SECRET=' "${STATE}" 2>/dev/null; then
    SUB_SECRET=$(grep '^SUB_SECRET=' "${STATE}" | tail -n 1 | cut -d= -f2-)
  else
    SUB_SECRET=$(panel_sub_secret)
    set_state SUB_SECRET "${SUB_SECRET}"
  fi
}

local_client_name() {
  # local_client_name UUID — the exact DB client name for that UUID
  # when it is safe to store in state.env, else nothing.
  [ -f "${DBFILE}" ] || return 0
  python3 - "${DBFILE}" "${1:-}" <<'PYEOF' 2>/dev/null
import json, re, sqlite3, sys
def text(value):
    if isinstance(value, (bytes, bytearray)):
        try:
            return bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None
try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    for name, config in con.execute("SELECT name, config FROM clients"):
        try:
            vless = json.loads(text(config) or "{}").get("vless") or {}
        except Exception:
            continue
        if str(vless.get("uuid", "")).lower() == sys.argv[2].lower():
            name = text(name) or ""
            if re.fullmatch(r"[A-Za-z0-9._-]+", name):
                print(name)
            break
except Exception:
    pass
PYEOF
}

kv_namespace_id_by_title() {
  # Print the id of the namespace with this title, or nothing when a
  # successful list proves it absent. Return 2 when the list itself
  # failed: an outage must never read as "absent" and create a second
  # namespace under a live Worker.
  cf_api GET "/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces?per_page=100" 2>/dev/null \
    | KV_TITLE="$1" python3 -c "
import sys,json,os
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit(2)
if d.get('success') is not True or not isinstance(d.get('result'), list):
    raise SystemExit(2)
for n in d['result']:
    if n.get('title')==os.environ['KV_TITLE']:
        print(n.get('id','')); break
" 2>/dev/null
}

kv_get_value() {
  # kv_get_value NS_ID KEY — print the raw KV value; nothing on 404,
  # return 2 when the call itself failed (000/403/5xx), so ownership
  # callers can fail closed instead of reading an outage as "no owner".
  local body code
  body=$(curl -s --max-time 15 -w '\n%{http_code}' \
    "${CF_API}/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces/${1}/values/${2}" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" 2>/dev/null || echo "000")
  code=$(printf '%s' "${body}" | tail -1)
  case "${code}" in 200) : ;; 404) return 0 ;; *) return 2 ;; esac
  printf '%s' "${body}" | head -n -1
}

find_own_namespace() {
  # find_own_namespace — print "<ns_id> <title>" of the KV namespace
  # that belongs to THIS server (its server:id is one of the local
  # panel's client UUIDs, or its server:code matches a local client's
  # code), or nothing. Used when state.env has no stored names: the
  # installer adopts this server's existing Worker + KV instead of
  # creating new ones from scratch.
  local uuids ns_list ns_id title sid code rc
  uuids=$(local_client_uuids)
  [ -n "${uuids}" ] || return 1
  ns_list=$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces?per_page=100" 2>/dev/null \
    | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('success') is not True or not isinstance(d.get('result'), list):
    raise SystemExit(2)
for n in d['result']:
    print(n.get('id',''), n.get('title',''))
" 2>/dev/null); rc=$?
  [ "${rc}" = "0" ] || return 2
  [ -n "${ns_list}" ] || return 1
  while read -r ns_id title; do
    [ -n "${ns_id}" ] || continue
    sid=$(kv_get_value "${ns_id}" "server:id"); [ "$?" = "2" ] && return 2
    if [ -n "${sid}" ] && printf '%s\n' "${uuids}" | grep -Fqx "${sid}"; then
      echo "${ns_id} ${title}"
      return 0
    fi
    code=$(kv_get_value "${ns_id}" "server:code"); [ "$?" = "2" ] && return 2
    if [ -n "${code}" ] && printf '%s\n' "${uuids}" | cut -d- -f1 | grep -Fqx "${code}"; then
      echo "${ns_id} ${title}"
      return 0
    fi
  done <<EOF
${ns_list}
EOF
  return 1
}

worker_own_namespace() {
  # worker_own_namespace NAME — print the KV namespace id when the
  # Worker belongs to THIS server (the namespace titled NAME carries
  # our server:id), or nothing. Used when a requested Worker name is
  # taken: our own worker is adopted, another server's is not.
  local ns_id sid rc
  ns_id=$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces?per_page=100" 2>/dev/null \
    | KV_TITLE="$1" python3 -c "
import sys,json,os
d=json.load(sys.stdin)
if d.get('success') is not True or not isinstance(d.get('result'), list):
    raise SystemExit(2)
for n in d['result']:
    if n.get('title')==os.environ['KV_TITLE']:
        print(n.get('id','')); break
" 2>/dev/null); rc=$?
  [ "${rc}" = "0" ] || return 2
  [ -n "${ns_id}" ] || return 1
  sid=$(kv_get_value "${ns_id}" "server:id"); [ "$?" = "2" ] && return 2
  [ -n "${sid}" ] || return 1
  printf '%s\n' "$(local_client_uuids)" | grep -Fqx "${sid}" || return 1
  echo "${ns_id}"
}

guard_namespace_owner() {
  # guard_namespace_owner NS_ID — refuse to use a KV namespace that
  # already belongs to another server (its server:id is not ours).
  # Returns 0 when the namespace is ours or empty, 1 otherwise.
  # Sharing one Worker + KV between servers mixes their panel URLs and
  # subscriptions, so this is a hard stop, not a warning to wait out.
  local body code existing
  body=$(curl -s --max-time 15 -w '\n%{http_code}' \
    "${CF_API}/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces/${1}/values/server:id" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" 2>/dev/null || echo "000")
  code=$(printf '%s' "${body}" | tail -1)
  existing=$(printf '%s' "${body}" | head -n -1)
  if [ "${code}" != "200" ] && [ "${code}" != "404" ]; then
    echo "ERROR: could not verify this KV namespace's owner (HTTP ${code}); refusing to use it."
    return 1
  fi
  if [ "${code}" = "200" ] && [ -n "${existing}" ] \
     && [ "${existing}" != "${CLIENT_UUID:-}" ]; then
    echo "ERROR: this KV namespace already belongs to another server (server:id ${existing}; this server's code is $(server_code))."
    echo "Sharing one Worker + KV between servers mixes their panel URLs and subscriptions."
    echo "Give this server its own names and re-run, e.g.:"
    echo "  WORKER_NAME=example-panel-2 KV_TITLE=example-panel-2 sudo -E bash install.sh deploy-worker"
    return 1
  fi
  return 0
}

install_global_command() {
  # Copy the installer next to the state (so it survives the bundle dir
  # being deleted) and link it into PATH twice: `sudo sui-vpn <command>`
  # and `sudo filtersui` (the numbered menu) both work from any
  # directory afterwards, with no cd.
  if [ "${BUNDLE_DIR}" != "${DIR}" ]; then
    cp "${BUNDLE_DIR}/install.sh" "${DIR}/install.sh" || return 1
  fi
  chmod +x "${DIR}/install.sh" || return 1
  ln -sf "${DIR}/install.sh" "${GLOBAL_LINK}" || return 1
  ln -sf "${DIR}/install.sh" "${FILTERSUI_LINK}" || return 1
  echo "global commands installed: sudo sui-vpn <command> and sudo filtersui (menu)"
  return 0
}

remove_global_command() {
  rm -f "${GLOBAL_LINK}" "${FILTERSUI_LINK}"
}

configure_alert_cron() {
  # Optional external monitor. No alerts.json: touch nothing, so existing
  # installs are unchanged. Enabled: one two-minute Cron Trigger (Workers
  # Free allows five per account). Disabled config: remove this Worker's
  # schedules. Cloudflare API: PUT .../workers/scripts/<name>/schedules.
  local state=0 body resp ok
  python3 "${DIR}/alerts.py" enabled >/dev/null 2>&1 || state=$?
  [ "${state}" = "2" ] && return 0
  if [ "${state}" = "0" ]; then body='[{"cron":"*/2 * * * *"}]'; else body='[]'; fi
  resp=$(cf_api PUT "/accounts/${CF_ACCOUNT_ID}/workers/scripts/${WORKER_NAME}/schedules" "${body}")
  ok=$(printf '%s' "${resp}" | python3 -c "import sys,json;print(json.load(sys.stdin).get('success'))" 2>/dev/null)
  [ "${ok}" = "True" ] || { echo "alert cron update failed (check Workers Scripts Edit and the account cron limit)"; return 1; }
  if [ "${state}" = "0" ]; then echo "external alert monitor: every 2 minutes"; else echo "external alert monitor: off"; fi
}

verify_cf_token() {
  # Verify CF_API_TOKEN with Cloudflare and persist it ONLY on success,
  # so a typo'd token never overwrites a stored working one and an
  # env-supplied token is remembered for the sync timer. Returns 1
  # (nothing stored) on any failure, including an unreachable API.
  local verify tok_ok
  verify=$(cf_api GET "/user/tokens/verify")
  tok_ok=$(printf '%s' "${verify}" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('success'))" 2>/dev/null)
  if [ "${tok_ok}" != "True" ]; then
    echo "Cloudflare token check failed: ${verify}"
    echo "Check the token and its permissions (Account > Workers Scripts > Edit,"
    echo "Account > Workers KV Storage > Edit), then re-run deploy-worker."
    return 1
  fi
  set_state CF_API_TOKEN "${CF_API_TOKEN}"
}

deploy_worker() {
  # Prompts for CF token + account id (hidden), deploys worker + KV.
  # On any failure: print fallback steps and return 1 (install continues).
  load_state
  # An explicit env token/account wins over stored ones (rotation, or
  # fixing a bad stored token); both are persisted only after verify.
  [ -n "${CF_API_TOKEN_REQ:-}" ] && CF_API_TOKEN="${CF_API_TOKEN_REQ}"
  [ -n "${CF_ACCOUNT_ID_REQ:-}" ] && CF_ACCOUNT_ID="${CF_ACCOUNT_ID_REQ}"
  if [ -z "${CF_API_TOKEN:-}" ]; then
    echo ""
    echo "Cloudflare API token needed for the Workers subscription."
    echo "Create it with one click (permissions pre-filled; just press"
    echo "\"Continue to summary\" and \"Create Token\"):"
    echo "  ${TOKEN_LINK}"
    echo "Or create it manually at: dash.cloudflare.com -> My Profile -> API Tokens -> Create Token"
    echo "Permissions: Account > Workers Scripts > Edit, Account > Workers KV Storage > Edit,"
    echo "Account > Account Settings > Read"
    read -r -s -p "Paste Cloudflare API token (hidden): " CF_API_TOKEN; echo ""
    [ -n "${CF_API_TOKEN}" ] || { echo "no token given; skipping worker deploy"; return 1; }
  fi
  export CF_API_TOKEN

  # Verify before doing (or storing) anything else, so a wrong token
  # fails here with a clear message instead of halfway through.
  verify_cf_token || return 1

  # Pick the account automatically: most tokens see exactly one account.
  # With several, list them and ask which one; with none, the token is
  # useless for this deploy.
  if [ -z "${CF_ACCOUNT_ID:-}" ]; then
    local accts count
    accts=$(cf_api GET "/accounts?per_page=100")
    count=$(printf '%s' "${accts}" | python3 -c "import sys,json;d=json.load(sys.stdin);print(len(d.get('result') or []))" 2>/dev/null)
    if [ "${count}" = "1" ]; then
      CF_ACCOUNT_ID=$(printf '%s' "${accts}" | python3 -c "import sys,json;d=json.load(sys.stdin);print((d.get('result') or [{}])[0].get('id',''))" 2>/dev/null)
      echo "using Cloudflare account: ${CF_ACCOUNT_ID}"
    elif [ -n "${count}" ] && [ "${count}" -gt 1 ]; then
      echo "this token can see ${count} accounts:"
      printf '%s' "${accts}" | python3 -c "import sys,json;d=json.load(sys.stdin);[print('  '+str(a.get('id'))+'  '+str(a.get('name',''))) for a in d.get('result') or []]" 2>/dev/null
      read -r -p "Cloudflare Account ID: " CF_ACCOUNT_ID
    else
      echo "this token cannot see any Cloudflare account: ${accts}"
      return 1
    fi
    [ -n "${CF_ACCOUNT_ID}" ] || { echo "no account id given; skipping worker deploy"; return 1; }
  fi
  # Persist env-supplied ids too (token already verified above). The
  # account itself is not probed: a token without Account Settings Read
  # can still deploy Workers, and probing would break such installs;
  # a wrong id fails the namespace call below without touching anything.
  set_state CF_ACCOUNT_ID "${CF_ACCOUNT_ID}"
  export CF_ACCOUNT_ID

  # Effective Worker/KV names (explicit env > stored > defaults). A
  # second server needs different names — see the comment at the top.
  # Nothing is persisted yet: storing the fallback defaults before
  # self-recognition once meant a single failed Cloudflare check left
  # them in state, and the next run trusted them instead of adopting
  # this server's real Worker + KV.
  resolve_worker_names
  reconcile_sub_secret
  local existing_uri existing_identity
  existing_uri=$(panel_sub_uri)
  existing_identity=$(workers_dev_identity "${existing_uri}")
  [ -n "${existing_identity}" ] \
    || existing_identity=$(workers_dev_identity "${WORKER_URL:-}")

  # Self-recognition: when this server has no stored names (state.env
  # lost, or a DB restored without it), do not create a new Worker + KV
  # from scratch. The panel DB still has the clients, and the KV
  # namespace that belongs to this server still carries its server:id
  # — find it and adopt it, so the fixed address never changes.
  if [ -z "${STORED_WORKER_NAME}" ]; then
    local own_ns own_title own_sid own_code own_rc own_name
    own_ns=$(find_own_namespace); own_rc=$?
    if [ "${own_rc}" = "2" ]; then
      echo "could not check Cloudflare for this server's existing Worker + KV; refusing to create new ones blind."
      return 1
    fi
    if [ "${own_rc}" = "0" ]; then
      own_title="${own_ns#* }"
      own_ns="${own_ns%% *}"
      own_sid=$(kv_get_value "${own_ns}" "server:id")
      if [ -z "${own_sid}" ]; then
        # Matched by server:code only: recover the full UUID from the
        # local client whose code it is.
        own_code=$(kv_get_value "${own_ns}" "server:code")
        if [ -n "${own_code}" ]; then
          own_sid=$(local_client_uuids | awk -F- -v c="${own_code}" '$1 == c { print; exit }')
        fi
      fi
      # The KV title is not necessarily the Worker name: the address
      # already in users' hands (panel subURI, else stored WORKER_URL)
      # names the Worker; the namespace keeps its own title and id.
      WORKER_NAME="${existing_identity%% *}"
      [ -n "${WORKER_NAME}" ] || WORKER_NAME="${own_title}"
      KV_TITLE="${own_title}"
      KV_NAMESPACE_ID="${own_ns}"
      CLIENT_UUID="${own_sid:-${CLIENT_UUID}}"
      own_name=$(local_client_name "${CLIENT_UUID}")
      [ -n "${own_name}" ] && CLIENT_NAME="${own_name}"
      # Only a stored subURI may replace the secret; with none, the
      # state secret stands (never blanked, never regenerated).
      if [ -n "${existing_uri}" ]; then SUB_SECRET=$(panel_sub_secret); fi
      set_state KV_NAMESPACE_ID "${KV_NAMESPACE_ID}"
      set_state CLIENT_UUID "${CLIENT_UUID}"
      [ -n "${CLIENT_NAME:-}" ] && set_state CLIENT_NAME "${CLIENT_NAME}"
      set_state SUB_SECRET "${SUB_SECRET}"
      set_state SERVER_CODE "$(server_code)"
      STORED_WORKER_NAME="${WORKER_NAME}"
      STORED_KV_TITLE="${KV_TITLE}"
      echo "found this server's existing Worker + KV on Cloudflare (server code $(server_code)) — reusing them, no new address."
    elif [ -n "${existing_identity}" ] && [ -z "${WORKER_NAME_REQ}" ] && [ -z "${KV_TITLE_REQ}" ]; then
      # No server:id stamp to recognise (a legacy namespace), but the
      # panel subURI / stored URL still proves the existing address.
      # Reuse that Worker name and secret exactly instead of treating
      # this as a fresh install and inventing a new address.
      WORKER_NAME="${existing_identity%% *}"
      KV_TITLE="${STORED_KV_TITLE:-${WORKER_NAME}}"
      if [ -n "${existing_uri}" ]; then
        SUB_SECRET=$(panel_sub_secret)
        set_state SUB_SECRET "${SUB_SECRET}"
      fi
      STORED_WORKER_NAME="${WORKER_NAME}"
      STORED_KV_TITLE="${KV_TITLE}"
      echo "recovered this server's existing Worker address from the panel; reusing it, no new address."
    fi
  fi

  # Fresh deploy (no stored worker name): prompts that ask keep-or-change
  # for things the account already has (e.g. an existing subdomain)
  # fire only here — a re-install of this same server keeps its values
  # silently instead of nagging.
  if [ -z "${STORED_WORKER_NAME}" ]; then FRESH_DEPLOY=1; else FRESH_DEPLOY=0; fi

  # Fresh install, no explicit name: never use a shared default Worker
  # name — it would be the first label of every user's fixed address.
  if [ -z "${STORED_WORKER_NAME}" ] && [ -z "${WORKER_NAME_REQ}" ]; then
    CURRENT_SUBDOMAIN=$(current_subdomain)
    [ "$?" = "2" ] && { echo "could not check the account's workers.dev subdomain; refusing to guess."; return 1; }
    prompt_worker_name
  fi

  # Fresh install (no stored names) or a request for different names:
  # never silently reuse another server's Worker + KV. A re-install of
  # this same server keeps its stored names and skips this check.
  if [ -z "${STORED_WORKER_NAME}" ] \
     || { [ -n "${WORKER_NAME_REQ}" ] && [ "${WORKER_NAME_REQ}" != "${STORED_WORKER_NAME}" ]; } \
     || { [ -n "${KV_TITLE_REQ}" ] && [ "${KV_TITLE_REQ}" != "${STORED_KV_TITLE}" ]; }; then
    ensure_unique_worker_names || return 1
  fi
  # Names are now proven (stored, adopted, recovered, or verified
  # free); only now may state remember them.
  set_state WORKER_NAME "${WORKER_NAME}"
  set_state KV_TITLE "${KV_TITLE}"
  [ -z "${SERVER_CODE:-}" ] && set_state SERVER_CODE "$(server_code)"

  # KV namespace (create or reuse). Re-deploying must reuse the namespace
  # the worker is already bound to — creating a second namespace with
  # the same title would leave the worker reading the old, now-stale
  # one. So: look up by title FIRST, create only if absent.
  local resp ns_id old_ns_id ns_title ns_rc
  old_ns_id="${KV_NAMESPACE_ID:-}"
  if [ -n "${KV_NAMESPACE_ID:-}" ] && kv_reuse_allowed; then
    # Verify the stored id really is the namespace with this title —
    # an earlier buggy deploy could have recorded a mismatched id.
    # Only a proven mismatch/gone falls through; an unreachable API
    # stops the deploy with the live namespace untouched.
    ns_title=$(stored_ns_title "${KV_NAMESPACE_ID}"); ns_rc=$?
    if [ "${ns_rc}" = "2" ]; then
      echo "could not verify the stored KV namespace (Cloudflare unreachable or refused); refusing to move this Worker to another namespace."
      return 1
    fi
    if [ "${ns_rc}" = "0" ] && [ "${ns_title}" = "${KV_TITLE}" ]; then
      ns_id="${KV_NAMESPACE_ID}"
      echo "reusing KV namespace: ${ns_id}"
    else
      echo "stored KV namespace id is not the '${KV_TITLE}' namespace; looking it up by title instead"
    fi
  fi
  if [ -z "${ns_id:-}" ]; then
    ns_id=$(kv_namespace_id_by_title "${KV_TITLE}"); ns_rc=$?
    if [ "${ns_rc}" = "2" ]; then
      echo "could not list KV namespaces (Cloudflare unreachable or refused); refusing to create a duplicate."
      return 1
    fi
    if [ -z "${ns_id}" ]; then
      resp=$(cf_api POST "/accounts/${CF_ACCOUNT_ID}/storage/kv/namespaces" "{\"title\":\"${KV_TITLE}\"}")
      ns_id=$(printf '%s' "${resp}" | python3 -c "import sys,json;d=json.load(sys.stdin);print((d.get('result') or {}).get('id',''))" 2>/dev/null)
    fi
  fi
  [ -n "${ns_id}" ] || { echo "KV namespace create failed: ${resp}"; return 1; }
  if [ -n "${old_ns_id}" ] && [ "${ns_id}" != "${old_ns_id}" ]; then
    # Moved to a different namespace: the sync digest does not cover the
    # namespace, so drop the old sync state — otherwise the next sync
    # would report "unchanged" and never write to the new namespace.
    rm -f "${DIR}/sync-state.json"
    echo "moved to a new KV namespace; sync state reset so the next sync writes everything there"
  fi
  set_state KV_NAMESPACE_ID "${ns_id}"
  export KV_NAMESPACE_ID="${ns_id}"
  echo "KV namespace ready: ${ns_id}"

  # Guard: one Worker + KV serves exactly one server. If this namespace
  # already belongs to another server, stop — sharing it would mix the
  # two servers' panel URLs and subscriptions.
  guard_namespace_owner "${ns_id}" || return 1

  # Upload worker (multipart: metadata + module). The SUB_SECRET is sent
  # as a secret_text variable binding so the worker can require it in
  # /sub/<secret>/<id> links (see worker.js); it is a URL-path secret,
  # not an API credential, and lives in state.env (mode 600) too.
  local meta="${DIR}/worker-meta.json"
  # alerts.py reads state/alerts files itself: no secret on argv or stdout.
  # Without alerts.json this is exactly the old KV (+ optional SUB_SECRET)
  # metadata; with alerts it adds plain labels and secret_text credentials.
  python3 "${DIR}/alerts.py" worker-metadata "${meta}" "${ns_id}" "${STATE}" \
    || { echo "could not build worker metadata"; return 1; }
  resp=$(curl -s --max-time 60 -X PUT "${CF_API}/accounts/${CF_ACCOUNT_ID}/workers/scripts/${WORKER_NAME}" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" \
    -F "metadata=@${meta};type=application/json" \
    -F "worker.js=@${DIR}/worker.js;type=application/javascript+module")
  rm -f "${meta}"
  local ok
  ok=$(printf '%s' "${resp}" | python3 -c "import sys,json;print(json.load(sys.stdin).get('success'))" 2>/dev/null)
  [ "${ok}" = "True" ] || { echo "worker upload failed: ${resp}"; return 1; }
  echo "worker uploaded: ${WORKER_NAME}"
  configure_alert_cron || return 1

  # Enable workers.dev route + get account subdomain (a custom/random
  # one is registered if the account has none — see register_subdomain;
  # without a subdomain the worker has no fixed address at all).
  cf_api POST "/accounts/${CF_ACCOUNT_ID}/workers/scripts/${WORKER_NAME}/subdomain" '{"enabled":true}' >/dev/null
  register_subdomain || return 1
  set_state WORKER_URL "https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev"
  echo "worker URL: https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev"

  set_panel_suburi
  return 0
}

set_panel_suburi() {
  # Point the panel's subscription links at this server's worker URL
  # (with the secret, when set): s-ui composes each client's link as
  # subURI + client name, so this is what makes panel-generated links
  # work without editing. Always sets it — a stale subURI after a
  # worker/subdomain move would keep pointing panel links at the old
  # address. The panel reads settings from the DB per request; restart
  # it so the new value is picked up for sure.
  local sub_uri
  if [ -n "${SUB_SECRET:-}" ]; then
    sub_uri="https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev/sub/${SUB_SECRET}/"
  else
    sub_uri="https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev/sub/"
  fi
  python3 - "${DBFILE}" "${sub_uri}" <<'PYEOF' || { echo "warning: could not set panel subURI in DB"; return 0; }
import sqlite3, sys
db, uri = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
cur = con.execute("UPDATE settings SET value=? WHERE key='subURI'", (uri,))
if cur.rowcount == 0:
    con.execute("INSERT INTO settings(key,value) VALUES('subURI',?)", (uri,))
con.commit(); con.close()
print(f"panel subscription URI set to {uri}")
PYEOF
  systemctl restart sui-panel >/dev/null 2>&1 || true
}

cmd_change_subdomain() {
  # change-subdomain [name] — replace the Cloudflare account's
  # workers.dev subdomain. The subdomain is per-ACCOUNT, so this
  # changes the fixed address of EVERY worker on the account at once;
  # each other server must re-run deploy-worker afterwards so its
  # stored worker URL is refreshed. Use it to drop an old shared or
  # guessable subdomain for a custom one.
  load_state
  [ -n "${CF_API_TOKEN:-}" ] || { echo "no Cloudflare token in state; run install first"; return 1; }
  [ -n "${CF_ACCOUNT_ID:-}" ] || { echo "no Cloudflare account in state; run install first"; return 1; }
  [ -n "${WORKER_NAME:-}" ] || { echo "no Worker name in state; run install first"; return 1; }
  local current new_name resp suggestion rc
  current=$(current_subdomain); rc=$?
  [ "${rc}" = "2" ] && { echo "could not check the current workers.dev subdomain; nothing was changed."; return 1; }
  echo "current workers.dev subdomain: ${current:-none}"
  echo "This changes the fixed address of EVERY worker on this Cloudflare account."
  echo "Afterwards, on each OTHER server on this account, re-run: sudo sui-vpn deploy-worker"
  if [ -n "${1:-}" ]; then
    new_name="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
  elif [ -t 0 ]; then
    suggestion=$(random_name)
    printf 'new workers.dev subdomain (Enter for %s): ' "${suggestion}"
    read -r new_name || new_name=""
    if [ -z "${new_name}" ]; then
      new_name="${suggestion}"
    else
      new_name="$(printf '%s' "${new_name}" | tr 'A-Z' 'a-z')"
    fi
  else
    new_name=$(random_name)
    echo "no name given; using '${new_name}' (pass a name to choose your own)."
  fi
  valid_subdomain "${new_name}" || { echo "'${new_name}' is not a valid subdomain (lowercase letters, digits, hyphens; 1-63 chars)."; return 1; }
  if [ "${new_name}" = "${current}" ]; then
    echo "already '${new_name}'; nothing to change."
    return 0
  fi
  # Account-wide and irreversible for the old address: always ask
  # first, in the menu and on the command line.
  echo "Change the workers.dev subdomain from '${current}' to '${new_name}'?"
  echo "This changes the fixed address of EVERY worker on this account."
  read -r -p "Continue? [y/N] " ans
  case "${ans}" in y|Y) : ;; *) echo "aborted"; return 0 ;; esac
  resp=$(put_subdomain "${new_name}") || { echo "Cloudflare did not accept '${new_name}': ${resp}"; return 1; }
  echo "workers.dev subdomain changed: ${current} -> ${new_name}"
  SUBDOMAIN="${new_name}"
  set_state WORKER_URL "https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev"
  echo "new worker URL: https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev"
  echo "new fixed panel address: https://${WORKER_NAME}.${SUBDOMAIN}.workers.dev${PANEL_BASE_PATH:-/app/}"
  set_panel_suburi
  check_and_update_binaries
  echo "Done. On each OTHER server on this account, re-run: sudo sui-vpn deploy-worker"
}

worker_fallback_steps() {
  cat <<EOF

----- WORKER DEPLOY FAILED — manual fallback (panel + tunnel still work) -----
1. dash.cloudflare.com -> Workers & Pages -> Create -> Worker, name: ${WORKER_NAME}
2. Paste the contents of ${DIR}/worker.js, Deploy.
3. Worker -> Settings -> Bindings -> KV namespace: variable SUB_KV,
   create namespace "${KV_TITLE}" and bind it.
4. Worker -> Settings -> Domains & Routes: enable the workers.dev route.
5. On this server, save the values into ${STATE} (mode 600):
   CF_API_TOKEN=..., CF_ACCOUNT_ID=..., KV_NAMESPACE_ID=..., WORKER_URL=https://${WORKER_NAME}.<your-subdomain>.workers.dev
6. Run: sudo bash install.sh sync-now
------------------------------------------------------------------------------
EOF
}

sync_state_info() {
  # Prints "<last_run epoch>|<last_error>" from the sync state file, or
  # fails when no sync has run yet. Used by the health check and status.
  [ -f "${DIR}/sync-state.json" ] || return 1
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(f\"{d.get('last_run','')}|{d.get('last_error') or ''}\")" "${DIR}/sync-state.json" 2>/dev/null
}

panel_port_squatter() {
  # Prints "<pid> (<name>)" for each process OTHER than the sui-panel
  # service listening on PANEL_PORT, one per line; prints nothing and
  # returns 1 when the port is held only by the service (or by nobody).
  # A stray s-ui — a manual start, or an old install's autostart —
  # binds the port first, so the systemd panel crash-loops with
  # "bind: address already in use" instead of starting.
  # Finding it here turns a silent crash-loop into one named line.
  # Needs root to see other processes' pids; without it, nothing is
  # reported and the caller treats the port as clean.
  command -v ss >/dev/null 2>&1 || return 1
  local svc_pid listeners line pid name found
  svc_pid=$(systemctl show -p MainPID --value sui-panel 2>/dev/null || echo 0)
  if [ -z "${svc_pid}" ]; then svc_pid=0; fi
  listeners=$(ss -tlnp 2>/dev/null | grep -E "[:.]${PANEL_PORT}[[:space:]]" || true)
  if [ -z "${listeners}" ]; then return 1; fi
  found=0
  while IFS= read -r line; do
    pid=$(printf '%s' "${line}" | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
    if [ -z "${pid}" ]; then continue; fi
    if [ "${pid}" = "${svc_pid}" ]; then continue; fi
    name=$(printf '%s' "${line}" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p')
    printf '%s (%s)\n' "${pid}" "${name:-unknown}"
    found=1
  done <<EOF
${listeners}
EOF
  if [ "${found}" = "1" ]; then return 0; else return 1; fi
}

run_checks() {
  echo "----- checks -----"
  if systemctl is-active --quiet sui-panel; then echo "PASS panel service active"; else echo "FAIL panel service not active"; fi
  local sq
  if sq=$(panel_port_squatter); then
    echo "FAIL panel port ${PANEL_PORT} held by another process: ${sq} — the panel cannot start while it holds the port (kill it, then: systemctl restart sui-panel)"
  else
    echo "PASS panel port ${PANEL_PORT} not held by another process"
  fi
  if systemctl is-active --quiet sui-tunnel; then echo "PASS tunnel service active"; else echo "FAIL tunnel service not active"; fi
  if panel_tunnel_disabled; then echo "SKIP panel tunnel service (panel-off)"; elif systemctl is-active --quiet sui-panel-tunnel; then echo "PASS panel tunnel service active"; else echo "FAIL panel tunnel service not active"; fi
  local code
  code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PANEL_PORT}${PANEL_BASE_PATH}login" 2>/dev/null || echo 000)
  if [ "${code}" = "200" ]; then echo "PASS panel login page on secret path (HTTP 200)"; else echo "FAIL panel login page on secret path (HTTP ${code})"; fi
  code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PANEL_PORT}/" 2>/dev/null || echo 000)
  if [ "${code}" = "404" ]; then echo "PASS panel root path returns 404 (panel hidden)"; else echo "FAIL panel root path (HTTP ${code}, expected 404)"; fi
  code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${IN_PORT}/" 2>/dev/null || echo 000)
  if vpn_healthy_code "${code}"; then echo "PASS sing-box inbound responds on 127.0.0.1:${IN_PORT} (HTTP ${code})"; else echo "FAIL sing-box inbound on 127.0.0.1:${IN_PORT} (HTTP ${code})"; fi
  local u
  u=$(tunnel_url)
  if [ -n "${u}" ]; then echo "PASS tunnel URL: ${u}"; else echo "FAIL tunnel URL not found yet (see: sudo bash install.sh status)"; fi
  u=$(panel_tunnel_url)
  if panel_tunnel_disabled; then echo "SKIP panel tunnel URL (panel-off)"; elif [ -n "${u}" ]; then echo "PASS panel URL: ${u}${PANEL_BASE_PATH}"; else echo "FAIL panel tunnel URL not found yet (see: sudo bash install.sh status)"; fi
  if [ -n "${WORKER_URL:-}" ]; then
    code=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "${WORKER_URL}/health" 2>/dev/null || echo 000)
    if [ "${code}" = "200" ]; then echo "PASS worker /health OK: ${WORKER_URL}"; else echo "FAIL worker /health (HTTP ${code}): ${WORKER_URL}"; fi
  else
    echo "SKIP worker check (not deployed)"
  fi
  # End-to-end: the subscription itself must come back from the worker
  # (KV + worker + the client's key in one call), and the panel must
  # answer through its own tunnel — a local 200 on 127.0.0.1 is not
  # proof that the public path works.
  if [ -n "${WORKER_URL:-}" ] && [ -n "${CLIENT_UUID:-}" ]; then
    local sub_url="${WORKER_URL}/sub/"
    [ -n "${SUB_SECRET:-}" ] && sub_url="${sub_url}${SUB_SECRET}/"
    sub_url="${sub_url}${CLIENT_UUID}"
    code=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "${sub_url}" 2>/dev/null || echo 000)
    if [ "${code}" = "200" ]; then echo "PASS worker /sub serves this client (HTTP 200)"; else echo "FAIL worker /sub (HTTP ${code}): subscription not served"; fi
  fi
  u=$(tunnel_url)
  if [ -n "${u}" ]; then
    code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "${u}/" 2>/dev/null || echo 000)
    if vpn_healthy_code "${code}"; then
      echo "PASS VPN inbound via tunnel (HTTP ${code}; 404 is healthy)"
    else
      echo "FAIL VPN inbound via tunnel (HTTP ${code})"
    fi
  fi
  u=$(panel_tunnel_url)
  if panel_tunnel_disabled; then
    echo "SKIP panel via tunnel (panel-off)"
  elif [ -n "${u}" ]; then
    code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "${u}${PANEL_BASE_PATH}login" 2>/dev/null || echo 000)
    if [ "${code}" = "200" ]; then echo "PASS panel login page via tunnel (HTTP 200)"; else echo "FAIL panel via tunnel (HTTP ${code})"; fi
  fi
  # Last sync run: when it ran, and whether it failed.
  local lr_le lr le now age
  if lr_le=$(sync_state_info); then
    lr="${lr_le%%|*}"; le="${lr_le#*|}"
    now=$(date +%s)
    if [ -n "${le}" ]; then
      echo "FAIL last sync error: ${le}"
    elif [ -n "${lr}" ]; then
      age=$((now - lr))
      if [ "${age}" -gt 600 ]; then echo "FAIL last sync stale: ${age}s ago (timer/sync stuck?)"; else echo "PASS last sync ${age}s ago"; fi
    else
      echo "SKIP last sync state (no run recorded yet)"
    fi
  else
    echo "SKIP last sync state (no sync has run yet)"
  fi
  echo "------------------"
}

cmd_install() {
  need_root install
  if [ -f "${STATE}" ]; then load_state; fi
  # Always, not only for an old state file: an existing DB wins over
  # state and defaults. A deliberately disabled panel tunnel is also
  # remembered before units are rewritten.
  load_db_ports || true
  local panel_was_off=0
  if [ -f "${PANEL_TUN_UNIT}" ] && panel_tunnel_disabled; then panel_was_off=1; fi
  preflight
  mkdir -p "${DIR}" "${BIN}"
  # A re-install must never be the moment the old DB/state is lost.
  # No-op when fresh; an existing install whose snapshot fails stops.
  backup_before_change || die "pre-change backup failed; nothing was changed"
  download_binaries
  gen_state
  # Persist the (possibly re-resolved) ports so re-runs and sui_setup.py
  # use the same ones instead of falling back to the defaults.
  set_state PANEL_PORT "${PANEL_PORT}"
  set_state SUB_PORT "${SUB_PORT}"
  set_state IN_PORT "${IN_PORT}"
  ensure_base_path
  # ship runtime scripts next to state (sync.py / sui_setup.py read state.env beside them)
  ship_runtime_scripts \
    || die "bundle scripts not found next to install.sh"
  install_global_command \
    || echo "warning: could not install the global sui-vpn command (use bash install.sh from this directory)"
  init_panel_db
  write_units
  : >> "${TLOG}"
  : >> "${PTLOG}"
  # A stray process on the panel port would make the panel crash-loop
  # instead of starting; stop here with the fix instead of looping.
  local sq
  if sq=$(panel_port_squatter); then
    die "panel port ${PANEL_PORT} is held by another process: ${sq}. Kill it first (sudo fuser -k ${PANEL_PORT}/tcp), then re-run install."
  fi
  # restart (not just enable --now) so a changed webPath takes effect on re-run
  systemctl enable sui-panel >/dev/null 2>&1 || true
  systemctl restart sui-panel >/dev/null 2>&1 || die "failed to start sui-panel"
  wait_panel || die "panel did not come up on 127.0.0.1:${PANEL_PORT}${PANEL_BASE_PATH} (journalctl -u sui-panel)"
  python3 "${DIR}/sui_setup.py" || die "inbound/client setup failed"
  local old_vpn_url old_panel_url
  old_vpn_url=$(tunnel_url || true)
  ensure_tunnel_service sui-tunnel "${IN_PORT}" VPN
  echo "waiting for tunnel URL (up to 45s)..."
  if [ "${ENSURE_TUNNEL_STARTED:-0}" = "1" ]; then
    wait_url "${old_vpn_url}" || echo "new URL not ready yet; check again with: sudo bash install.sh show"
  elif [ -z "${old_vpn_url}" ]; then
    wait_url || echo "URL not ready yet; check again with: sudo bash install.sh show"
  fi
  if [ "${panel_was_off}" = "1" ]; then
    echo "panel tunnel was off (panel-off); leaving it off"
  else
    old_panel_url=$(panel_tunnel_url || true)
    ensure_tunnel_service sui-panel-tunnel "${PANEL_PORT}" panel
    echo "waiting for panel tunnel URL (up to 45s)..."
    if [ "${ENSURE_TUNNEL_STARTED:-0}" = "1" ]; then
      wait_panel_url "${old_panel_url}" || echo "new panel URL not ready yet; check again with: sudo bash install.sh show"
    elif [ -z "${old_panel_url}" ]; then
      wait_panel_url || echo "Panel URL not ready yet; check again with: sudo bash install.sh show"
    fi
  fi
  if deploy_worker; then
    load_state
  else
    worker_fallback_steps
  fi
  systemctl enable --now sui-sync.timer >/dev/null 2>&1 || true
  systemctl enable --now sui-sync.path >/dev/null 2>&1 || true
  systemctl enable --now sui-watchdog.timer >/dev/null 2>&1 || true
  # Update policy: a re-run checks the existing binaries too (a fresh
  # install just fetched the newest, so this is a no-op check).
  check_and_update_binaries
  python3 "${DIR}/sync.py" || echo "first sync failed (see above); timer will retry every 60s"
  # run_checks reports a public-tunnel FAIL but install does not die here:
  # quick-tunnel propagation/provider outages are transient, the install
  # is already complete and idempotent, and the watchdog owns recovery.
  load_state
  run_checks
  print_save_block
}

print_save_block() {
  # The end-of-install summary. The fixed panel address is FIRST — it
  # is the address the user actually opens every day, and the rotating
  # direct tunnel URL below it must not be mistaken for it.
  local pu
  pu=$(panel_tunnel_url)
  echo ""
  echo "================= SAVE THESE (shown once) ================="
  if [ -n "${WORKER_URL:-}" ]; then
    echo "Panel (fixed): ${WORKER_URL}${PANEL_BASE_PATH:-/app/}"
  else
    echo "Panel (fixed): worker not deployed yet; get it with: sudo bash install.sh show"
  fi
  echo "Server code: $(server_code)"
  echo "filtersui version: ${FILTERSUI_VERSION}"
  if [ -n "${pu}" ]; then
    echo "Panel (internet, secret path): ${pu}${PANEL_BASE_PATH}"
  else
    echo "Panel (internet): URL not ready yet; get it with: sudo bash install.sh show"
  fi
  echo "Panel (via SSH forward, see README): http://127.0.0.1:${PANEL_PORT}${PANEL_BASE_PATH}"
  echo "Panel username: ${PANEL_USER}"
  echo "Panel password: ${PANEL_PASS}"
  echo "Panel internet access on/off: sudo bash install.sh panel-on | panel-off"
  if [ -n "${WORKER_URL:-}" ]; then
    if [ -n "${SUB_SECRET:-}" ]; then
      echo "Your subscription URL: ${WORKER_URL}/sub/${SUB_SECRET}/${CLIENT_UUID}"
    else
      echo "Your subscription URL: ${WORKER_URL}/sub/${CLIENT_UUID}"
    fi
  fi
  echo "State file (mode 600): ${STATE}"
  echo "==========================================================="
  echo "done. Details anytime: sudo bash install.sh show"
}

cmd_show() {
  load_state
  local u host pu
  u=$(tunnel_url)
  pu=$(panel_tunnel_url)
  if [ -n "${WORKER_URL:-}" ]; then
    echo "Panel (fixed): ${WORKER_URL}${PANEL_BASE_PATH:-/app/}"
  else
    echo "Panel (fixed): worker not deployed yet (see README fallback)"
  fi
  echo "Server code: $(server_code)"
  if [ -n "${pu}" ]; then
    echo "Panel (internet): ${pu}${PANEL_BASE_PATH:-/app/}"
  else
    echo "Panel (internet): not available (panel tunnel off or URL not ready; sudo bash install.sh panel-on)"
  fi
  echo "Panel (SSH forward): http://127.0.0.1:${PANEL_PORT}${PANEL_BASE_PATH:-/app/}"
  echo "Panel username: ${PANEL_USER}"
  echo "Panel password: ${PANEL_PASS}"
  echo "Tunnel URL: ${u:-not found yet}"
  if [ -n "${u}" ]; then
    host="${u#https://}"
    echo "Direct link (current tunnel):"
    echo "vless://${CLIENT_UUID}@${host}:443?encryption=none&security=tls&sni=${host}&type=ws&path=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=''))" "${WS_PATH}")&host=${host}&fp=chrome#${CLIENT_NAME}"
  fi
  if [ -n "${WORKER_URL:-}" ]; then
    if [ -n "${SUB_SECRET:-}" ]; then
      echo "Subscription (fixed, auto-updates): ${WORKER_URL}/sub/${SUB_SECRET}/${CLIENT_UUID}"
    else
      echo "Subscription (fixed, auto-updates): ${WORKER_URL}/sub/${CLIENT_UUID}"
    fi
  else
    echo "Subscription: worker not deployed yet (see README fallback)"
  fi
  print_banner_compact
}

cmd_status() {
  load_state
  echo "sui-panel:  $(systemctl is-active sui-panel 2>/dev/null || echo unknown)"
  echo "sui-tunnel: $(systemctl is-active sui-tunnel 2>/dev/null || echo unknown)"
  echo "sui-panel-tunnel: $(systemctl is-active sui-panel-tunnel 2>/dev/null || echo unknown)"
  echo "sui-sync.timer: $(systemctl is-active sui-sync.timer 2>/dev/null || echo unknown)"
  echo "sui-watchdog.timer: $(systemctl is-active sui-watchdog.timer 2>/dev/null || echo unknown)"
  [ -f "${DIR}/alerts.py" ] && python3 "${DIR}/alerts.py" status || echo "alerts: not configured"
  local u pu
  u=$(tunnel_url)
  pu=$(panel_tunnel_url)
  echo "tunnel URL: ${u:-not found yet}"
  if [ -n "${pu}" ]; then
    echo "panel URL: ${pu}${PANEL_BASE_PATH:-/app/}"
  else
    echo "panel URL: not found yet"
  fi
  echo "----- last tunnel log lines -----"
  tail -15 "${TLOG}" 2>/dev/null || echo "(no log yet)"
  echo "----- last panel tunnel log lines -----"
  tail -15 "${PTLOG}" 2>/dev/null || echo "(no log yet)"
  echo "----- last sync -----"
  systemctl status sui-sync.service --no-pager -n 5 2>/dev/null | tail -5 || true
  run_checks
  print_banner_compact
}

cmd_panel_on() {
  need_root panel-on
  load_state
  # Reconcile first (DB ports/bindings -> units), then the stale-origin
  # ensure: a tunnel left running on an old port is restarted, a
  # stopped one is started, a correct one keeps its hostname.
  reconcile_existing_install
  check_and_update_binaries
  local old_panel_url pu
  old_panel_url=$(panel_tunnel_url || true)
  ensure_tunnel_service sui-panel-tunnel "${PANEL_PORT}" panel
  echo "waiting for panel tunnel URL (up to 45s)..."
  if [ "${ENSURE_TUNNEL_STARTED:-0}" = "1" ]; then
    wait_panel_url "${old_panel_url}" || true
  elif [ -z "${old_panel_url}" ]; then
    wait_panel_url || true
  fi
  pu=$(panel_tunnel_url)
  if [ -n "${pu}" ]; then
    echo "Panel (internet): ${pu}${PANEL_BASE_PATH:-/app/}"
  else
    echo "Panel tunnel started but URL not ready yet; check: sudo bash install.sh show"
  fi
}

cmd_panel_off() {
  need_root panel-off
  systemctl disable --now sui-panel-tunnel >/dev/null 2>&1 \
    || die "could not disable sui-panel-tunnel; panel internet access may still be ON (journalctl -u sui-panel-tunnel)"
  if systemctl is-active --quiet sui-panel-tunnel; then
    die "sui-panel-tunnel is still active; panel internet access is still ON (journalctl -u sui-panel-tunnel)"
  fi
  echo "panel internet access is OFF (panel still reachable via SSH forward)."
  echo "Turn it back on with: sudo bash install.sh panel-on"
}

sui_version_of() {
  # sui_version_of TEXT — print the first X.Y.Z (or X.Y) version number
  # in the text, or nothing. `sui -v` and GitHub tags print it in
  # different shapes ("s-ui 1.6.8", "v1.6.8"), so normalise here.
  printf '%s' "$1" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1
}

sui_version_major() {
  # sui_version_major X.Y.Z — print the major version number.
  printf '%s' "${1%%.*}"
}

latest_sui_version() {
  # latest_sui_version — print the latest s-ui release version from
  # GitHub (e.g. 1.7.0), or nothing when the API cannot be reached.
  curl -fsSL --max-time 15 "https://api.github.com/repos/alireza0/s-ui/releases/latest" 2>/dev/null \
    | python3 -c "import sys,json;print(json.load(sys.stdin).get('tag_name','').lstrip('v'))" 2>/dev/null \
    | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1
}

version_gt() {
  # version_gt A B — true only when dotted-numeric A is newer than B,
  # so an installed-newer binary is never "updated" backwards.
  python3 -c '
import sys
def parts(v):
    out = [int(x) for x in v.split(".") if x.isdigit()]
    return out + [0] * (3 - len(out))
sys.exit(0 if parts(sys.argv[1]) > parts(sys.argv[2]) else 1)
' "$1" "$2" 2>/dev/null
}

replace_binary() {
  # replace_binary SRC DST — never cp over a running executable: Linux
  # refuses that with ETXTBSY, which would leave the bad binary in
  # place while rollback claimed success. Stage beside it and rename.
  local tmp="${2}.replace.$$"
  cp "$1" "${tmp}" && chmod +x "${tmp}" && mv -f "${tmp}" "$2"
}

confirm_sui_update() {
  # confirm_sui_update OLD NEW MODE — a major jump, or an installed
  # version that cannot be read (so a jump cannot be ruled out), needs
  # a yes. An incidental check with no terminal skips it instead of
  # consuming a script's stdin; explicit update-sui may be piped a yes.
  local old="$1" new="$2" mode="$3" ans
  if [ -n "${old}" ] && [ -n "${new}" ] \
     && [ "$(sui_version_major "${new}")" = "$(sui_version_major "${old}")" ]; then
    return 0
  fi
  echo "WARNING: this is a major-version jump (${old:-unknown} -> ${new:-unknown})."
  echo "A new major version can reset the panel database on first start."
  if [ "${mode}" = "best-effort" ] && [ ! -t 0 ]; then
    echo "no terminal to confirm on; skipping the s-ui update (run update-sui to decide)"
    return 1
  fi
  read -r -p "Update to ${new} anyway? [y/N] " ans || ans=""
  case "${ans}" in y|Y) return 0 ;; *) return 1 ;; esac
}

tunnel_answers() {
  # tunnel_answers URL KIND — the restarted tunnel must answer like its
  # origin, not merely print a hostname: the VPN inbound root proves
  # itself with 400/404/405, the hidden panel root with 404. Bounded
  # retries, because a new quick-tunnel hostname can precede its edge.
  local i code
  for i in $(seq 1 15); do
    code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "${1}/" 2>/dev/null || echo 000)
    if [ "$2" = "vpn" ]; then vpn_healthy_code "${code}" && return 0
    elif [ "${code}" = "404" ]; then return 0; fi
    sleep 2
  done
  return 1
}

update_cloudflared_binary() {
  # Verified cloudflared update with rollback. Returns 1 on any failure
  # with the working binary in place; the caller decides whether that
  # is fatal (explicit update-sui) or a warning (every other change).
  # Only tunnels that were running are restarted, so panel-off and a
  # deliberately stopped tunnel stay down. No state, secret, Worker or
  # KV name is touched; a rotated tunnel hostname is synced to KV.
  [ -x "${BIN}/cloudflared" ] || return 0
  local old_ver info target sha backup
  local vpn_was=0 panel_was=0 old_vpn="" old_panel="" healthy=1
  old_ver=$(sui_version_of "$("${BIN}/cloudflared" --version 2>/dev/null | head -1)")
  info=$(cloudflared_release_info "${CFD_VERSION_REQ:-}") || info=""
  if [ -z "${info}" ]; then
    echo "cloudflared update check unavailable (GitHub or its checksum); keeping ${old_ver:-the current binary}" >&2
    return 1
  fi
  target="${info%%$'\t'*}"; sha="${info##*$'\t'}"
  if [ "${old_ver}" = "${target}" ]; then
    echo "cloudflared is already at version ${target}; no binary update."
    return 0
  fi
  if [ -z "${CFD_VERSION_REQ:-}" ] && [ -n "${old_ver}" ] \
     && ! version_gt "${target}" "${old_ver}"; then
    echo "cloudflared ${old_ver} is newer than the latest release (${target}); no binary update."
    return 0
  fi
  download_cloudflared "${target}" "${sha}" || return 1
  backup="${BIN}/cloudflared.bak-$(date +%Y%m%d-%H%M%S)-$$"
  cp "${BIN}/cloudflared" "${backup}" \
    || { rm -f "${BIN}/cloudflared.new"; echo "could not back up cloudflared; update skipped" >&2; return 1; }
  systemctl is-active --quiet sui-tunnel && vpn_was=1
  systemctl is-active --quiet sui-panel-tunnel && panel_was=1
  old_vpn=$(tunnel_url || true); old_panel=$(panel_tunnel_url || true)
  mv "${BIN}/cloudflared.new" "${BIN}/cloudflared"
  echo "cloudflared ${old_ver:-unknown} -> ${target} (backup: ${backup})"
  if [ "${vpn_was}" = "1" ]; then
    systemctl restart sui-tunnel >/dev/null 2>&1 || healthy=0
    if [ "${healthy}" = "1" ]; then
      { wait_url "${old_vpn}" && tunnel_answers "$(_url_from_log "${TLOG}" log-only)" vpn; } || healthy=0
    fi
  fi
  if [ "${healthy}" = "1" ] && [ "${panel_was}" = "1" ]; then
    systemctl restart sui-panel-tunnel >/dev/null 2>&1 || healthy=0
    if [ "${healthy}" = "1" ]; then
      { wait_panel_url "${old_panel}" && tunnel_answers "$(_url_from_log "${PTLOG}" log-only)" panel; } || healthy=0
    fi
  fi
  if [ "${healthy}" != "1" ]; then
    echo "ERROR: a tunnel did not come up healthy on cloudflared ${target}; rolling back" >&2
    replace_binary "${backup}" "${BIN}/cloudflared" || echo "ERROR: cloudflared rollback could not restore ${backup}" >&2
    old_vpn=$(tunnel_url || true); old_panel=$(panel_tunnel_url || true)
    if [ "${vpn_was}" = "1" ]; then
      systemctl restart sui-tunnel >/dev/null 2>&1 || true
      wait_url "${old_vpn}" || echo "warning: VPN tunnel URL not ready yet after rollback"
    fi
    if [ "${panel_was}" = "1" ]; then
      systemctl restart sui-panel-tunnel >/dev/null 2>&1 || true
      wait_panel_url "${old_panel}" || echo "warning: panel tunnel URL not ready yet after rollback"
    fi
    [ -f "${DIR}/sync.py" ] && { python3 "${DIR}/sync.py" || echo "sync failed; the sync timer will retry"; }
    return 1
  fi
  if [ "${vpn_was}" = "1" ] || [ "${panel_was}" = "1" ]; then
    [ -f "${DIR}/sync.py" ] && { python3 "${DIR}/sync.py" || echo "sync failed; the sync timer will retry"; }
    echo "tunnels restarted on the new cloudflared and synced; clients pick the new tunnel hostname up on their next subscription update."
  fi
  return 0
}

check_and_update_binaries() {
  # The repository update policy, in code (docs/LEAKS_AND_UPDATES.md):
  # every maintenance change checks s-ui and cloudflared and updates
  # them when it is safe. Best effort by design — a failed check, a
  # failed download or a rolled-back binary warns and the command the
  # operator asked for continues with what was working. The s-ui half
  # runs in a subshell because its strict path dies on failure.
  echo "checking s-ui and cloudflared for updates..."
  # Reconcile DB ports/units first, in the same subshell: deploy-worker,
  # sync-now and the alerts commands do not, and updating against stale
  # state ports could health-check the wrong port (rolling a good
  # binary back) or restart a correct tunnel on every check.
  ( reconcile_existing_install; update_sui_binary best-effort ) \
    || echo "warning: s-ui update skipped or rolled back; the working install is unchanged"
  update_cloudflared_binary \
    || echo "warning: cloudflared update skipped or rolled back; the working install is unchanged"
  return 0
}

update_sui_binary() {
  local mode="${1:-strict}" old_ver new_ver target backup ans sq
  [ -x "${BIN}/sui" ] || return 0
  # A stray process on the panel port would make the panel crash-loop
  # on restart; refuse before downloading anything, with the fix.
  if sq=$(panel_port_squatter); then
    die "panel port ${PANEL_PORT} is held by another process: ${sq}. Kill it first (sudo fuser -k ${PANEL_PORT}/tcp), then re-run update-sui."
  fi
  old_ver=$(sui_version_of "$("${BIN}/sui" -v 2>/dev/null | head -1)")
  echo "current: ${old_ver:-unknown}"
  # Never re-install the same version: check first, download nothing,
  # restart nothing when already up to date.
  if [ -n "${SUI_VERSION:-}" ]; then
    printf '%s' "${SUI_VERSION}" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
      || die "SUI_VERSION=${SUI_VERSION} is not a version like 1.6.8"
    target="${SUI_VERSION}"
    if [ "${old_ver}" = "${target}" ]; then
      echo "s-ui is already at version ${target} (pinned); no binary update."
      ensure_reconciled_tunnels
      return 0
    fi
  else
    target=$(latest_sui_version)
    if [ -z "${target}" ] && [ "${mode}" = "best-effort" ]; then
      # An incidental check must not download a whole release just to
      # learn its version; explicit update-sui still does.
      echo "s-ui update check unavailable; keeping ${old_ver:-the current binary}" >&2
      return 1
    fi
    if [ -n "${target}" ] && [ "${old_ver}" = "${target}" ]; then
      echo "s-ui is already the latest version (${target}); no binary update."
      ensure_reconciled_tunnels
      return 0
    fi
    if [ -n "${target}" ] && [ -n "${old_ver}" ] && ! version_gt "${target}" "${old_ver}"; then
      echo "s-ui ${old_ver} is newer than the latest release (${target}); no binary update."
      ensure_reconciled_tunnels
      return 0
    fi
    [ -n "${target}" ] && echo "latest: ${target}"
  fi
  # Confirm a known major jump before the snapshot and download, or
  # every manual sync would re-download a release nobody approved.
  if [ -z "${SUI_VERSION:-}" ] && [ -n "${target}" ]; then
    confirm_sui_update "${old_ver}" "${target}" "${mode}" \
      || { echo "aborted; current binary untouched"; return 0; }
  fi
  # The DB + state are snapshotted before the binary is touched, so a
  # bad new version can never take the clients and secrets with it.
  backup_before_change || die "pre-change backup failed; update aborted, current binary untouched"
  echo "fetching s-ui ${target:+${target} }from GitHub..."
  download_sui "${target}" || die "update failed; current binary untouched"
  new_ver=$(sui_version_of "$("${BIN}/sui.new" -v 2>/dev/null | head -1)")
  if [ -n "${new_ver}" ] && [ "${new_ver}" = "${old_ver}" ]; then
    rm -f "${BIN}/sui.new"
    echo "downloaded s-ui ${new_ver} is the same as installed; no binary update."
    ensure_reconciled_tunnels
    return 0
  fi
  if [ -n "${target}" ] && [ "${new_ver}" != "${target}" ]; then
    rm -f "${BIN}/sui.new"
    die "downloaded s-ui reports ${new_ver:-no version}, expected ${target}; current binary untouched"
  fi
  # Only an explicit update whose target was unknown until the download
  # still needs the question here.
  if [ -z "${SUI_VERSION:-}" ] && [ -z "${target}" ]; then
    confirm_sui_update "${old_ver}" "${new_ver}" "${mode}" \
      || { rm -f "${BIN}/sui.new"; echo "aborted; current binary untouched"; return 0; }
  fi
  backup="${BIN}/sui.bak-$(date +%Y%m%d-%H%M%S)-$$"
  if [ -x "${BIN}/sui" ]; then
    cp "${BIN}/sui" "${backup}" \
      || die "could not back up the current s-ui binary; update aborted, current binary untouched"
    echo "backup of old binary: ${backup}"
  fi
  mv "${BIN}/sui.new" "${BIN}/sui"
  echo "new: $("${BIN}/sui" -v 2>/dev/null | head -1)"
  # Health-check the panel itself, not just systemd: a binary that runs
  # -v but never serves (bad migration, changed path) is rolled back to
  # the backup binary instead of leaving a dead panel behind.
  if ! systemctl restart sui-panel >/dev/null 2>&1 || ! wait_panel; then
    echo "ERROR: panel did not come up on the new s-ui; rolling back" >&2
    if [ -x "${backup}" ]; then
      replace_binary "${backup}" "${BIN}/sui" \
        || die "panel did not come up and rollback could not restore ${backup}; restore it manually"
      systemctl restart sui-panel >/dev/null 2>&1 || true
      die "rolled back to the previous s-ui (${backup}); DB/state snapshot is in ${DIR}/backups/ if the new version touched the DB. Check: sudo bash install.sh status"
    fi
    die "panel did not come up and no backup binary exists; DB/state snapshot is in ${DIR}/backups/"
  fi
  ensure_reconciled_tunnels
  echo "panel restarted on the new s-ui. If anything misbehaves, restore the backup:"
  echo "  sudo systemctl stop sui-panel && sudo cp ${backup} ${BIN}/sui && sudo systemctl start sui-panel"
  echo "or pin a known version and re-run: SUI_VERSION=1.6.8 sudo bash install.sh update-sui"
  echo "then check: sudo bash install.sh status"
}

cmd_update_sui() {
  # The name is kept for compatibility; it checks cloudflared too.
  # Explicit, so a failure is loud — with the working binaries kept.
  need_root update-sui
  load_state
  reconcile_existing_install
  update_sui_binary strict
  update_cloudflared_binary \
    || die "cloudflared update failed; the working binary was kept or restored. Check: sudo bash install.sh status"
}

cmd_deploy_worker() {
  need_root deploy-worker
  load_state
  check_and_update_binaries
  # Ship the current runtime scripts first, so a redeploy after a repo
  # update uploads the new worker.js (and sync/alerts match it), not
  # whatever was left in the install dir.
  ship_runtime_scripts || die "bundle scripts not found next to install.sh"
  deploy_worker || die "worker deploy failed"
  load_state
  echo "worker redeployed: ${WORKER_URL:-}"
  echo "then sync panel routing + clients: sudo bash install.sh sync-now"
}

cmd_sync_now() {
  need_root sync-now
  load_state
  # A manual sync is a maintenance change; the 60s timer calls sync.py
  # directly and never upgrades a server unattended. --dry-run is
  # read-only and checks nothing.
  # Validate before any update: a typo must not restart tunnels and
  # only then fail in argparse.
  local a dry=0 skip=0
  for a in "$@"; do
    if [ "${skip}" = "1" ]; then skip=0; continue; fi
    case "${a}" in
      --dry-run) dry=1 ;;
      --force) : ;;
      --hostname) skip=1 ;;
      --hostname=*) : ;;
      *) die "unknown sync-now option: ${a} (use --dry-run, --force or --hostname HOST)" ;;
    esac
  done
  [ "${skip}" = "0" ] || die "--hostname needs a value"
  [ "${dry}" = "1" ] || check_and_update_binaries
  python3 "${DIR}/sync.py" "$@"
}

cmd_alerts_setup() {
  need_root alerts-setup
  load_state
  check_and_update_binaries
  ship_runtime_scripts || die "bundle scripts not found next to install.sh"
  python3 "${DIR}/alerts.py" setup || return 1
  deploy_worker || die "worker deploy failed; server alerts are saved, external monitor is not active yet"
  python3 "${DIR}/sync.py" --force || echo "sync failed; the sync timer will retry"
  echo "run a test next: sudo filtersui alerts-test"
}

cmd_alerts_test() {
  need_root alerts-test
  load_state
  python3 "${DIR}/alerts.py" test
}

cmd_alerts_status() {
  need_root alerts-status
  load_state
  python3 "${DIR}/alerts.py" status
}

cmd_alerts_off() {
  need_root alerts-off
  load_state
  check_and_update_binaries
  python3 "${DIR}/alerts.py" off
  # Redeploy removes alert bindings and the cron trigger when Cloudflare
  # is configured; server alerts are already off either way.
  if [ -n "${CF_API_TOKEN:-}" ] && [ -n "${CF_ACCOUNT_ID:-}" ]; then
    deploy_worker || echo "warning: server alerts off, but Worker cron removal failed; re-run deploy-worker"
  fi
}

# tar_bar_args TOTAL — set the global array TAR_BAR to the GNU tar
# --checkpoint args that draw a progress bar, or leave it empty when
# the bar is unavailable (not a terminal, no tar-progress.sh, non-GNU
# tar, or no total). The caller exports TOTAL_BYTES / PROGRESS_LABEL
# for tar's environment and prints a newline when tar finishes, since
# the bar rewrites one line with \r. ~50 bar updates per run.
tar_bar_args() {
  TAR_BAR=()
  local total="$1" interval
  [ -t 1 ] || return 1
  [ -x "${DIR}/tar-progress.sh" ] || return 1
  [ "${total}" -gt 0 ] 2>/dev/null || return 1
  tar --version 2>/dev/null | grep -q 'GNU tar' || return 1
  interval=$(( total / 512000 + 1 ))
  TAR_BAR=(--checkpoint="${interval}" --checkpoint-action="exec=${DIR}/tar-progress.sh")
}

cmd_backup() {
  need_root backup
  load_state
  local stamp dest size host total
  stamp=$(date +%Y%m%d-%H%M)
  dest="${TARGET_HOME}/sui-vpn-backup-${stamp}.tar.gz"
  # state.env (panel password, CF token, client UUIDs) + the s-ui DB are
  # the only copies of the secrets: without them a dead VPS means new
  # UUIDs and new subscription links for every client. Keep this file
  # OFF the server (it contains secrets — treat it like a password).
  total=$(du -sb "${TARGET_HOME}/sui-vpn" 2>/dev/null | cut -f1)
  tar_bar_args "${total:-0}" "backup"
  if [ "${#TAR_BAR[@]}" -gt 0 ]; then
    # -czf (not czf): with long options before it, tar only accepts
    # the dashed form as the operation.
    TOTAL_BYTES="${total}" PROGRESS_LABEL="backup" tar "${TAR_BAR[@]}" -czf "${dest}" -C "${TARGET_HOME}" sui-vpn 2>/dev/null \
      || die "backup failed"
    echo ""
  else
    tar czf "${dest}" -C "${TARGET_HOME}" sui-vpn 2>/dev/null \
      || die "backup failed"
  fi
  chmod 600 "${dest}"
  size=$(du -h "${dest}" 2>/dev/null | cut -f1)
  echo "backup written: ${dest} (${size}, mode 600)"
  host=$(hostname -I 2>/dev/null | awk '{print $1}')
  if [ -n "${host}" ]; then
    echo "download: scp ${SUDO_USER:-root}@${host}:${dest} ."
  else
    echo "download it with SFTP (Termius) from ${TARGET_HOME}."
  fi
  echo "copy it OFF this server now; it contains all secrets."
}

list_backups() {
  # list_backups — print the backups on this server, newest first:
  # the auto pre-change snapshots in ~/sui-vpn/backups/ and the
  # manual backups in the home directory. Nothing when there are none.
  ls -t "${DIR}/backups"/pre-change-*.tar.gz "${TARGET_HOME}"/sui-vpn-backup-*.tar.gz 2>/dev/null || true
}

backup_kind() {
  # backup_kind PATH — "auto" for a pre-change snapshot, "manual" else.
  case "$1" in "${DIR}/backups/"*) echo "auto" ;; *) echo "manual" ;; esac
}

backup_date() {
  # backup_date PATH — the backup's mtime as "YYYY-MM-DD HH:MM".
  date -d "@$(stat -c %Y "$1" 2>/dev/null || echo 0)" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown"
}

backup_layout() {
  # backup_layout FILE — print "manual" or "auto", or fail. Two real
  # layouts exist: a manual backup is the whole tree (sui-vpn/...),
  # an auto pre-change snapshot is tar -C DIR (state.env, db/... with
  # no prefix) — restore used to list the auto ones and then reject
  # them. Every member is checked BEFORE extraction: no absolute or
  # .. paths, no symlink/hardlink/device/fifo members, nothing outside
  # sui-vpn/ in a manual backup, no mixed layouts.
  python3 - "$1" <<'PYEOF'
import sys, tarfile
try:
    members = tarfile.open(sys.argv[1], "r:gz").getmembers()
except Exception:
    print("not a readable .tar.gz backup", file=sys.stderr); raise SystemExit(1)
names = []
for m in members:
    name = m.name
    while name.startswith("./"):
        name = name[2:]
    if name in ("", "."):
        continue
    if m.name.startswith("/") or name.startswith("/"):
        print(f"unsafe backup member (absolute): {m.name!r}", file=sys.stderr); raise SystemExit(1)
    if not (m.isfile() or m.isdir()):
        print(f"unsafe backup member (link/device): {m.name!r}", file=sys.stderr); raise SystemExit(1)
    if any(part in ("", "..") for part in name.rstrip("/").split("/")):
        print(f"unsafe backup member (path): {m.name!r}", file=sys.stderr); raise SystemExit(1)
    names.append(name.rstrip("/"))
manual, auto = "sui-vpn/state.env" in names, "state.env" in names
if manual == auto:
    print("no state.env in exactly one known layout", file=sys.stderr); raise SystemExit(1)
if manual and any(n != "sui-vpn" and not n.startswith("sui-vpn/") for n in names):
    print("backup member outside sui-vpn/", file=sys.stderr); raise SystemExit(1)
if auto and any(n == "sui-vpn" or n.startswith("sui-vpn/") for n in names):
    print("mixed backup layouts", file=sys.stderr); raise SystemExit(1)
print("manual" if manual else "auto")
PYEOF
}

validate_backup_db() {
  # Prove a backup DB readable and its stored ports parseable before the
  # current install is stopped or replaced. A backup without a DB is
  # accepted only with no existing panel; a corrupt DB stops here.
  # $2 is the layout from backup_layout (detected here when omitted).
  local file="$1" layout="${2:-}" member tmp status
  [ -n "${layout}" ] || layout=$(backup_layout "${file}") || die "not a safe sui-vpn backup; current install untouched"
  if [ "${layout}" = "manual" ]; then member="sui-vpn/db/s-ui.db"; else member="db/s-ui.db"; fi
  tmp=$(mktemp -d) || die "could not create a temporary directory"
  python3 - "${file}" "${member}" "${tmp}/s-ui.db" <<'PYEOF'
import sys, tarfile
tf = tarfile.open(sys.argv[1], "r:gz")
for m in tf.getmembers():
    name = m.name
    while name.startswith("./"):
        name = name[2:]
    if name.rstrip("/") == sys.argv[2] and m.isfile():
        data = tf.extractfile(m).read()
        with open(sys.argv[3], "wb") as f:
            f.write(data)
        raise SystemExit(0)
raise SystemExit(2)
PYEOF
  status=$?
  if [ "${status}" = "2" ]; then
    rm -rf "${tmp}"
    # State without its DB over a live panel would mix one install's
    # secret/names with another's clients and subURI. A fresh server
    # may still restore state alone; an existing DB requires its pair.
    if [ -f "${DIR}/db/s-ui.db" ]; then
      die "backup has no s-ui database, but this server has an existing panel; refusing to mix restored state with the current clients (current install untouched)"
    fi
    return 0
  fi
  if [ "${status}" != "0" ]; then
    rm -rf "${tmp}"
    die "backup database could not be extracted; current install untouched"
  fi
  (
    die() { echo "ERROR: $*" >&2; exit 3; }
    DBFILE="${tmp}/s-ui.db"
    DB_PORTS_VALIDATE_ONLY=1
    load_db_ports >/dev/null
  )
  status=$?
  rm -rf "${tmp}"
  [ "${status}" = "0" ] || die "backup database is corrupt or its ports are unparseable; current install untouched"
}

cmd_restore() {
  need_root restore
  local file="${1:-}"
  if [ -z "${file}" ]; then
    # No file given: list the backups on this server and pick by
    # number. A path still works for a backup copied in from outside.
    local files=() i f choice
    while IFS= read -r f; do files+=("${f}"); done < <(list_backups)
    if [ "${#files[@]}" -eq 0 ]; then
      echo "no backups found on this server."
      echo "usage: sudo bash install.sh restore <backup-file.tar.gz>"
      echo "copy a backup onto the server first (scp / SFTP), then give its path."
      return 0
    fi
    echo "Backups on this server:"
    for i in "${!files[@]}"; do
      f="${files[${i}]}"
      printf ' %2d) %-6s %s  %6s  %s\n' "$((i + 1))" "$(backup_kind "${f}")" "$(backup_date "${f}")" "$(du -h "${f}" 2>/dev/null | cut -f1)" "$(basename "${f}")"
    done
    printf 'pick a number (or type a path to a backup file, empty to cancel): '
    read -r choice || { echo ""; return 0; }
    [ -n "${choice}" ] || { echo "aborted"; return 0; }
    if [[ "${choice}" =~ ^[0-9]+$ ]] && [ "${choice}" -ge 1 ] && [ "${choice}" -le "${#files[@]}" ]; then
      file="${files[$((choice - 1))]}"
    elif [ -f "${choice}" ]; then
      file="${choice}"
    else
      die "no such backup: ${choice}"
    fi
  fi
  [ -f "${file}" ] || die "backup file not found: ${file}"
  file=$(readlink -f "${file}" 2>/dev/null || echo "${file}")
  local layout dest stopped=0
  layout=$(backup_layout "${file}") \
    || die "not a safe sui-vpn backup (see above); current install untouched"
  validate_backup_db "${file}" "${layout}"
  # Manual = whole tree over the home dir; auto = state/DB snapshot
  # over the install dir, keeping the binaries and scripts already here.
  if [ "${layout}" = "manual" ]; then dest="${TARGET_HOME}"; else dest="${DIR}"; fi
  if [ -d "${DIR}" ]; then
    echo "the ${layout} backup will be restored over current ${DIR}."
    read -r -p "Continue? [y/N] " ans
    case "${ans}" in y|Y) : ;; *) echo "aborted"; return 0 ;; esac
    systemctl stop sui-panel sui-tunnel sui-panel-tunnel sui-sync.timer sui-sync.path sui-watchdog.timer 2>/dev/null || true
    stopped=1
    # Snapshot what is here now (stopped, so the DB copy is consistent)
    # before overwriting it; no snapshot, no restore.
    if ! backup_before_change "${file}"; then
      systemctl restart sui-panel sui-tunnel 2>/dev/null || true
      die "pre-restore snapshot failed; restore aborted, services restarted"
    fi
  fi
  mkdir -p "${dest}"
  # No progress bar here on purpose: it would execute tar-progress.sh
  # from the very tree being overwritten. Members were vetted by
  # backup_layout; --no-same-owner/permissions keeps a foreign backup
  # from planting owners, setuid bits or world-readable secrets.
  if ! tar --no-same-owner --no-same-permissions -xzf "${file}" -C "${dest}"; then
    if [ "${stopped}" = "1" ]; then
      systemctl restart sui-panel sui-tunnel 2>/dev/null || true
      systemctl enable --now sui-sync.timer sui-sync.path sui-watchdog.timer >/dev/null 2>&1 || true
    fi
    die "restore failed while extracting; services restarted, pre-restore snapshot is in ${DIR}/backups/"
  fi
  chmod 600 "${STATE}" 2>/dev/null || true
  [ -f "${DIR}/alerts.json" ] && chmod 600 "${DIR}/alerts.json"
  # systemd units live outside the backup; on a fresh server run install
  # first (it keeps the restored state instead of generating a new one).
  if [ -f "${PANEL_UNIT}" ]; then
    load_state
    reconcile_existing_install
    systemctl daemon-reload
    systemctl restart sui-panel sui-tunnel 2>/dev/null || true
    panel_tunnel_disabled || systemctl restart sui-panel-tunnel 2>/dev/null || true
    systemctl enable --now sui-sync.timer >/dev/null 2>&1 || true
    systemctl enable --now sui-sync.path >/dev/null 2>&1 || true
    systemctl enable --now sui-watchdog.timer >/dev/null 2>&1 || true
    python3 "${DIR}/sync.py" || echo "sync will retry every 60s"
    # A backup can carry old binaries; check them like any change.
    check_and_update_binaries
    echo "restored ${DIR} from ${file}; services restarted."
    echo "check: sudo bash install.sh status"
  else
    echo "restored ${DIR} from ${file}, but no sui units are installed."
    echo "run: sudo bash install.sh install   (it keeps the restored state)"
  fi
}

cmd_uninstall() {
  need_root uninstall
  # Destructive: always ask first, in the menu and on the command line.
  echo "This removes the s-ui panel, tunnels, sync timer and ${DIR}."
  echo "The Cloudflare Worker + KV namespace are NOT deleted."
  read -r -p "Uninstall? [y/N] " ans
  case "${ans}" in y|Y) : ;; *) echo "aborted"; return 0 ;; esac
  if [ -f "${STATE}" ]; then . "${STATE}" 2>/dev/null || true; fi
  if [ -f "${DIR}/alerts.json" ] && [ -n "${CF_API_TOKEN:-}" ] && [ -n "${CF_ACCOUNT_ID:-}" ] && [ -n "${WORKER_NAME:-}" ]; then
    export CF_API_TOKEN
    cf_api PUT "/accounts/${CF_ACCOUNT_ID}/workers/scripts/${WORKER_NAME}/schedules" '[]' >/dev/null 2>&1 || true
  fi
  remove_global_command
  systemctl disable --now sui-watchdog.timer >/dev/null 2>&1 || true
  systemctl disable --now sui-sync.path >/dev/null 2>&1 || true
  systemctl disable --now sui-sync.timer >/dev/null 2>&1 || true
  systemctl disable --now sui-panel-tunnel >/dev/null 2>&1 || true
  systemctl disable --now sui-tunnel >/dev/null 2>&1 || true
  systemctl disable --now sui-panel >/dev/null 2>&1 || true
  rm -f "${PANEL_UNIT}" "${TUN_UNIT}" "${PANEL_TUN_UNIT}" "${SYNC_UNIT}" "${TIMER_UNIT}" "${PATH_UNIT}" "${WATCHDOG_UNIT}" "${WATCHDOG_TIMER_UNIT}"
  rm -f "${LOGROTATE_FILE}"
  systemctl daemon-reload
  rm -f "${PTLOG}"
  rm -rf "${DIR}"
  echo "removed sui units and ${DIR} only. Everything else untouched."
  echo "Note: the Cloudflare Worker + KV namespace were NOT deleted;"
  echo "remove them in the dashboard if wanted (see README: Uninstall)."
}

print_banner() {
  # Full banner: a filter funnel drawn with lines over the boxed
  # name + version. Shown at the top of the menu and in help.
  # The box is drawn to fit the version, so it stays aligned when
  # the version grows (v1.0.0 -> v10.2.3).
  local n i rule
  n=$((17 + ${#FILTERSUI_VERSION}))
  rule=""
  for ((i = 0; i < n; i++)); do rule+="─"; done
  echo "     _______________"
  echo "     \\             /"
  echo "      \\           /"
  echo "       \\         /"
  echo "        \\       /"
  echo "         \\     /"
  echo "          \\   /"
  echo "           | |"
  echo "           |_|"
  echo "┌${rule}┐"
  echo "│  ◈ filtersui  v${FILTERSUI_VERSION} │"
  echo "└${rule}┘"
}

print_banner_compact() {
  # One-line banner for show / status / SAVE.
  echo "◈ filtersui v${FILTERSUI_VERSION}"
}

cmd_version() {
  # Print the versions of everything on this server.
  print_banner_compact
  echo "s-ui: $("${BIN}/sui" -v 2>/dev/null | head -1 || echo "(not installed)")"
  echo "cloudflared: $("${BIN}/cloudflared" --version 2>/dev/null | head -1 || echo "(not installed)")"
}

cmd_doctor() {
  # Manual, read-only, offline diagnosis (doctor.py). Deliberately not
  # load_state and no binary update check: doctor parses only
  # the port keys itself, reports a missing install as a FAIL line
  # instead of dying, contacts nothing, and changes nothing. It is in
  # no timer and no traffic path. Exit: 0 pass, 2 warnings only, 1 fail.
  need_root doctor
  local script="${DIR}/doctor.py"
  [ -f "${script}" ] || script="${BUNDLE_DIR}/doctor.py"
  [ -f "${script}" ] \
    || die "doctor.py not found; re-run install or update-sui from a current bundle"
  SUI_DOCTOR_INSTALL_DIR="${DIR}" SUI_LOGROTATE_FILE="${LOGROTATE_FILE}" \
    python3 "${script}"
}

cmd_menu() {
  # Numbered menu — the default when run with no command, and the
  # `filtersui` entry point. Pick a number (no need to type the command
  # name); the menu comes back after each action until 0/q. A number
  # also works as a direct argument: `sudo filtersui 3` runs status.
  # stdin at EOF (a script, /dev/null) exits at once, so it never hangs.
  if [ "$(id -u)" -ne 0 ]; then
    echo "run as root: sudo filtersui"
    return 1
  fi
  local choice
  print_banner
  if [ -f "${STATE}" ]; then
    . "${STATE}" 2>/dev/null
    # The fixed panel address comes first, then the server code —
    # the same order as show and the SAVE block.
    if [ -n "${WORKER_URL:-}" ]; then
      echo "Panel (fixed): ${WORKER_URL}${PANEL_BASE_PATH:-/app/}"
    else
      echo "Panel (fixed): worker not deployed yet"
    fi
    echo "server code: ${SERVER_CODE:-$(server_code)}"
  else
    echo "not installed yet — pick 1 to install."
  fi
  while :; do
    echo ""
    echo " 1) install           Full install (panel + tunnels + worker + sync)"
    echo " 2) show              Panel address and subscription links"
    echo " 3) status            Service states and last sync"
    echo " 4) sync-now          Sync clients to the Worker now"
    echo " 5) deploy-worker     Re-upload worker.js to Cloudflare"
    echo " 6) change-subdomain  Change the workers.dev subdomain"
    echo " 7) update-sui        Update s-ui + cloudflared to the newest releases"
    echo " 8) panel-on          Allow panel access from the internet"
    echo " 9) panel-off         Panel only via SSH forward"
    echo "10) backup            Back up ~/sui-vpn"
    echo "11) restore           Restore from a backup"
    echo "12) uninstall         Remove the install (asks first)"
    echo "13) version           Show versions (filtersui, s-ui, cloudflared)"
    echo "14) alerts-setup      Telegram alerts (hidden prompts)"
    echo "15) alerts-test       Send alert tests"
    echo "16) alerts-status     Alert configuration status"
    echo "17) alerts-off        Turn alerts off"
    echo "18) doctor            Read-only local diagnosis (offline, changes nothing)"
    echo " 0) exit"
    printf 'choice: '
    read -r choice || { echo ""; return 0; }
    case "${choice}" in
      0|q|Q|quit|exit) return 0 ;;
      1|install) cmd_install ;;
      2|show) cmd_show ;;
      3|status) cmd_status ;;
      4|sync-now) cmd_sync_now ;;
      5|deploy-worker) cmd_deploy_worker ;;
      6|change-subdomain) cmd_change_subdomain ;;
      7|update-sui) cmd_update_sui ;;
      8|panel-on) cmd_panel_on ;;
      9|panel-off) cmd_panel_off ;;
      10|backup) cmd_backup ;;
      11|restore) cmd_restore ;;
      12|uninstall) cmd_uninstall ;;
      13|version) cmd_version ;;
      14|alerts-setup) cmd_alerts_setup ;;
      15|alerts-test) cmd_alerts_test ;;
      16|alerts-status) cmd_alerts_status ;;
      17|alerts-off) cmd_alerts_off ;;
      18|doctor) cmd_doctor || true ;;
      help) cmd_help ;;
      *) echo "invalid choice: '${choice}' — pick a number 0-18." ;;
    esac
  done
}

cmd_help() {
  print_banner
  cat <<'EOF'
usage: bash install.sh <command>
       (after install, from any directory: sudo filtersui [<command>])
       (or: sudo sui-vpn <command>)
       (no command opens the numbered menu; a number works too: filtersui 3)
  menu           numbered menu (default when no command is given)
  install        full install (panel + tunnels + worker + sync timer)
  show           panel URL, tunnel URL, fixed subscription URL
  status         service states + tunnel logs + last sync
  sync-now       sync clients to the Worker now [--dry-run to preview]
  deploy-worker  re-upload worker.js to Cloudflare
  change-subdomain [name]  replace the account's workers.dev subdomain
  update-sui     update s-ui + cloudflared (verified, with rollback)
  panel-on       allow panel access from the internet
  panel-off      panel reachable only via SSH forward
  backup         tarball of ~/sui-vpn (contains secrets)
  restore [file] restore ~/sui-vpn from a backup (lists on-server backups when no file is given)
  uninstall      remove the install (Worker + KV stay in Cloudflare)
  version        show versions (filtersui, s-ui, cloudflared)
  alerts-setup   optional Telegram alerts (hidden prompts)
  alerts-test    send alert tests
  alerts-status  alert configuration status (no secrets)
  alerts-off     turn alerts and the external cron off
  doctor         manual read-only local diagnosis: resources, ports, units,
                 neighbours (offline, changes nothing; exit 0/2/1)
  help           show this list
EOF
}

case "${1:-menu}" in
  menu) cmd_menu ;;
  1|install) cmd_install ;;
  2|show) cmd_show ;;
  3|status) cmd_status ;;
  4|sync-now) shift; cmd_sync_now "$@" ;;
  5|deploy-worker) cmd_deploy_worker ;;
  6|change-subdomain) shift; cmd_change_subdomain "$@" ;;
  7|update-sui) cmd_update_sui ;;
  8|panel-on) cmd_panel_on ;;
  9|panel-off) cmd_panel_off ;;
  10|backup) cmd_backup ;;
  11|restore) shift; cmd_restore "$@" ;;
  12|uninstall) cmd_uninstall ;;
  13|version) cmd_version ;;
  14|alerts-setup) cmd_alerts_setup ;;
  15|alerts-test) cmd_alerts_test ;;
  16|alerts-status) cmd_alerts_status ;;
  17|alerts-off) cmd_alerts_off ;;
  18|doctor) cmd_doctor ;;
  help) cmd_help ;;
  *) cmd_help >&2; exit 1 ;;
esac
