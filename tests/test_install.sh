#!/usr/bin/env bash
# Tests for install.sh — run from the repo root:  bash tests/test_install.sh
# Covers the behaviours added 2026-11-25: the real end-to-end health
# check (worker /sub, panel via tunnel, last sync state), the pre-change
# backup before update/reinstall, and the sui-sync.path unit.
# The functions are extracted from install.sh (the file's own dispatch
# at the bottom must never run in a test), with systemctl/curl stubbed.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { # check <label> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (missing: $3)"; fi
}
check_not() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 (unexpected: $3)"; fi
}

extract_fn() {
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" {
      print
      if ($0 ~ "\\}$") exit   # one-line function: tunnel_url() { ...; }
      on=1
      next
    }
    on { print }
    on && /^}$/ { exit }
  ' "${REPO}/install.sh"
}
FN_TMP="${TMP}/fns.sh"
: > "${FN_TMP}"
for fn in die http_code acquire_maintenance_lock release_maintenance_lock write_unit_file _upgrade_mark sync_or_defer external_paths_list valid_port_value validate_ports set_state fix_db_bindings wait_panel backup_layout load_db_ports runtime_files_list atomic_copy cf_curl ship_runtime_scripts unit_file_state \
          panel_tunnel_disabled running_tunnel_origin ensure_tunnel_service \
          reconcile_existing_install sync_state_info panel_port_squatter run_checks backup_before_change runtime_scripts_current write_logrotate write_units \
          _url_from_log tunnel_url panel_tunnel_url wait_url wait_panel_url ensure_reconciled_tunnels vpn_healthy_code validate_backup_db server_code \
          local_client_uuids panel_sub_secret kv_get_value \
          find_own_namespace worker_own_namespace guard_namespace_owner; do
  extract_fn "${fn}" >> "${FN_TMP}"
done
# shellcheck disable=SC1090
source "${FN_TMP}"

# ---- fake install dir ----
DIR="${TMP}/sui-vpn"
BIN="${DIR}/bin"
mkdir -p "${DIR}/db" "${BIN}"
STATE="${DIR}/state.env"
DBFILE="${DIR}/db/s-ui.db"
TLOG="${DIR}/tunnel.log"
PTLOG="${DIR}/panel-tunnel.log"
python3 - "${DBFILE}" <<'PYEOF'
import os, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("PRAGMA journal_mode=WAL")
con.execute("PRAGMA wal_autocheckpoint=0")
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.execute("INSERT INTO settings VALUES ('wal-proof', 'yes')")
con.commit()
# No checkpoint and no clean close: the row lives in the WAL, and only
# the online backup API below can be trusted to include it.
os._exit(0)
PYEOF
echo "state" > "${STATE}"
PANEL_PORT=12095; SUB_PORT=12096; IN_PORT=11087
PANEL_BASE_PATH="/example/"
WORKER_URL="https://example-worker.example.workers.dev"
CLIENT_UUID="11111111-1111-4111-8111-111111111111"
SUB_SECRET=""
PANEL_UNIT="${TMP}/sui-panel.service"
TUN_UNIT="${TMP}/sui-tunnel.service"
PANEL_TUN_UNIT="${TMP}/sui-panel-tunnel.service"
SYNC_UNIT="${TMP}/sui-sync.service"
TIMER_UNIT="${TMP}/sui-sync.timer"
PATH_UNIT="${TMP}/sui-sync.path"
WATCHDOG_UNIT="${TMP}/sui-watchdog.service"
WATCHDOG_TIMER_UNIT="${TMP}/sui-watchdog.timer"
LOGROTATE_FILE="${TMP}/logrotate.d/sui-vpn"
PROC_ROOT="${TMP}/proc"
DB_PANEL_PORT=0; DB_SUB_PORT=0; DB_IN_PORT=0
BUNDLE_DIR="${TMP}/bundle"
printf 'Requesting new quick Tunnel\nhttps://vpn-example.trycloudflare.com\n' > "${TLOG}"
printf 'Requesting new quick Tunnel\nhttps://panel-example.trycloudflare.com\n' > "${PTLOG}"

# ---- stubs ----

curl_stub_url() {
  # The installer sends sensitive URLs as curl stdin config, never argv.
  case " $* " in
    *" -K - "*) sed -n 's/^url = "\(.*\)"$/\1/p' ;;
    *) local a url=""; for a in "$@"; do case "${a}" in http://*|https://*) url="${a}" ;; esac; done; printf '%s' "${url}" ;;
  esac
}
systemctl() { return 0; }
curl() {
  local url; url=$(curl_stub_url "$@")
  if [[ "${url}" == "http://127.0.0.1:${PANEL_PORT}/" || "${url}" == "http://127.0.0.1:${IN_PORT}/" || "${url}" == *"vpn-example.trycloudflare.com/" ]]; then printf '404'; else printf '200'; fi
}

# ---- backup_before_change ----
mkdir -p "${DIR}/backups"
for i in 1 2 3 4 5 6; do
  touch "${DIR}/backups/pre-change-2026010${i}-000000.tar.gz"
done
echo '{"last_run": 1764090000, "last_error": null}' > "${DIR}/sync-state.json"
out="$(backup_before_change)"
check "backup prints its path" "${out}" "pre-change backup:"
count=$(ls "${DIR}"/backups/pre-change-*.tar.gz | wc -l)
[ "${count}" = "5" ] && ok "backup keeps only the last 5 snapshots" \
  || bad "backup keeps only the last 5 snapshots (got ${count})"
newest=$(ls -t "${DIR}"/backups/pre-change-*.tar.gz | head -1)
tar tzf "${newest}" > "${TMP}/contents.txt" 2>/dev/null
check "backup contains the DB" "$(cat "${TMP}/contents.txt")" "db/s-ui.db"
check "backup contains state.env" "$(cat "${TMP}/contents.txt")" "state.env"
check "backup contains sync-state.json" "$(cat "${TMP}/contents.txt")" "sync-state.json"
mkdir -p "${TMP}/backup-check" && tar xzf "${newest}" -C "${TMP}/backup-check"
python3 - "${TMP}/backup-check/db/s-ui.db" <<'PYEOF' && ok "online backup contains the committed WAL row" || bad "WAL backup"
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
assert con.execute("SELECT value FROM settings WHERE key='wal-proof'").fetchone() == ("yes",)
assert con.execute("PRAGMA quick_check").fetchone()[0] == "ok"
PYEOF

# ---- run_checks: healthy ----
now=$(date +%s)
echo "{\"last_run\": ${now}, \"last_error\": null}" > "${DIR}/sync-state.json"
out="$(run_checks)"
check "health: worker /sub serves the client" "${out}" "PASS worker /sub serves this client (HTTP 200)"
check "health: panel via tunnel" "${out}" "PASS panel login page via tunnel (HTTP 200)"
check "health: last sync fresh" "${out}" "PASS last sync"
check "health: worker /health" "${out}" "PASS worker /health OK"
check "health: VPN via tunnel 404 is healthy" "${out}" "PASS VPN inbound via tunnel (HTTP 404"
# Public VPN edge failure is a FAIL even when every process is active.
curl() {
  local url; url=$(curl_stub_url "$@")
  if [[ "${url}" == *"vpn-example.trycloudflare.com/" ]]; then printf '502';
  elif [[ "${url}" == "http://127.0.0.1:${PANEL_PORT}/" ]]; then printf '404';
  else printf '200'; fi
}
out="$(run_checks)"
check "health: VPN via tunnel 502 fails" "${out}" "FAIL VPN inbound via tunnel (HTTP 502)"
for edge_code in 503 520 524; do
  curl() {
    local url; url=$(curl_stub_url "$@")
    if [[ "${url}" == *"vpn-example.trycloudflare.com/" ]]; then printf '%s' "${edge_code}";
    elif [[ "${url}" == "http://127.0.0.1:${PANEL_PORT}/" || "${url}" == "http://127.0.0.1:${IN_PORT}/" ]]; then printf '404';
    else printf '200'; fi
  }
  out="$(run_checks)"
  check "health: VPN via tunnel ${edge_code} fails" "${out}" "FAIL VPN inbound via tunnel (HTTP ${edge_code})"
done
# A restarted tunnel never passes on the old log hostname.
sleep() { :; }
if wait_url "https://vpn-example.trycloudflare.com"; then
  bad "wait_url accepted the old hostname"
else
  ok "wait_url rejects the old hostname"
fi
printf 'Requesting new quick Tunnel\nhttps://vpn-new-example.trycloudflare.com\n' >> "${TLOG}"
wait_url "https://vpn-example.trycloudflare.com" \
  && ok "wait_url accepts the changed hostname" \
  || bad "wait_url rejected the changed hostname"
printf 'Requesting new quick Tunnel\nhttps://vpn-example.trycloudflare.com\n' > "${TLOG}"
curl() {
  local url; url=$(curl_stub_url "$@")
  if [[ "${url}" == "http://127.0.0.1:${PANEL_PORT}/" || "${url}" == "http://127.0.0.1:${IN_PORT}/" || "${url}" == *"vpn-example.trycloudflare.com/" ]]; then printf '404'; else printf '200'; fi
}

# ---- run_checks: last sync error ----
echo "{\"last_run\": ${now}, \"last_error\": \"KV PUT failed for client-one: [{}]\"}" > "${DIR}/sync-state.json"
out="$(run_checks)"
check "health: last sync error shown" "${out}" "FAIL last sync error: KV PUT failed for client-one"

# ---- run_checks: stale sync ----
echo "{\"last_run\": $((now - 3600)), \"last_error\": null}" > "${DIR}/sync-state.json"
out="$(run_checks)"
check "health: stale sync flagged" "${out}" "FAIL last sync stale:"

# ---- run_checks: no sync yet ----
rm -f "${DIR}/sync-state.json"
out="$(run_checks)"
check "health: no sync yet is a skip" "${out}" "SKIP last sync state (no sync has run yet)"

# ---- panel_port_squatter: a stray sui on the panel port ----
# Synthetic stray process on the panel port.
SS_OUT=""
ss() { printf '%s\n' "${SS_OUT}"; }
PANEL_PORT=2095
SS_OUT='LISTEN 0 4096 127.0.0.1:2095 0.0.0.0:* users:(("sui",pid=4242,fd=7))'
out=$(panel_port_squatter); code=$?
check "squatter: stray sui on the panel port is named" "${out}" "4242 (sui)"
[ "${code}" = "0" ] && ok "squatter: exit 0 when one is found" || bad "squatter exit code (got ${code})"
# The service itself holding the port is not a squatter.
systemctl() { if [[ "$*" == *show* ]]; then echo 1234; fi; return 0; }
SS_OUT='LISTEN 0 4096 127.0.0.1:2095 0.0.0.0:* users:(("sui",pid=1234,fd=7))'
out=$(panel_port_squatter); code=$?
[ -z "${out}" ] && [ "${code}" = "1" ] && ok "squatter: the service itself is not a squatter" \
  || bad "squatter: service pid flagged (out=${out} code=${code})"
# Nothing listening: nothing reported.
SS_OUT=""
out=$(panel_port_squatter); code=$?
[ -z "${out}" ] && [ "${code}" = "1" ] && ok "squatter: free port reports nothing" \
  || bad "squatter: free port (out=${out} code=${code})"
# status names the squatter instead of only saying the panel is down.
systemctl() { return 0; }
SS_OUT='LISTEN 0 4096 *:2095 0.0.0.0:* users:(("sui",pid=4242,fd=7))'
now=$(date +%s)
echo "{\"last_run\": ${now}, \"last_error\": null}" > "${DIR}/sync-state.json"
out="$(run_checks)"
check "health: squatter named in status" "${out}" "FAIL panel port 2095 held by another process: 4242 (sui)"
SS_OUT=""
PANEL_PORT=12095
systemctl() { return 0; }

# ---- write_units: path unit ----
write_units
check "path unit exists" "$(ls "${PATH_UNIT}" 2>/dev/null)" "${PATH_UNIT}"
check "path unit watches the tunnel log" "$(cat "${PATH_UNIT}")" "PathChanged=${TLOG}"
check "path unit watches the panel tunnel log" "$(cat "${PATH_UNIT}")" "PathChanged=${PTLOG}"
check "path unit triggers the sync service" "$(cat "${PATH_UNIT}")" "Unit=sui-sync.service"
check "timer still written" "$(ls "${TIMER_UNIT}" 2>/dev/null)" "${TIMER_UNIT}"

# ---- oneshot resource caps + tunnel log rotation ----
cp "${REPO}/sync.py" "${REPO}/watchdog.py" "${DIR}/"
write_units
check "sync has a generous memory ceiling" "$(cat "${SYNC_UNIT}")" "MemoryMax=256M"
check "sync has a task ceiling" "$(cat "${SYNC_UNIT}")" "TasksMax=64"
check "sync timeout unchanged" "$(cat "${SYNC_UNIT}")" "TimeoutStartSec=180"
check "watchdog ceiling covers its sync child" "$(cat "${WATCHDOG_UNIT}")" "MemoryMax=384M"
check "sync swap ceiling" "$(cat "${SYNC_UNIT}")" "MemorySwapMax=128M"
check "watchdog swap ceiling" "$(cat "${WATCHDOG_UNIT}")" "MemorySwapMax=192M"
check "watchdog has a task ceiling" "$(cat "${WATCHDOG_UNIT}")" "TasksMax=64"
check "watchdog timeout unchanged" "$(cat "${WATCHDOG_UNIT}")" "TimeoutStartSec=240"
if grep -q 'MemoryMax\|TasksMax\|CPUWeight\|Nice=' "${PANEL_UNIT}" "${TUN_UNIT}" "${PANEL_TUN_UNIT}"; then
  bad "traffic units must carry no caps"
else
  ok "panel and cloudflared units carry no caps at all"
fi
check_not "sync priority is not lowered" "$(cat "${SYNC_UNIT}")" "CPUWeight"
LR="$(cat "${LOGROTATE_FILE}")"
check "logrotate names the VPN log" "${LR}" "\"${TLOG}\""
check "logrotate names the panel log" "${LR}" "\"${PTLOG}\""
for directive in "su root root" "size 5M" "rotate 3" "copytruncate" "missingok" "notifempty" "nocompress"; do
  check "logrotate: ${directive}" "${LR}" "${directive}"
done
check_not "logrotate has no create (copytruncate keeps the inode)" "${LR}" "create"
[ "$(stat -c %a "${LOGROTATE_FILE}")" = "600" ] && ok "logrotate config is 600" || bad "logrotate mode"
[ "$(grep -c 'sui-vpn' "${LOGROTATE_FILE}")" = "1" ] && ok "logrotate covers our two logs in one block only" || bad "logrotate scope"
# No logrotate binary is ever consulted, and an unwritable place is inert.
( LOGROTATE_FILE="${TMP}/no-binary/sui-vpn"; write_logrotate && [ -f "${LOGROTATE_FILE}" ] ) \
  && ok "rotation config written whether or not logrotate exists" || bad "logrotate without binary"
touch "${TMP}/a-file"
( LOGROTATE_FILE="${TMP}/a-file/sui-vpn"; write_logrotate ) \
  && bad "logrotate failure was hidden" || ok "write_logrotate reports an unwritable place exactly"
( LOGROTATE_FILE="${TMP}/a-file/sui-vpn"; UPGRADE_APPLY=0; write_units ) >/dev/null 2>&1 \
  && ok "an unwritable logrotate place never fails an ordinary install" || bad "logrotate best effort broke"
( LOGROTATE_FILE="${TMP}/a-file/sui-vpn"; UPGRADE_APPLY=1; write_units ) >/dev/null 2>&1 \
  && bad "self-update apply accepted a logrotate failure" || ok "self-update apply fails hard on logrotate"

# Rotated-away logs: mode-600 caches stand in, a requested new tunnel
# never falls back to the dead URL, and a wrong-shaped cache is ignored.
ROT="${TMP}/rotated"; mkdir -p "${ROT}"
: > "${ROT}/tunnel.log"; : > "${ROT}/panel-tunnel.log"
printf '%s' '{"vpn":{"url":"https://cached-vpn.trycloudflare.com"},"panel":{"url":""}}' > "${ROT}/watchdog-state.json"
printf '%s' '{"vpn_host":"synced-vpn.trycloudflare.com","panel_host":"synced-panel.trycloudflare.com"}' > "${ROT}/sync-state.json"
[ "$(_url_from_log "${ROT}/tunnel.log")" = "https://cached-vpn.trycloudflare.com" ] \
  && ok "truncated VPN log uses the watchdog cache first" || bad "watchdog cache fallback"
[ "$(_url_from_log "${ROT}/panel-tunnel.log")" = "https://synced-panel.trycloudflare.com" ] \
  && ok "truncated panel log falls back to the sync cache" || bad "sync cache fallback"
printf 'Requesting new quick Tunnel\n' > "${ROT}/tunnel.log"
[ -z "$(_url_from_log "${ROT}/tunnel.log")" ] \
  && ok "a requested new tunnel never reuses the dead cached URL" || bad "awaiting fell back"
printf 'Requesting new quick Tunnel\nhttps://fresh-vpn.trycloudflare.com\n' >> "${ROT}/tunnel.log"
[ "$(_url_from_log "${ROT}/tunnel.log")" = "https://fresh-vpn.trycloudflare.com" ] \
  && ok "a fresh log URL wins over every cache" || bad "fresh URL"
: > "${ROT}/tunnel.log"
printf '%s' '{"vpn":{"url":"https://evil.example.invalid"}}' > "${ROT}/watchdog-state.json"
printf '%s' '{"vpn_host":"x.trycloudflare.com/evil"}' > "${ROT}/sync-state.json"
[ -z "$(_url_from_log "${ROT}/tunnel.log")" ] \
  && ok "a wrong-shaped cache is never trusted" || bad "bad cache trusted"
rm -f "${ROT}/tunnel.log"
[ -z "$(_url_from_log "${ROT}/tunnel.log")" ] && ok "a missing log is no evidence, not an error" || bad "missing log"
# Divergence: newer sync B beats dead watchdog A; a cache from before
# the unit started is rejected; waits accept log evidence only.
: > "${ROT}/tunnel.log"
now_s=$(date +%s)
mkdir -p "${TMP}/binstub"
printf '#!/bin/sh\necho "${UNIT_START:-0}"\n' > "${TMP}/binstub/systemctl"
chmod +x "${TMP}/binstub/systemctl"
printf '{"vpn":{"url":"https://dead-a.trycloudflare.com","url_at":%s}}' "$((now_s-1000))" > "${ROT}/watchdog-state.json"
printf '{"vpn_host":"live-b.trycloudflare.com","vpn_host_at":%s}' "$((now_s-10))" > "${ROT}/sync-state.json"
[ "$(PATH="${TMP}/binstub:${PATH}" UNIT_START=$((now_s-500)) _url_from_log "${ROT}/tunnel.log")" = "https://live-b.trycloudflare.com" ] \
  && ok "newer sync cache wins over dead watchdog cache" || bad "cache divergence"
printf '{"vpn_host":"live-b.trycloudflare.com","vpn_host_at":%s}' "$((now_s-1000))" > "${ROT}/sync-state.json"
[ -z "$(PATH="${TMP}/binstub:${PATH}" UNIT_START=$((now_s-10)) _url_from_log "${ROT}/tunnel.log")" ] \
  && ok "unit-start guard rejects pre-restart caches" || bad "unit-start guard"
# Stale cache A != pre-restart B must never satisfy a wait.
saved_tlog="${TLOG}"; TLOG="${ROT}/tunnel.log"
if wait_url "https://live-b.trycloudflare.com"; then bad "wait accepted stale cache"; else ok "wait_url is log-only"; fi
TLOG="${saved_tlog}"
# Partial upgrade / old restore: no rotation, no caps, units still written.
if (
  OLD="${TMP}/old"; mkdir -p "${OLD}/sui-vpn" "${OLD}/logrotate.d"
  DIR="${OLD}/sui-vpn"; echo old > "${DIR}/sync.py"; echo old > "${DIR}/watchdog.py"
  LOGROTATE_FILE="${OLD}/logrotate.d/sui-vpn"; touch "${LOGROTATE_FILE}"
  PANEL_UNIT="${OLD}/p"; TUN_UNIT="${OLD}/t"; PANEL_TUN_UNIT="${OLD}/pt"
  SYNC_UNIT="${OLD}/s"; TIMER_UNIT="${OLD}/st"; PATH_UNIT="${OLD}/sp"
  WATCHDOG_UNIT="${OLD}/w"; WATCHDOG_TIMER_UNIT="${OLD}/wt"
  write_units 2>/dev/null
  [ ! -e "${LOGROTATE_FILE}" ] && [ -f "${SYNC_UNIT}" ] \
    && ! grep -q '^MemoryMax=' "${SYNC_UNIT}" "${WATCHDOG_UNIT}"
); then ok "old scripts gain no logrotate or caps"; else bad "partial upgrade guard"; fi

# ---- server code + self-recognition ----
UUID1="11111111-1111-4111-8111-111111111111"
UUID2="22222222-2222-4222-8222-222222222222"
OTHER_UUID="aaaaaaaa-1111-2222-3333-444444444444"
CLIENT_UUID="${UUID1}"
CF_API="https://api.cloudflare.com/client/v4"
CF_ACCOUNT_ID="acct1"
CF_API_TOKEN="example-credential-2"
# A synthetic panel DB: two clients + a subURI carrying a secret.
PANEL_DB="${TMP}/panel.db"
python3 - "${PANEL_DB}" <<'PYEOF'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE clients (name TEXT, enable INTEGER, config TEXT, volume INTEGER, expiry INTEGER, up INTEGER, down INTEGER)")
for name, uuid in (("client-one", "11111111-1111-4111-8111-111111111111"), ("client-two", "22222222-2222-4222-8222-222222222222")):
    con.execute("INSERT INTO clients VALUES (?,?,?,?,?,?,?)",
                (name, 1, json.dumps({"vless": {"uuid": uuid}}), 0, 0, 0, 0))
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.execute("INSERT INTO settings VALUES ('subURI', 'https://example-worker.example.workers.dev/sub/example-secret-0000/')")
# A realistic panel DB is already localhost-bound under the secret path,
# so reconcile's binding fix is a no-op in the update-sui checks below.
con.executemany("INSERT INTO settings VALUES (?,?)",
                [("webListen", "127.0.0.1"), ("subListen", "127.0.0.1"),
                 ("webPath", "/example/")])
con.commit(); con.close()
PYEOF
DBFILE="${PANEL_DB}"

[ "$(server_code)" = "11111111" ] && ok "server code is the first 8 chars of the identity UUID" \
  || bad "server code (got $(server_code))"
uuids="$(local_client_uuids)"
check "local client UUIDs from the panel DB" "${uuids}" "${UUID1}"
check "local client UUIDs include the second client" "${uuids}" "${UUID2}"
[ "$(panel_sub_secret)" = "example-secret-0000" ] && ok "SUB_SECRET recovered from the panel subURI" \
  || bad "SUB_SECRET recovery (got $(panel_sub_secret))"

# s-ui BLOB JSON: client UUIDs and a BLOB subURI must still read.
BLOB_DB="${TMP}/blob.db"
python3 - "${BLOB_DB}" <<'PYEOF'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE clients (name TEXT, config TEXT)")
con.execute("INSERT INTO clients VALUES (?,?)",
            ("client-one", sqlite3.Binary(json.dumps(
                {"vless": {"uuid": "00000000-0000-4000-8000-000000000001"}}).encode())))
con.execute("INSERT INTO clients VALUES (?,?)",
            ("broken", sqlite3.Binary(b"\xff\xfe{}")))
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.execute("INSERT INTO settings VALUES (?,?)",
            ("subURI", sqlite3.Binary(
                b"https://vpn.example.com/sub/example-credential-1/")))
con.commit(); con.close()
PYEOF
DBFILE="${BLOB_DB}"
[ "$(local_client_uuids)" = "00000000-0000-4000-8000-000000000001" ] \
  && ok "BLOB client config UUID read, invalid bytes skipped" \
  || bad "BLOB client UUIDs (got $(local_client_uuids))"
[ "$(panel_sub_secret)" = "example-credential-1" ] \
  && ok "BLOB subURI secret recovered" \
  || bad "BLOB subURI recovery (got $(panel_sub_secret))"
DBFILE="${PANEL_DB}"

# Stubs for the Cloudflare calls the recognition helpers make.
CURL_MODE="id"
cf_api() {
  case "$2" in
    *"/storage/kv/namespaces?per_page=100"*)
      printf '%s' '{"success":true,"result":[{"id":"ns-own","title":"example-worker"},{"id":"ns-other","title":"other-example-worker"}]}' ;;
    *) printf '%s' '{"success":true,"result":[]}' ;;
  esac
}
curl() {
  local url="" a
  url=$(curl_stub_url "$@")
  case "${url}" in
    *"ns-own/values/server:id"*)
      if [ "${CURL_MODE}" = "code-only" ]; then printf '\n404'; else printf '%s\n200' "${UUID1}"; fi ;;
    *"ns-other/values/server:id"*) printf '%s\n200' "${OTHER_UUID}" ;;
    *"ns-own/values/server:code"*) printf '11111111\n200' ;;
    *"ns-other/values/server:code"*) printf 'aaaaaaaa\n200' ;;
    *) printf '\n404' ;;
  esac
}

found="$(find_own_namespace)"
[ "${found}" = "ns-own example-worker" ] && ok "find_own_namespace finds this server's namespace by server:id" \
  || bad "find_own_namespace (got '${found}')"
CURL_MODE="code-only"
found="$(find_own_namespace)"
[ "${found}" = "ns-own example-worker" ] && ok "find_own_namespace falls back to server:code" \
  || bad "find_own_namespace by code (got '${found}')"
CURL_MODE="id"
own_ns="$(worker_own_namespace "example-worker")"
[ "${own_ns}" = "ns-own" ] && ok "worker_own_namespace adopts our own worker" \
  || bad "worker_own_namespace own (got '${own_ns}')"
worker_own_namespace "other-example-worker" >/dev/null 2>&1 \
  && bad "worker_own_namespace must not adopt another server's worker" \
  || ok "worker_own_namespace refuses another server's worker"
guard_namespace_owner "ns-own" >/dev/null 2>&1 \
  && ok "guard allows our own namespace" \
  || bad "guard blocked our own namespace"
if guard_namespace_owner "ns-other" >/tmp/guard_out.txt 2>&1; then
  bad "guard must stop on another server's namespace"
else
  check "guard names the other server" "$(cat /tmp/guard_out.txt)" "already belongs to another server"
fi

# ---- menu + global links + destructive confirms ----
for fn in cmd_menu cmd_help install_global_command remove_global_command cmd_uninstall cmd_change_subdomain sui_version_of sui_version_major latest_sui_version version_gt replace_binary confirm_sui_update tunnel_answers cloudflared_release_info download_cloudflared update_cloudflared_binary check_and_update_binaries update_sui_binary cmd_update_sui print_banner print_banner_compact cmd_version tar_bar_args list_backups backup_kind backup_date cmd_restore cmd_backup cmd_doctor; do
  extract_fn "${fn}" >> "${FN_TMP}"
done
FILTERSUI_VERSION="1.0.0"
# shellcheck disable=SC1090
source "${FN_TMP}"

# Global links: both sui-vpn and filtersui point at ~/sui-vpn/install.sh.
BUNDLE_DIR="${TMP}/bundle"
mkdir -p "${BUNDLE_DIR}" "${TMP}/bin"
printf '#!/usr/bin/env bash\n' > "${BUNDLE_DIR}/install.sh"
DIR="${TMP}/home2"
mkdir -p "${DIR}"
GLOBAL_LINK="${TMP}/bin/sui-vpn"
FILTERSUI_LINK="${TMP}/bin/filtersui"
install_global_command >/dev/null
if [ -L "${GLOBAL_LINK}" ] && [ -L "${FILTERSUI_LINK}" ] \
   && [ "$(readlink "${GLOBAL_LINK}")" = "${DIR}/install.sh" ] \
   && [ "$(readlink "${FILTERSUI_LINK}")" = "${DIR}/install.sh" ]; then
  ok "global links: sui-vpn and filtersui both point at install.sh"
else
  bad "global links"
fi
remove_global_command
[ ! -e "${GLOBAL_LINK}" ] && [ ! -e "${FILTERSUI_LINK}" ] \
  && ok "remove_global_command removes both links" \
  || bad "remove_global_command"

# Uninstall asks first.
need_root() { :; }
systemctl() { echo "systemctl $*" >> "${TMP}/systemctl_calls"; }
remove_global_command() { echo "removed" >> "${TMP}/rgc_calls"; }
UN_DIR="${TMP}/uninstall-home"
mkdir -p "${UN_DIR}"
DIR="${UN_DIR}"
PANEL_UNIT="${TMP}/u1"; TUN_UNIT="${TMP}/u2"; PANEL_TUN_UNIT="${TMP}/u3"
SYNC_UNIT="${TMP}/u4"; TIMER_UNIT="${TMP}/u5"; PATH_UNIT="${TMP}/u6"
WATCHDOG_UNIT="${TMP}/u8"; WATCHDOG_TIMER_UNIT="${TMP}/u9"
touch "${WATCHDOG_UNIT}" "${WATCHDOG_TIMER_UNIT}"
LOGROTATE_FILE="${TMP}/logrotate.d/sui-vpn"
mkdir -p "${TMP}/logrotate.d"; touch "${LOGROTATE_FILE}" "${TMP}/logrotate.d/neighbour"
PTLOG="${TMP}/u7"
out=$(printf 'n\n' | cmd_uninstall 2>&1)
check "uninstall aborts on N" "${out}" "aborted"
[ -d "${UN_DIR}" ] && ok "uninstall on N leaves the dir" || bad "uninstall on N removed the dir"
out=$(printf 'y\n' | cmd_uninstall 2>&1)
[ ! -d "${UN_DIR}" ] && ok "uninstall on y removes the dir" || bad "uninstall on y kept the dir"
[ ! -e "${WATCHDOG_UNIT}" ] && [ ! -e "${WATCHDOG_TIMER_UNIT}" ] \
  && ok "uninstall removes watchdog units" || bad "uninstall left watchdog units"
[ ! -e "${LOGROTATE_FILE}" ] && [ -e "${TMP}/logrotate.d/neighbour" ] \
  && ok "uninstall removes only our logrotate config" || bad "uninstall logrotate"

# doctor: manual and read-only; the exit code is doctor.py's own.
DIR="${TMP}/doctor-home"; BUNDLE_DIR="${TMP}/doctor-bundle"; mkdir -p "${DIR}" "${BUNDLE_DIR}"
printf 'import os, sys\nprint(os.environ["SUI_DOCTOR_INSTALL_DIR"])\nsys.exit(2)\n' > "${DIR}/doctor.py"
out=$(cmd_doctor); code=$?
[ "${code}" = "2" ] && [ "${out}" = "${DIR}" ] \
  && ok "doctor runs doctor.py on the install dir and keeps its exit code" || bad "cmd_doctor (${code} ${out})"

# change-subdomain asks first (account-wide, changes every address).
load_state() { :; }
set_state() { :; }
valid_subdomain() { return 0; }
random_name() { echo "w0000000000"; }
current_subdomain() { echo "example-old"; }
put_subdomain() { echo "$1" >> "${TMP}/put_calls"; return 0; }
set_panel_suburi() { :; }
CF_API_TOKEN="example-credential-3"; CF_ACCOUNT_ID="acct"; WORKER_NAME="example-worker"
: > "${TMP}/put_calls"
printf 'n\n' | cmd_change_subdomain example-new >/dev/null 2>&1
[ ! -s "${TMP}/put_calls" ] && ok "change-subdomain aborts on N" || bad "change-subdomain on N still applied"
printf 'y\n' | cmd_change_subdomain example-new >/dev/null 2>&1
check "change-subdomain applies on y" "$(cat "${TMP}/put_calls")" "example-new"

# The menu: numbers (not names) drive it; it loops; EOF exits at once.
id() { echo 0; }
cmd_install() { echo "CALLED:install"; }
cmd_show() { echo "CALLED:show"; }
cmd_status() { echo "CALLED:status"; }
cmd_sync_now() { echo "CALLED:sync-now"; }
cmd_deploy_worker() { echo "CALLED:deploy-worker"; }
cmd_change_subdomain() { echo "CALLED:change-subdomain"; }
cmd_update_sui() { echo "CALLED:update-sui"; }
cmd_panel_on() { echo "CALLED:panel-on"; }
cmd_panel_off() { echo "CALLED:panel-off"; }
cmd_backup() { echo "CALLED:backup"; }
cmd_restore() { echo "CALLED:restore:${1:-}"; }
cmd_uninstall() { echo "CALLED:uninstall"; }
cmd_version() { echo "CALLED:version"; }
cmd_doctor() { echo "CALLED:doctor"; return 2; }
cmd_update_filtersui() { echo "CALLED:update-filtersui"; }
STATE="${TMP}/no-such-state.env"
out=$(printf '3\n0\n' | cmd_menu 2>&1); code=$?
check "menu runs status by number" "${out}" "CALLED:status"
[ "${code}" = "0" ] && ok "menu exits 0 on 0" || bad "menu exit on 0 (got ${code})"
out=$(printf '99\n0\n' | cmd_menu 2>&1)
check "menu rejects an invalid number" "${out}" "invalid choice"
out=$(printf 'q\n' | cmd_menu 2>&1)
check_not "menu quits on q without running anything" "${out}" "CALLED:"
out=$(printf '11\n0\n' | cmd_menu 2>&1)
check "menu runs restore with no path (restore lists backups itself)" "${out}" "CALLED:restore:"
out=$(printf '13\n0\n' | cmd_menu 2>&1)
check "menu runs version by number" "${out}" "CALLED:version"
out=$(printf 'q\n' | cmd_menu 2>&1)
check "menu labels are English" "${out}" "Full install (panel + tunnels + worker + sync)"
check "menu lists version" "${out}" "Show versions (filtersui, s-ui, cloudflared)"
check_not "menu has no Persian labels" "${out}" "نصب کامل"
out=$(printf '18\n0\n' | cmd_menu 2>&1); code=$?
check "menu runs doctor by number" "${out}" "CALLED:doctor"
[ "${code}" = "0" ] && ok "a doctor warning does not end the menu" || bad "menu after doctor (${code})"
check "menu range is 0-19" "$(printf '99\n0\n' | cmd_menu 2>&1)" "pick a number 0-19"
out=$(printf '19\n0\n' | cmd_menu 2>&1)
check "menu runs self-update by number" "${out}" "CALLED:update-filtersui"
out=$(cmd_menu </dev/null 2>&1); code=$?
[ "${code}" = "0" ] && ok "menu exits at once on EOF" || bad "menu on EOF (got ${code})"

# Dispatch: numbers and names map to commands; no arg opens the menu.
dispatch_calls() {
  (
    cmd_menu() { echo "menu"; }
    cmd_install() { echo "install"; }
    cmd_show() { echo "show"; }
    cmd_status() { echo "status"; }
    cmd_sync_now() { echo "sync-now:$*"; }
    cmd_deploy_worker() { echo "deploy-worker"; }
    cmd_change_subdomain() { echo "change-subdomain:$*"; }
    cmd_update_sui() { echo "update-sui"; }
    cmd_panel_on() { echo "panel-on"; }
    cmd_panel_off() { echo "panel-off"; }
    cmd_backup() { echo "backup"; }
    cmd_restore() { echo "restore:$*"; }
    cmd_uninstall() { echo "uninstall"; }
    cmd_version() { echo "version"; }
    cmd_doctor() { echo "doctor"; }
    cmd_update_filtersui() { echo "update-filtersui:$*"; }
    cmd_upgrade_apply_v1() { echo "apply"; }
    cmd_help() { echo "help"; }
    set -- "$@"
    eval "$(sed -n '/^case "\${1:-menu}" in$/,$p' "${REPO}/install.sh")"
  )
}
[ "$(dispatch_calls)" = "menu" ] && ok "dispatch: no arg opens the menu" || bad "dispatch: no arg"
[ "$(dispatch_calls 3)" = "status" ] && ok "dispatch: 3 runs status" || bad "dispatch: 3"
[ "$(dispatch_calls status)" = "status" ] && ok "dispatch: status by name" || bad "dispatch: status by name"
[ "$(dispatch_calls 4 --dry-run)" = "sync-now:--dry-run" ] && ok "dispatch: 4 passes args to sync-now" || bad "dispatch: 4 --dry-run"
[ "$(dispatch_calls 12)" = "uninstall" ] && ok "dispatch: 12 runs uninstall" || bad "dispatch: 12"
[ "$(dispatch_calls 13)" = "version" ] && ok "dispatch: 13 runs version" || bad "dispatch: 13"
[ "$(dispatch_calls version)" = "version" ] && ok "dispatch: version by name" || bad "dispatch: version by name"
[ "$(dispatch_calls 18)" = "doctor" ] && [ "$(dispatch_calls doctor)" = "doctor" ] && ok "dispatch: 18 and doctor" || bad "dispatch: doctor"
[ "$(dispatch_calls 19 --check)" = "update-filtersui:--check" ] && [ "$(dispatch_calls update-filtersui)" = "update-filtersui:" ] && ok "dispatch: 19 and update-filtersui" || bad "dispatch: update-filtersui"
out=$(dispatch_calls bogus 2>&1); code=$?
[ "${code}" = "1" ] && [ "${out}" = "help" ] && ok "dispatch: unknown arg prints help (stderr) and exits 1" || bad "dispatch: bogus (code ${code}, out ${out})"

# ---- update-sui: never re-install the same version ----
# Re-source the real functions: the menu section above stubbed cmd_*,
# which shadows the real cmd_update_sui this section tests.
# shellcheck disable=SC1090
source "${FN_TMP}"
[ "$(sui_version_of "s-ui 1.6.8")" = "1.6.8" ] && ok "version extracted from sui -v output" || bad "sui_version_of sui -v"
[ "$(sui_version_of "v2.0.0")" = "2.0.0" ] && ok "version extracted from a v-tag" || bad "sui_version_of v-tag"
[ -z "$(sui_version_of "no version here")" ] && ok "no version in garbage text" || bad "sui_version_of garbage"
[ "$(sui_version_major "1.6.8")" = "1" ] && [ "$(sui_version_major "2.0.0")" = "2" ] \
  && ok "major version split" || bad "sui_version_major"
LATEST_VER="1.7.0"
curl() {
  local url="" a
  url=$(curl_stub_url "$@")
  case "${url}" in
    *api.github.com*) printf '{"tag_name":"v%s"}' "${LATEST_VER}" ;;
    *127.0.0.1*) printf '200' ;;
    *) printf '' ;;
  esac
}
[ "$(latest_sui_version)" = "1.7.0" ] && ok "latest version from the GitHub API" || bad "latest_sui_version"
LATEST_VER=""
[ -z "$(latest_sui_version)" ] && ok "latest version empty when the API is silent" || bad "latest_sui_version silent"

# Fake s-ui binaries + stubs for the update flow.
UPD_BIN="${TMP}/upd-bin"; UPD_DIR="${TMP}/upd-home"
mkdir -p "${UPD_BIN}" "${UPD_DIR}"
BIN="${UPD_BIN}"; DIR="${UPD_DIR}"
mk_fake_sui() { printf '#!/usr/bin/env bash\necho "s-ui %s"\n' "$1" > "${BIN}/sui"; chmod +x "${BIN}/sui"; }
: > "${TMP}/upd_calls"
backup_before_change() { echo "backup" >> "${TMP}/upd_calls"; }
download_sui() {
  printf '#!/usr/bin/env bash\necho "s-ui %s"\n' "${NEW_VER}" > "${BIN}/sui.new"
  chmod +x "${BIN}/sui.new"
  echo "downloaded" >> "${TMP}/upd_calls"
  return 0
}
systemctl() { echo "systemctl $*" >> "${TMP}/upd_calls"; }
SUI_VERSION=""
mk_fake_sui "1.6.8"
LATEST_VER="1.6.8"
out=$(cmd_update_sui </dev/null 2>&1); code=$?
check "update-sui: already latest does no binary update" "${out}" "already the latest version"
check_not "update-sui: already latest downloads nothing" "$(cat "${TMP}/upd_calls")" "downloaded"
check_not "update-sui: already latest restarts nothing" "$(cat "${TMP}/upd_calls")" "systemctl restart"
: > "${TMP}/upd_calls"
LATEST_VER="1.7.0"; NEW_VER="1.7.0"
out=$(cmd_update_sui </dev/null 2>&1); code=$?
check "update-sui: newer version swaps in" "${out}" "new: s-ui 1.7.0"
check "update-sui: newer version restarts the panel" "$(cat "${TMP}/upd_calls")" "systemctl restart sui-panel"
[ "$(sui_version_of "$("${BIN}/sui" -v)")" = "1.7.0" ] && ok "update-sui: binary replaced" || bad "update-sui: binary not replaced"
: > "${TMP}/upd_calls"
mk_fake_sui "1.6.8"
LATEST_VER=""
NEW_VER="1.6.8"
out=$(cmd_update_sui </dev/null 2>&1); code=$?
check "update-sui: same version after download does nothing" "${out}" "same as installed"
[ ! -f "${BIN}/sui.new" ] && ok "update-sui: same-version download discarded" || bad "update-sui: sui.new left behind"
check_not "update-sui: same version restarts nothing" "$(cat "${TMP}/upd_calls")" "systemctl restart"
# A squatter on the panel port stops update-sui before anything is downloaded.
SS_OUT='LISTEN 0 4096 127.0.0.1:12095 0.0.0.0:* users:(("sui",pid=4242,fd=7))'
: > "${TMP}/upd_calls"
mk_fake_sui "1.6.8"
LATEST_VER="1.7.0"; NEW_VER="1.7.0"
out=$(cmd_update_sui </dev/null 2>&1); code=$?
check "update-sui: squatter stops the update" "${out}" "held by another process: 4242 (sui)"
check_not "update-sui: squatter downloads nothing" "$(cat "${TMP}/upd_calls")" "downloaded"
[ "${code}" != "0" ] && ok "update-sui: squatter exits non-zero" || bad "update-sui: squatter exit 0"
SS_OUT=""
: > "${TMP}/upd_calls"
mk_fake_sui "1.6.8"
LATEST_VER="2.0.0"; NEW_VER="2.0.0"
out=$(printf 'n\n' | cmd_update_sui 2>&1); code=$?
check "update-sui: major jump warns" "${out}" "major-version jump"
check "update-sui: major jump aborts on N" "${out}" "aborted"
[ "$(sui_version_of "$("${BIN}/sui" -v)")" = "1.6.8" ] && ok "update-sui: major jump on N keeps the old binary" || bad "update-sui: major jump on N swapped"
: > "${TMP}/upd_calls"
out=$(printf 'y\n' | cmd_update_sui 2>&1); code=$?
[ "$(sui_version_of "$("${BIN}/sui" -v)")" = "2.0.0" ] && ok "update-sui: major jump on y swaps" || bad "update-sui: major jump on y did not swap"

# ---- menu header: fixed panel address first, then server code ----
MENU_STATE="${TMP}/menu-state.env"
printf 'WORKER_URL=https://example-worker.example.workers.dev\nPANEL_BASE_PATH=/example/\nSERVER_CODE=11111111\nCLIENT_UUID=11111111-1111-4111-8111-111111111111\n' > "${MENU_STATE}"
STATE="${MENU_STATE}"
out=$(printf 'q\n' | cmd_menu 2>&1)
if [[ "${out}" == *"Panel (fixed): https://example-worker.example.workers.dev/example/"*"server code: 11111111"* ]]; then
  ok "menu header: fixed panel address first, then server code"
else
  bad "menu header order (got: ${out})"
fi
check "menu header shows the banner" "${out}" "◈ filtersui  v1.0.0"

# ---- banner + version ----
out=$(print_banner 2>&1)
check "banner has the funnel" "${out}" "_______________"
check "banner has the boxed name + version" "${out}" "◈ filtersui  v1.0.0"
check "banner has the box borders" "${out}" "┌"
FILTERSUI_VERSION="10.2.3"
out=$(print_banner 2>&1)
check "banner box grows with a longer version" "${out}" "v10.2.3"
FILTERSUI_VERSION="1.0.0"
[ "$(print_banner_compact)" = "◈ filtersui v1.0.0" ] && ok "compact banner" || bad "compact banner"
VER_BIN="${TMP}/ver-bin"; mkdir -p "${VER_BIN}"
printf '#!/usr/bin/env bash\necho "s-ui 1.6.8"\n' > "${VER_BIN}/sui"; chmod +x "${VER_BIN}/sui"
printf '#!/usr/bin/env bash\necho "cloudflared version 2026.11.2"\n' > "${VER_BIN}/cloudflared"; chmod +x "${VER_BIN}/cloudflared"
BIN="${VER_BIN}"
out=$(cmd_version 2>&1)
check "version shows filtersui" "${out}" "filtersui v1.0.0"
check "version shows s-ui" "${out}" "s-ui 1.6.8"
check "version shows cloudflared" "${out}" "cloudflared version 2026.11.2"

# ---- tar-progress.sh: the bar math ----
TP="${REPO}/tar-progress.sh"
out=$(TAR_CHECKPOINT=5 TOTAL_BYTES=102400 PROGRESS_LABEL=backup sh "${TP}" 2>&1)
check "progress bar at 50%" "${out}" "[##########----------] 50%"
out=$(TAR_CHECKPOINT=500 TOTAL_BYTES=102400 PROGRESS_LABEL=restore sh "${TP}" 2>&1)
check "progress bar clamps at 100%" "${out}" "100%"
out=$(TAR_CHECKPOINT=0 TOTAL_BYTES=102400 PROGRESS_LABEL=backup sh "${TP}" 2>&1)
check "progress bar at 0%" "${out}" "[--------------------] 0%"
# No TTY in this harness, so tar_bar_args must leave the bar off.
DIR="${TMP}/bar-home"; mkdir -p "${DIR}"
cp "${TP}" "${DIR}/tar-progress.sh"; chmod +x "${DIR}/tar-progress.sh"
tar_bar_args 102400 "backup" || true
[ "${#TAR_BAR[@]}" -eq 0 ] && ok "tar_bar_args off without a TTY" || bad "tar_bar_args on without a TTY"

# ---- backup: path, size, download ----
BK_HOME="${TMP}/backup-home"; BK_DIR="${BK_HOME}/sui-vpn"
mkdir -p "${BK_DIR}/db"
echo "state" > "${BK_DIR}/state.env"
echo "db" > "${BK_DIR}/db/s-ui.db"
TARGET_HOME="${BK_HOME}"; DIR="${BK_DIR}"
hostname() { echo "203.0.113.7"; }
SUDO_USER="example-user"
out=$(cmd_backup 2>&1); code=$?
[ "${code}" = "0" ] && ok "backup exits 0" || bad "backup exit (got ${code})"
BK_FILE=$(ls -t "${BK_HOME}"/sui-vpn-backup-*.tar.gz 2>/dev/null | head -1)
[ -f "${BK_FILE}" ] && ok "backup file written" || bad "backup file missing"
check "backup prints its path" "${out}" "${BK_FILE}"
check "backup prints the download command" "${out}" "scp example-user@203.0.113.7:${BK_FILE} ."
check "backup warns to copy it off the server" "${out}" "copy it OFF this server"

# ---- restore: list and pick by number ----
RS_HOME="${TMP}/restore-home"; RS_DIR="${RS_HOME}/sui-vpn"
mkdir -p "${RS_DIR}/backups"
TARGET_HOME="${RS_HOME}"; DIR="${RS_DIR}"
# Two valid backups: an auto snapshot (older) and a manual one (newer).
mkdir -p "${TMP}/rs-src/sui-vpn"
printf 'new-state' > "${TMP}/rs-src/sui-vpn/state.env"
printf 'new-file' > "${TMP}/rs-src/sui-vpn/new.txt"
tar czf "${RS_DIR}/backups/pre-change-20261125-110000.tar.gz" -C "${TMP}/rs-src" sui-vpn 2>/dev/null
tar czf "${RS_HOME}/sui-vpn-backup-20261125-1200.tar.gz" -C "${TMP}/rs-src" sui-vpn 2>/dev/null
touch -d "2026-11-25 11:00" "${RS_DIR}/backups/pre-change-20261125-110000.tar.gz"
touch -d "2026-11-25 12:00" "${RS_HOME}/sui-vpn-backup-20261125-1200.tar.gz"
echo "old" > "${RS_DIR}/old.txt"
PANEL_UNIT=""
# The update-sui section re-pointed the systemctl stub at upd_calls;
# point it back at systemctl_calls for the restore checks.
systemctl() { echo "systemctl $*" >> "${TMP}/systemctl_calls"; }
: > "${TMP}/systemctl_calls"
out=$(printf '1\ny\n' | cmd_restore 2>&1); code=$?
check "restore lists on-server backups" "${out}" "Backups on this server:"
check "restore lists the manual backup" "${out}" "sui-vpn-backup-20261125-1200.tar.gz"
check "restore lists the auto snapshot" "${out}" "pre-change-20261125-110000.tar.gz"
[ -f "${RS_DIR}/new.txt" ] && ok "restore by number extracts the picked backup" || bad "restore by number did not extract"
check "restore by number restarts services" "$(cat "${TMP}/systemctl_calls")" "systemctl stop sui-panel"
# A path argument still restores directly (no listing).
rm -f "${RS_DIR}/new.txt"
out=$(printf 'y\n' | cmd_restore "${RS_HOME}/sui-vpn-backup-20261125-1200.tar.gz" 2>&1); code=$?
[ -f "${RS_DIR}/new.txt" ] && ok "restore by path extracts directly" || bad "restore by path did not extract"
# An invalid number dies in its own subshell (die exits the caller).
out=$(printf '9\n' | cmd_restore 2>&1); code=$?
check "restore rejects an out-of-range number" "${out}" "no such backup"
# No backups at all: a clear message, no prompt, no failure.
rm -f ${RS_HOME}/sui-vpn-backup-*.tar.gz
rm -rf "${RS_DIR}/backups"
mkdir -p "${RS_DIR}/backups"
out=$(cmd_restore </dev/null 2>&1); code=$?
check "restore with no backups says so" "${out}" "no backups found on this server"
[ "${code}" = "0" ] && ok "restore with no backups exits 0" || bad "restore with no backups (got ${code})"


# ---- audit fixes: state, ports, downloads, restore, Cloudflare ----
# Re-source the real functions (sections above stubbed several cmd_*),
# plus the ones only this section exercises.
# shellcheck disable=SC1090
source "${FN_TMP}"
FN2="${TMP}/fns2.sh"; : > "${FN2}"
for fn in download_cloudflared valid_worker_name worker_name_taken \
          kv_title_taken names_free suggest_worker_names \
          ensure_unique_worker_names verify_cf_token cmd_panel_on \
          cmd_panel_off cmd_deploy_worker; do
  extract_fn "${fn}" >> "${FN2}"
done
# shellcheck disable=SC1090
source "${FN2}"
need_root() { :; }
load_state() { :; }
sleep() { :; }
systemctl() { :; }

# set_state: safe values round-trip, unsafe ones are refused unstored.
STATE="${TMP}/audit-state.env"
printf 'A=1\nWORKER_URL=old\nWORKER_URL=dup\n' > "${STATE}"
set_state WORKER_URL "https://example-worker.example.workers.dev"
set_state PANEL_PORT 12095
[ "$(grep -c '^WORKER_URL=' "${STATE}")" = "1" ] \
  && grep -Fqx 'WORKER_URL=https://example-worker.example.workers.dev' "${STATE}" \
  && ok "set_state replaces once, URL intact" || bad "set_state replace"
[ "$(stat -c %a "${STATE}")" = "600" ] && ok "set_state keeps mode 600" || bad "set_state mode"
for evil in 'a;b' 'a|b' 'a&b' 'a\b' 'a b' '$(id)' '`id`' 'a"b' "a'b" '#x' '~/x'; do
  if (set_state EVIL "${evil}") >/dev/null 2>&1; then bad "set_state accepted unsafe value"; fi
done
if (set_state EVIL "$(printf 'a\nB=1')") >/dev/null 2>&1; then bad "set_state accepted a newline"; fi
grep -q '^EVIL=' "${STATE}" && bad "unsafe state value was stored" \
  || ok "set_state refuses metacharacters/newline, stores nothing"
( . "${STATE}"; [ "${PANEL_PORT}" = "12095" ] ) \
  && ok "state.env still sources cleanly" || bad "state.env sourcing"

# Ports: validated before mutation.
PANEL_PORT=12095; SUB_PORT=12096; IN_PORT=11087
(validate_ports) && ok "valid distinct ports pass" || bad "valid ports rejected"
for bad_ports in "abc 12096 11087" "0 12096 11087" "65536 12096 11087" \
                 "12095 12095 11087" "012095 12095 11087" "12095 12096 12096"; do
  # shellcheck disable=SC2086
  set -- ${bad_ports}; PANEL_PORT=$1; SUB_PORT=$2; IN_PORT=$3
  (validate_ports) >/dev/null 2>&1 && bad "bad ports accepted: ${bad_ports}"
done
ok "non-numeric/out-of-range/duplicate ports rejected"
PANEL_PORT=12095; SUB_PORT=12096; IN_PORT=11087
grep -Fqx 'umask 077' "${REPO}/install.sh" && ok "umask 077 at the top" || bad "umask"
grep -q 'getent passwd' "${REPO}/install.sh" && ! grep -q 'eval echo' "${REPO}/install.sh" \
  && ok "SUDO_USER home via getent, no eval" || bad "getent/eval"
[ "$(grep -c 'grep -Fqx' "${REPO}/install.sh")" -ge 3 ] \
  && ok "server id matching is fixed-string" || bad "grep -Fqx"
[ "$(grep -c 'backup_before_change || die' "${REPO}/install.sh")" = "2" ] \
  && ok "install and update-sui abort on snapshot failure" || bad "backup abort callers"
# umask 077 breaks neither units (600, root-read) nor binaries (+x).
(
  umask 077
  DIR="${TMP}/umask-home"; BIN="${DIR}/bin"; mkdir -p "${BIN}"
  TLOG="${DIR}/t.log"; PTLOG="${DIR}/p.log"
  PANEL_UNIT="${TMP}/um1"; TUN_UNIT="${TMP}/um2"; PANEL_TUN_UNIT="${TMP}/um3"
  SYNC_UNIT="${TMP}/um4"; TIMER_UNIT="${TMP}/um5"; PATH_UNIT="${TMP}/um6"
  WATCHDOG_UNIT="${TMP}/um7"; WATCHDOG_TIMER_UNIT="${TMP}/um8"
  write_units
  printf '#!/bin/sh\necho hi\n' > "${BIN}/x"; chmod +x "${BIN}/x"
  [ "$(stat -c %a "${PANEL_UNIT}")" = "600" ] && [ -x "${BIN}/x" ] && [ "$("${BIN}/x")" = "hi" ]
) && ok "umask 077: 600 units, executable binaries" || bad "umask 077 effects"

# cloudflared: verified release only — API digest or exact release-notes
# line, checksum mismatch fatal, unverified never installed.
BIN="${TMP}/cfd-bin"; mkdir -p "${BIN}"
CFD_VERSION_REQ=""; CFD_API_MODE="digest"
CFD_NEW_BODY='#!/bin/sh
echo "cloudflared version 2026.12.1 (built example)"
'
CFD_SHA=$(printf '%s' "${CFD_NEW_BODY}" | sha256sum | awk '{print $1}')
curl() {
  local out="" prev="" url; url=$(curl_stub_url "$@")
  local a; for a in "$@"; do [ "${prev}" = "-o" ] && out="${a}"; prev="${a}"; done
  case "${url}" in
    *api.github.com/repos/cloudflare/cloudflared*)
      case "${CFD_API_MODE}" in
        digest) printf '{"tag_name":"2026.12.1","assets":[{"name":"cloudflared-linux-amd64.deb","digest":"sha256:%064d"},{"name":"cloudflared-linux-amd64","digest":"sha256:%s"}],"body":""}' 0 "${CFD_SHA}" ;;
        body) printf '{"tag_name":"2026.12.1","assets":[],"body":"cloudflared-linux-amd64.deb: %064d\\ncloudflared-linux-amd64: %s\\n"}' 0 "${CFD_SHA}" ;;
        nosha) printf '{"tag_name":"2026.12.1","assets":[],"body":"no checksums here"}' ;;
        down) return 1 ;;
      esac ;;
    *releases/download/*) printf '%s' "${CFD_NEW_BODY}" > "${out}" ;;
    *) printf '404' ;;
  esac
}
[ "$(cloudflared_release_info)" = "$(printf '2026.12.1\t%s' "${CFD_SHA}")" ] \
  && ok "cloudflared release: exact asset digest" || bad "cloudflared digest"
CFD_API_MODE="body"
[ "$(cloudflared_release_info)" = "$(printf '2026.12.1\t%s' "${CFD_SHA}")" ] \
  && ok "cloudflared release: exact notes checksum, not the .deb" || bad "cloudflared notes sha"
CFD_API_MODE="nosha"
[ -z "$(cloudflared_release_info)" ] && ok "no checksum, no release info" || bad "unverified release accepted"
CFD_API_MODE="digest"
printf '#!/bin/sh\necho "cloudflared version 2026.11.2"\n' > "${BIN}/cloudflared"; chmod +x "${BIN}/cloudflared"
download_cloudflared 2026.12.1 "$(printf '%064d' 0)" >/dev/null 2>&1 \
  && bad "checksum mismatch accepted" || ok "cloudflared checksum mismatch is fatal"
[ ! -e "${BIN}/cloudflared.new" ] && "${BIN}/cloudflared" --version | grep -q 2026.11.2 \
  && ok "mismatch deletes download, existing binary untouched" || bad "mismatch side effects"
download_cloudflared 2026.12.1 "" >/dev/null 2>&1 \
  && bad "missing checksum accepted" || ok "missing checksum refused, not a warning"
out=$(download_cloudflared 2026.12.1 "${CFD_SHA}" 2>&1)
check "verified cloudflared downloads to .new" "${out}" "checksum OK"
[ -x "${BIN}/cloudflared.new" ] && "${BIN}/cloudflared" --version | grep -q 2026.11.2 \
  && ok "download alone swaps nothing" || bad "download swapped early"
rm -f "${BIN}/cloudflared.new"
version_gt 2026.12.1 2026.11.2 && ! version_gt 2026.11.2 2026.12.1 \
  && ! version_gt 1.7.0 1.7.0 && version_gt 1.10.0 1.9.9 \
  && ok "version compare is numeric, never backwards" || bad "version_gt"

# Restore: the real auto pre-change layout, over an existing install.
AU_HOME="${TMP}/auto-home"; DIR="${AU_HOME}/sui-vpn"; TARGET_HOME="${AU_HOME}"
mkdir -p "${DIR}/db" "${DIR}/bin"
STATE="${DIR}/state.env"; DBFILE="${DIR}/db/s-ui.db"
printf 'PANEL_PORT=12095\nMARKER=from-backup\n' > "${STATE}"
printf 'keep-me' > "${DIR}/bin/sui"
python3 - "${DBFILE}" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.executemany("INSERT INTO settings VALUES (?,?)",
                [("webPort", "12095"), ("subPort", "12096")])
con.commit(); con.close()
PYEOF
backup_before_change >/dev/null
AU_FILE=$(ls -t "${DIR}"/backups/pre-change-*.tar.gz | head -1)
mv "${AU_FILE}" "${DIR}/backups/pre-change-20260101-000000.tar.gz"
AU_FILE="${DIR}/backups/pre-change-20260101-000000.tar.gz"
[ "$(backup_layout "${AU_FILE}")" = "auto" ] && ok "auto layout recognised" || bad "auto layout"
printf 'PANEL_PORT=12095\nMARKER=current\n' > "${STATE}"
PANEL_UNIT=""
: > "${TMP}/systemctl_calls"
systemctl() { echo "systemctl $*" >> "${TMP}/systemctl_calls"; }
out=$(printf 'y\n' | cmd_restore "${AU_FILE}" 2>&1); code=$?
[ "${code}" = "0" ] && grep -Fqx 'MARKER=from-backup' "${STATE}" \
  && ok "auto pre-change backup restores state" || bad "auto restore (${out})"
[ "$(cat "${DIR}/bin/sui")" = "keep-me" ] \
  && ok "auto restore keeps binaries already here" || bad "auto restore clobbered binaries"
[ "$(ls "${DIR}"/backups/pre-change-*.tar.gz | wc -l)" -ge 2 ] \
  && ok "restore takes a pre-restore snapshot" || bad "pre-restore snapshot"
# Restoring the oldest of five: pruning must not delete the target.
touch -d "2026-01-01 00:00" "${AU_FILE}"
for d in 02 03 04; do
  touch -d "2026-${d}-01 00:00" "${DIR}/backups/pre-change-2026${d}01-000000.tar.gz"
done
printf 'PANEL_PORT=12095\nMARKER=current2\n' > "${STATE}"
out=$(printf 'y\n' | cmd_restore "${AU_FILE}" 2>&1); code=$?
[ "${code}" = "0" ] && [ -f "${AU_FILE}" ] && grep -Fqx 'MARKER=from-backup' "${STATE}" \
  && ok "oldest snapshot survives pre-restore pruning and restores" \
  || bad "oldest snapshot restore (${out})"
# Unsafe members never reach extraction.
python3 - "${TMP}" <<'PYEOF'
import io, sys, tarfile
tmp = sys.argv[1]
def make(name, member, data=b"x"):
    with tarfile.open(f"{tmp}/{name}.tar.gz", "w:gz") as tf:
        s = tarfile.TarInfo("state.env"); s.size = 3
        tf.addfile(s, io.BytesIO(b"A=1"))
        if data is not None:
            member.size = len(data); tf.addfile(member, io.BytesIO(data))
        else:
            tf.addfile(member)
make("evil-dotdot", tarfile.TarInfo("../evil"))
make("evil-abs", tarfile.TarInfo("/etc/evil"))
m = tarfile.TarInfo("link"); m.type = tarfile.SYMTYPE; m.linkname = "/etc"
make("evil-symlink", m, None)
m = tarfile.TarInfo("hard"); m.type = tarfile.LNKTYPE; m.linkname = "/etc/passwd"
make("evil-hardlink", m, None)
m = tarfile.TarInfo("dev"); m.type = tarfile.CHRTYPE; m.devmajor = 1; m.devminor = 3
make("evil-device", m, None)
make("evil-mixed", tarfile.TarInfo("sui-vpn/extra"))
PYEOF
for evil in dotdot abs symlink hardlink device mixed; do
  backup_layout "${TMP}/evil-${evil}.tar.gz" >/dev/null 2>&1 \
    && bad "unsafe backup accepted: ${evil}"
done
ok "absolute/.. /link/device/mixed backup members rejected"
printf 'MARKER=current\n' > "${STATE}"
out=$(printf 'y\n' | cmd_restore "${TMP}/evil-dotdot.tar.gz" 2>&1); code=$?
[ "${code}" != "0" ] && grep -Fqx 'MARKER=current' "${STATE}" \
  && ok "unsafe restore leaves current install untouched" || bad "unsafe restore"
# Extraction failure: services are restarted, not left stopped.
tar() { if [[ "$*" == *--no-same-owner* ]]; then return 1; else command tar "$@"; fi; }
: > "${TMP}/systemctl_calls"
out=$(printf 'y\n' | cmd_restore "${AU_FILE}" 2>&1); code=$?
unset -f tar
[ "${code}" != "0" ] && ok "extraction failure is fatal" || bad "extraction failure accepted"
check "extraction failure restarts services" "$(cat "${TMP}/systemctl_calls")" "systemctl restart sui-panel"
# Snapshot failure is a real failure, not a warning.
mkdir -p "${TMP}/snapfail"; DIR="${TMP}/snapfail"
STATE="${DIR}/state.env"; DBFILE="${DIR}/db/s-ui.db"
printf 'A=1\n' > "${STATE}"; touch "${DIR}/backups"
backup_before_change >/dev/null 2>&1 && bad "snapshot failure reported success" \
  || ok "backup_before_change failure returns non-zero"

# Cloudflare ownership: unknown fails closed, 404 is free.
CF_API="https://api.example.invalid/v4"; CF_ACCOUNT_ID="acct"; CF_API_TOKEN="example-credential-3"
CLIENT_UUID="11111111-1111-4111-8111-111111111111"
WORKER_CODE=404; GUARD_CODE=404; GUARD_BODY=""
KV_JSON='{"success":true,"result":[]}'; VERIFY_JSON='{"success":true}'
cf_api() {
  case "$2" in
    *"/user/tokens/verify"*) printf '%s' "${VERIFY_JSON}" ;;
    *) printf '%s' "${KV_JSON}" ;;
  esac
}
curl() {
  local url="" a
  url=$(curl_stub_url "$@")
  case "${url}" in
    *"values/server:id"*) printf '%s\n%s' "${GUARD_BODY}" "${GUARD_CODE}" ;;
    *"/workers/scripts/taken") printf '200' ;;
    *"/workers/scripts/"*) printf '%s' "${WORKER_CODE}" ;;
    *) printf '000' ;;
  esac
}
WORKER_CODE=404; names_free free-name && ok "404 worker + empty KV list is free" || bad "free names"
for c in 000 403 500 503; do
  WORKER_CODE=$c; names_free some-name; [ "$?" = "2" ] || bad "worker HTTP ${c} not unknown"
done
ok "worker 000/403/5xx is unknown, not free"
WORKER_CODE=404; KV_JSON='{"success":false,"errors":[{}]}'
names_free some-name; [ "$?" = "2" ] && ok "failed KV list is unknown" || bad "KV list failure"
KV_JSON=""; names_free some-name; [ "$?" = "2" ] && ok "empty KV response is unknown" || bad "KV empty"
KV_JSON='{"success":true,"result":[{"id":"n1","title":"some-name"}]}'
names_free some-name; [ "$?" = "1" ] && ok "existing KV title is taken" || bad "KV taken"
STATE="${TMP}/audit-state.env"
KV_JSON='{"success":true,"result":[]}'; WORKER_CODE=503
WORKER_NAME="some-name"; KV_TITLE="some-name"
ensure_unique_worker_names </dev/null >/dev/null 2>&1 \
  && bad "ensure_unique guessed during an outage" \
  || ok "ensure_unique fails closed on unknown"
WORKER_CODE=404; WORKER_NAME="taken"; KV_TITLE="taken"
ensure_unique_worker_names </dev/null >/dev/null 2>&1
[ "${WORKER_NAME}" = "taken-2" ] && ok "taken name still moves to the next free pair" \
  || bad "suggestion after taken (${WORKER_NAME})"
# Only the KV title taken: the corrected title is persisted too.
KV_JSON='{"success":true,"result":[{"id":"n1","title":"taken-kv"}]}'
WORKER_CODE=404; WORKER_NAME="free-name"; KV_TITLE="taken-kv"
printf 'KV_TITLE=taken-kv\n' > "${STATE}"
ensure_unique_worker_names </dev/null >/dev/null 2>&1
[ "${KV_TITLE}" = "free-name" ] && grep -Fqx 'KV_TITLE=free-name' "${STATE}" \
  && ok "KV-only correction is persisted" || bad "KV-only correction (${KV_TITLE})"
valid_worker_name "good-name_1" && ! valid_worker_name "bad name" \
  && ! valid_worker_name "1bad" && ! valid_worker_name 'a;b' \
  && ok "typed Worker/KV names are validated" || bad "worker name validation"
GUARD_CODE=404; guard_namespace_owner ns1 >/dev/null 2>&1 \
  && ok "guard: 404 namespace is free" || bad "guard 404"
for c in 000 403 500; do
  GUARD_CODE=$c; guard_namespace_owner ns1 >/dev/null 2>&1 && bad "guard accepted HTTP ${c}"
done
ok "guard fails closed on unknown owner"
GUARD_CODE=200; GUARD_BODY="${CLIENT_UUID}"
guard_namespace_owner ns1 >/dev/null 2>&1 && ok "guard: our namespace passes" || bad "guard own"
DBFILE="${PANEL_DB}"; KV_JSON='{"success":false}'
find_own_namespace >/dev/null 2>&1; [ "$?" = "2" ] \
  && ok "find_own_namespace: failed list is unknown, not none" || bad "find_own unknown"

# Token: verified before it is stored; a bad one changes nothing.
printf 'CF_API_TOKEN=example-credential-4\n' > "${STATE}"
CF_API_TOKEN="example-credential-5"; VERIFY_JSON='{"success":false}'
verify_cf_token >/dev/null 2>&1 && bad "bad token verified" || ok "bad token refused"
grep -Fqx 'CF_API_TOKEN=example-credential-4' "${STATE}" \
  && ok "bad token does not overwrite the stored one" || bad "bad token stored"
CF_API_TOKEN="example-credential-6"; VERIFY_JSON='{"success":true}'
verify_cf_token >/dev/null 2>&1 && grep -Fqx 'CF_API_TOKEN=example-credential-6' "${STATE}" \
  && ok "verified env token persisted" || bad "env token not persisted"

# panel-off reports honestly; panel-on restarts a stale origin.
PANEL_ACTIVE_RC=1; DISABLE_RC=0
systemctl() {
  case "$*" in
    "disable --now"*) return "${DISABLE_RC}" ;;
    *"is-active"*) return "${PANEL_ACTIVE_RC}" ;;
  esac
  return 0
}
out=$(cmd_panel_off 2>&1); check "panel-off confirms inactive" "${out}" "internet access is OFF"
PANEL_ACTIVE_RC=0
out=$(cmd_panel_off 2>&1); code=$?
[ "${code}" != "0" ] && ok "panel-off dies if still active" || bad "panel-off still active"
check "panel-off says still ON" "${out}" "still ON"
PANEL_ACTIVE_RC=1; DISABLE_RC=1
(cmd_panel_off) >/dev/null 2>&1 && bad "panel-off hid a disable failure" \
  || ok "panel-off dies on disable failure"
DIR="${TMP}/panelon"; mkdir -p "${DIR}" "${TMP}/proc/123"
DBFILE="${DIR}/no.db"; STATE="${DIR}/state.env"
TLOG="${DIR}/t.log"; PTLOG="${DIR}/p.log"; PROC_ROOT="${TMP}/proc"
PANEL_PORT=12095; PANEL_BASE_PATH="/example/"
printf 'Requesting new quick Tunnel\nhttps://old-example.trycloudflare.com\n' > "${PTLOG}"
printf 'cloudflared\0tunnel\0--url\0http://127.0.0.1:2095\0' > "${TMP}/proc/123/cmdline"
: > "${TMP}/systemctl_calls"
systemctl() {
  echo "systemctl $*" >> "${TMP}/systemctl_calls"
  case "$*" in
    *"show -p MainPID"*) echo 123 ;;
    "restart sui-panel-tunnel")
      printf 'Requesting new quick Tunnel\nhttps://new-example.trycloudflare.com\n' >> "${PTLOG}" ;;
  esac
  return 0
}
out=$(cmd_panel_on 2>&1)
check "panel-on restarts a stale-origin tunnel" "$(cat "${TMP}/systemctl_calls")" "systemctl restart sui-panel-tunnel"
check "panel-on shows the new URL" "${out}" "https://new-example.trycloudflare.com/example/"

# deploy-worker ships current scripts first; same-dir ship is fine.
DIR="${TMP}/ship-home"; BUNDLE_DIR="${TMP}/ship-bundle"
mkdir -p "${DIR}" "${BUNDLE_DIR}"
for f in sync.py sui_setup.py watchdog.py alerts.py doctor.py tar-progress.sh; do
  echo x > "${BUNDLE_DIR}/${f}"; echo old > "${DIR}/${f}"
done
echo "new-worker" > "${BUNDLE_DIR}/worker.js"; echo "old-worker" > "${DIR}/worker.js"
deploy_worker() { cat "${DIR}/worker.js" > "${TMP}/deployed-worker"; WORKER_URL="https://w.example.invalid"; }
cmd_deploy_worker >/dev/null 2>&1
[ "$(cat "${TMP}/deployed-worker")" = "new-worker" ] \
  && ok "deploy-worker ships runtime scripts first" || bad "deploy-worker stale worker.js"
BUNDLE_DIR="${DIR}"
ship_runtime_scripts && ok "ship from the install dir itself works" || bad "same-dir ship"

# update-sui: snapshot failure aborts; unhealthy panel rolls back.
BIN="${TMP}/upd2-bin"; DIR="${TMP}/upd2-home"; mkdir -p "${BIN}" "${DIR}"
DBFILE="${DIR}/no.db"; STATE="${DIR}/state.env"; SS_OUT=""
PANEL_PORT=12095; PANEL_BASE_PATH="/example/"; SUI_VERSION=""; LATEST_VER="1.7.0"
mk_fake_sui() { printf '#!/usr/bin/env bash\necho "s-ui %s"\n' "$1" > "${BIN}/sui"; chmod +x "${BIN}/sui"; }
download_sui() {
  echo downloaded >> "${TMP}/upd_calls"
  printf '#!/usr/bin/env bash\necho "s-ui 1.7.0"\n' > "${BIN}/sui.new"; chmod +x "${BIN}/sui.new"
}
systemctl() { echo "systemctl $*" >> "${TMP}/upd_calls"; return 0; }
PANEL_HTTP=200
curl() {
  local url="" a
  url=$(curl_stub_url "$@")
  case "${url}" in
    *api.github.com*) printf '{"tag_name":"v%s"}' "${LATEST_VER}" ;;
    *127.0.0.1*) printf '%s' "${PANEL_HTTP}" ;;
    *) printf '' ;;
  esac
}
mk_fake_sui "1.6.8"; : > "${TMP}/upd_calls"
backup_before_change() { return 1; }
out=$(cmd_update_sui </dev/null 2>&1); code=$?
[ "${code}" != "0" ] && ok "update-sui aborts when the snapshot fails" || bad "update snapshot failure"
check_not "snapshot failure downloads nothing" "$(cat "${TMP}/upd_calls")" "downloaded"
backup_before_change() { return 0; }
PANEL_HTTP=000; : > "${TMP}/upd_calls"
out=$(cmd_update_sui </dev/null 2>&1); code=$?
[ "${code}" != "0" ] && ok "unhealthy new panel is not a success" || bad "unhealthy update"
check "rollback is reported" "${out}" "rolled back to the previous s-ui"
[ "$(sui_version_of "$("${BIN}/sui" -v)")" = "1.6.8" ] \
  && ok "rollback restores the old binary" || bad "rollback binary"
PANEL_HTTP=200
out=$(cmd_update_sui </dev/null 2>&1); code=$?
[ "${code}" = "0" ] && [ "$(sui_version_of "$("${BIN}/sui" -v)")" = "1.7.0" ] \
  && ok "healthy new panel keeps the update" || bad "healthy update (${out})"

echo "---"
echo "install tests: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = "0" ]
