#!/usr/bin/env bash
# Existing-install port reconciliation regression tests.
# Generic ports only; no server, network, root, or real systemd.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (missing: $3)"; fi; }

extract_fn() {
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { print; if ($0 ~ "\\}$") exit; on=1; next }
    on { print }
    on && /^}$/ { exit }
  ' "${REPO}/install.sh"
}
FN_TMP="${TMP}/fns.sh"; : > "${FN_TMP}"
for fn in die write_unit_file _upgrade_mark sync_or_defer valid_port_value load_state set_state load_db_ports \
          runtime_files_list atomic_copy ship_runtime_scripts unit_file_state panel_tunnel_disabled \
          running_tunnel_origin ensure_tunnel_service \
          reconcile_existing_install fix_db_bindings runtime_scripts_current write_logrotate write_units backup_layout validate_backup_db \
          _url_from_log tunnel_url panel_tunnel_url wait_url wait_panel_url \
          ensure_reconciled_tunnels; do
  extract_fn "${fn}" >> "${FN_TMP}"
done
# shellcheck disable=SC1090
source "${FN_TMP}"

DIR="${TMP}/sui-vpn"; BIN="${DIR}/bin"; BUNDLE_DIR="${TMP}/bundle"
mkdir -p "${DIR}/db" "${BIN}" "${BUNDLE_DIR}" "${TMP}/proc/123"
STATE="${DIR}/state.env"; DBFILE="${DIR}/db/s-ui.db"
TLOG="${DIR}/tunnel.log"; PTLOG="${DIR}/panel-tunnel.log"
PANEL_UNIT="${TMP}/sui-panel.service"; TUN_UNIT="${TMP}/sui-tunnel.service"
PANEL_TUN_UNIT="${TMP}/sui-panel-tunnel.service"; SYNC_UNIT="${TMP}/sui-sync.service"
TIMER_UNIT="${TMP}/sui-sync.timer"; PATH_UNIT="${TMP}/sui-sync.path"
WATCHDOG_UNIT="${TMP}/sui-watchdog.service"; WATCHDOG_TIMER_UNIT="${TMP}/sui-watchdog.timer"
PROC_ROOT="${TMP}/proc"
LOGROTATE_FILE="${TMP}/logrotate.d/sui-vpn"
DB_PANEL_PORT=0; DB_SUB_PORT=0; DB_IN_PORT=0
touch "${DIR}/watchdog.py"

make_db() {
  rm -f "${DBFILE}"
  python3 - "${DBFILE}" "$1" <<'PYEOF'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.executemany("INSERT INTO settings VALUES (?,?)",
                [("webPort", "18095"), ("subPort", "18096")])
con.execute("""CREATE TABLE inbounds
  (id INTEGER, type TEXT, tag TEXT, enable INTEGER, tls_id INTEGER,
   addrs TEXT, out_json TEXT, options TEXT)""")
options = sys.argv[2]
if options == "good":
    options = json.dumps({"listen": "127.0.0.1", "listen_port": 18087,
                          "transport": {"type": "ws", "path": "/example-ws"}})
con.execute("INSERT INTO inbounds VALUES (1,'vless','vless-ws-tunnel',1,0,'','',?)",
            (options,))
con.commit(); con.close()
PYEOF
}

CALLS="${TMP}/systemctl.calls"; : > "${CALLS}"
SYSTEMCTL_ACTIVE=1; PANEL_DISABLED=0
systemctl() {
  echo "systemctl $*" >> "${CALLS}"
  case "$*" in
    *"show -p MainPID"*) echo 123 ;;
    *"show -p UnitFileState --value sui-panel-tunnel"*)
      if [ "${PANEL_DISABLED}" = "1" ]; then echo disabled; else echo enabled; fi ;;
    *"show -p UnitFileState"*) echo enabled ;;
    *"is-active"*) [ "${SYSTEMCTL_ACTIVE}" = "1" ] || return 1 ;;
    "restart sui-tunnel")
      printf 'Requesting new quick Tunnel\nhttps://new-example.trycloudflare.com\n' >> "${TLOG}" ;;
  esac
  return 0
}

# State has PANEL_PORT (the old code skipped the DB entirely) and a wrong
# default-looking inbound port. The DB must win for all three.
make_db good
printf 'PANEL_PORT=18095\nSUB_PORT=18096\nIN_PORT=10087\nPANEL_BASE_PATH=/example/\n' > "${STATE}"
PANEL_PORT=2095; SUB_PORT=2096; IN_PORT=10087
load_state
load_db_ports >/dev/null
[ "${PANEL_PORT}/${SUB_PORT}/${IN_PORT}" = "18095/18096/18087" ] \
  && ok "real schema: DB wins over state with PANEL_PORT and wrong IN_PORT" \
  || bad "real schema reconciliation (${PANEL_PORT}/${SUB_PORT}/${IN_PORT})"

# Missing IN_PORT is the same truth, not a default.
printf 'PANEL_PORT=18095\nSUB_PORT=18096\n' > "${STATE}"
PANEL_PORT=2095; SUB_PORT=2096; IN_PORT=10087
DB_PANEL_PORT=0; DB_SUB_PORT=0; DB_IN_PORT=0
load_state; load_db_ports >/dev/null
[ "${IN_PORT}" = "18087" ] && ok "missing IN_PORT comes from DB" \
  || bad "missing IN_PORT (${IN_PORT})"

# Reboot simulation: what systemd would read from disk equals the DB.
set_state PANEL_PORT "${PANEL_PORT}"; set_state SUB_PORT "${SUB_PORT}"; set_state IN_PORT "${IN_PORT}"
write_units
check "state carries reconciled inbound" "$(cat "${STATE}")" "IN_PORT=18087"
check "generated VPN unit equals DB inbound" "$(cat "${TUN_UNIT}")" "http://127.0.0.1:18087"
check "generated panel unit equals DB panel" "$(cat "${PANEL_TUN_UNIT}")" "http://127.0.0.1:18095"
check "watchdog is low priority" "$(cat "${WATCHDOG_UNIT}")" "Nice=10"
check "watchdog has a hard runtime bound" "$(cat "${WATCHDOG_UNIT}")" "TimeoutStartSec=240"
check "watchdog timer is two minutes" "$(cat "${WATCHDOG_TIMER_UNIT}")" "OnUnitActiveSec=2min"

# A running cloudflared on the stale origin is restarted, and only it.
printf 'cloudflared\0tunnel\0--url\0http://127.0.0.1:10087\0' > "${TMP}/proc/123/cmdline"
: > "${CALLS}"
ensure_tunnel_service sui-tunnel 18087 VPN >/dev/null
check "stale running origin restarts VPN tunnel" "$(cat "${CALLS}")" "systemctl restart sui-tunnel"
if [[ "$(cat "${CALLS}")" == *"restart sui-panel"* ]]; then
  bad "stale VPN origin must not restart panel"
else
  ok "stale VPN origin does not restart panel"
fi

# Correct running origin: no hostname churn.
printf 'cloudflared\0tunnel\0--url\0http://127.0.0.1:18087\0' > "${TMP}/proc/123/cmdline"
: > "${CALLS}"
ensure_tunnel_service sui-tunnel 18087 VPN >/dev/null
if [[ "$(cat "${CALLS}")" == *"restart sui-tunnel"* ]]; then
  bad "correct running origin restarted"
else
  ok "correct running origin is left alone"
fi

# Present but unparseable inbound stops; it never invents 10087.
make_db 'not-json'
out=$( (load_db_ports) 2>&1 ); code=$?
[ "${code}" != "0" ] && ok "unparseable existing inbound stops" \
  || bad "unparseable existing inbound was accepted"
check "unparseable inbound error is clear" "${out}" "unparseable options"

# Already-latest helper: proven stale VPN only, panel-off respected,
# changed hostname waited for, one sync.
printf 'Requesting new quick Tunnel\nhttps://old-example.trycloudflare.com\n' > "${TLOG}"
printf 'cloudflared\0tunnel\0--url\0http://127.0.0.1:10087\0' > "${TMP}/proc/123/cmdline"
echo "open('${TMP}/sync.marker', 'w').write('synced')" > "${DIR}/sync.py"
PANEL_DISABLED=1; : > "${CALLS}"
ensure_reconciled_tunnels >/dev/null
check "already-latest helper restarts stale VPN" "$(cat "${CALLS}")" "systemctl restart sui-tunnel"
if [[ "$(cat "${CALLS}")" == *"restart sui-panel-tunnel"* ]]; then
  bad "already-latest helper resurrected panel-off"
else
  ok "already-latest helper respects panel-off"
fi
[ -f "${TMP}/sync.marker" ] && ok "changed hostname is synced once" || bad "changed hostname was not synced"
PANEL_DISABLED=0; SYSTEMCTL_ACTIVE=0; : > "${CALLS}"
ensure_tunnel_service sui-tunnel 18087 VPN stale-only
if [[ "$(cat "${CALLS}")" == *"enable --now"* ]]; then
  bad "stale-only started an inactive tunnel"
else
  ok "stale-only leaves an inactive tunnel alone"
fi
SYSTEMCTL_ACTIVE=1

# Restore pre-validation: good DB passes, corrupt DB stops before replace.
make_db good
mkdir -p "${TMP}/backup/sui-vpn/db"
cp "${DBFILE}" "${TMP}/backup/sui-vpn/db/s-ui.db"
printf 'PANEL_PORT=18095\n' > "${TMP}/backup/sui-vpn/state.env"
tar czf "${TMP}/good.tar.gz" -C "${TMP}/backup" sui-vpn
(validate_backup_db "${TMP}/good.tar.gz") \
  && ok "restore pre-validation accepts a readable DB" \
  || bad "restore pre-validation rejected a readable DB"
printf 'not a sqlite database' > "${TMP}/backup/sui-vpn/db/s-ui.db"
tar czf "${TMP}/corrupt.tar.gz" -C "${TMP}/backup" sui-vpn
out=$( (validate_backup_db "${TMP}/corrupt.tar.gz") 2>&1 ); code=$?
[ "${code}" != "0" ] && ok "restore pre-validation stops a corrupt DB" \
  || bad "restore pre-validation accepted a corrupt DB"
check "corrupt backup leaves current install untouched" "${out}" "current install untouched"


# Bindings: a drifted DB is put back to localhost + the state secret
# path, a running panel is restarted once, a correct DB is left alone.
make_db good
python3 - "${DBFILE}" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.executemany("INSERT INTO settings VALUES (?,?)",
                [("webListen", "0.0.0.0"), ("subListen", ""),
                 ("webPath", "/app/")])
con.commit(); con.close()
PYEOF
printf 'PANEL_PORT=18095\nSUB_PORT=18096\nIN_PORT=18087\nPANEL_BASE_PATH=/example/\n' > "${STATE}"
PANEL_BASE_PATH="/example/"; DB_PANEL_PORT=0; DB_SUB_PORT=0; DB_IN_PORT=0
SYSTEMCTL_ACTIVE=1; : > "${CALLS}"
reconcile_existing_install >/dev/null
db_settings=$(python3 -c "
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
print(dict(con.execute(\"SELECT key,value FROM settings WHERE key IN ('webListen','subListen','webPath')\")))
" "${DBFILE}")
check "webListen fixed to localhost" "${db_settings}" "'webListen': '127.0.0.1'"
check "subListen fixed to localhost" "${db_settings}" "'subListen': '127.0.0.1'"
check "webPath pushed from state, reset /app/ not adopted" "${db_settings}" "'webPath': '/example/'"
check "binding fix restarts the running panel" "$(cat "${CALLS}")" "systemctl restart sui-panel"
: > "${CALLS}"
reconcile_existing_install >/dev/null
if [[ "$(cat "${CALLS}")" == *"restart sui-panel"* ]]; then
  bad "correct bindings restarted the panel"
else
  ok "correct bindings are a no-op"
fi
# No secret path in state: listens still fixed, webPath untouched.
python3 - "${DBFILE}" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("UPDATE settings SET value='0.0.0.0' WHERE key='webListen'")
con.commit(); con.close()
PYEOF
PANEL_BASE_PATH=""
fix_db_bindings >/dev/null
db_settings=$(python3 -c "
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
print(dict(con.execute(\"SELECT key,value FROM settings WHERE key IN ('webListen','webPath')\")))
" "${DBFILE}")
check "listens fixed without a state path" "${db_settings}" "'webListen': '127.0.0.1'"
check "webPath untouched without a state path" "${db_settings}" "'webPath': '/example/'"

# Restore pre-validation also knows the auto (no-prefix) layout.
PANEL_BASE_PATH="/example/"
mkdir -p "${TMP}/auto-backup/db"
cp "${DBFILE}" "${TMP}/auto-backup/db/s-ui.db"
printf 'PANEL_PORT=18095\n' > "${TMP}/auto-backup/state.env"
tar czf "${TMP}/auto-good.tar.gz" -C "${TMP}/auto-backup" state.env db/s-ui.db
[ "$(backup_layout "${TMP}/auto-good.tar.gz")" = "auto" ] \
  && ok "auto layout detected" || bad "auto layout detection"
(validate_backup_db "${TMP}/auto-good.tar.gz") \
  && ok "auto backup DB pre-validated" || bad "auto backup DB rejected"
printf 'not a sqlite database' > "${TMP}/auto-backup/db/s-ui.db"
tar czf "${TMP}/auto-corrupt.tar.gz" -C "${TMP}/auto-backup" state.env db/s-ui.db
out=$( (validate_backup_db "${TMP}/auto-corrupt.tar.gz") 2>&1 ); code=$?
[ "${code}" != "0" ] && ok "corrupt auto backup DB stops the restore" \
  || bad "corrupt auto backup accepted"

# Live s-ui stores JSON (and may carry settings) as SQLite BLOBs: bytes
# must reconcile exactly like TEXT, and correct BLOB bindings are a no-op.
make_db good
python3 - "${DBFILE}" <<'PYEOF'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("UPDATE settings SET value=? WHERE key='webPort'",
            (sqlite3.Binary(b"18095"),))
con.execute("UPDATE inbounds SET options=?",
            (sqlite3.Binary(json.dumps(
                {"listen": "127.0.0.1", "listen_port": 18087,
                 "transport": {"type": "ws", "path": "/example-ws"}}).encode()),))
con.executemany("INSERT OR REPLACE INTO settings VALUES (?,?)",
                [(k, sqlite3.Binary(v.encode())) for k, v in
                 (("webListen", "127.0.0.1"), ("subListen", "127.0.0.1"),
                  ("webPath", "/example/"))])
assert con.execute("SELECT typeof(options) FROM inbounds").fetchone()[0] == "blob"
con.commit(); con.close()
PYEOF
PANEL_PORT=2095; SUB_PORT=2096; IN_PORT=10087; PANEL_BASE_PATH="/example/"
DB_PANEL_PORT=0; DB_SUB_PORT=0; DB_IN_PORT=0
load_db_ports >/dev/null
[ "${PANEL_PORT}/${SUB_PORT}/${IN_PORT}" = "18095/18096/18087" ] \
  && ok "BLOB options/settings ports reconcile" \
  || bad "BLOB reconciliation (${PANEL_PORT}/${SUB_PORT}/${IN_PORT})"
: > "${CALLS}"
fix_db_bindings >/dev/null
if [[ "$(cat "${CALLS}")" == *"restart sui-panel"* ]]; then
  bad "correct BLOB bindings restarted the panel"
else
  ok "correct BLOB bindings are a no-op"
fi

echo "---"
echo "reconcile tests: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = "0" ]
