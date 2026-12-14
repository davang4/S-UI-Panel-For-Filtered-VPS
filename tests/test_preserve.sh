#!/usr/bin/env bash
# Subscription-address preservation: ordinary redeploy/alerts-style
# deploys, legacy and no-secret installs, lost state, Cloudflare
# outages, and restore must never invent a new address. All values
# below are obvious synthetic fixtures; Cloudflare is stubbed.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
assert() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

extract_fn() {
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { print; if ($0 ~ "\\}$") exit; on=1; next }
    on { print } on && /^}$/ { exit }' "${REPO}/install.sh"
}
FN="${TMP}/fns.sh"; : > "${FN}"
for fn in die cf_curl valid_port_value set_state db_recovery_state gen_state \
  load_db_ports resolve_worker_names random_name valid_subdomain \
  valid_worker_name prompt_worker_name current_subdomain put_subdomain \
  ask_keep_or_change_subdomain register_subdomain worker_name_taken \
  kv_title_taken names_free suggest_worker_names ensure_unique_worker_names \
  stored_ns_title kv_reuse_allowed server_code local_client_uuids \
  panel_sub_secret panel_sub_uri workers_dev_identity reconcile_sub_secret \
  local_client_name kv_namespace_id_by_title kv_get_value find_own_namespace \
  worker_own_namespace guard_namespace_owner configure_alert_cron \
  verify_cf_token deploy_worker set_panel_suburi backup_layout \
  validate_backup_db; do extract_fn "${fn}" >> "${FN}"; done
# shellcheck disable=SC1090
source "${FN}"

UUID="11111111-1111-4111-8111-111111111111"
DIR="${TMP}/sui-vpn"; STATE="${DIR}/state.env"; DBFILE="${DIR}/db/s-ui.db"
CF_API="https://api.example.invalid/v4"
TOKEN_LINK="https://example.invalid/token"
CALLS="${TMP}/calls"
load_state() { . "${STATE}"; }

curl_stub_url() {
  # The installer sends sensitive URLs as curl stdin config, never argv.
  case " $* " in
    *" -K - "*) sed -n 's/^url = "\(.*\)"$/\1/p' ;;
    *) local a url=""; for a in "$@"; do case "${a}" in http://*|https://*) url="${a}" ;; esac; done; printf '%s' "${url}" ;;
  esac
}
systemctl() { :; }

cf_api() {
  echo "cf_api $1 $2" >> "${CALLS}"
  case "$1 $2" in
    *"/user/tokens/verify"*) printf '%s' '{"success":true}' ;;
    *"/storage/kv/namespaces?per_page=100"*) printf '%s' "${KV_LIST}" ;;
    "POST "*"/storage/kv/namespaces") printf '%s' '{"success":true,"result":{"id":"ns-created"}}' ;;
    *) printf '%s' '{"success":true,"result":{}}' ;;
  esac
}
curl() {
  local url="" a
  url=$(curl_stub_url "$@")
  echo "curl-argv $*" >> "${CALLS}"; echo "curl ${url}" >> "${CALLS}"
  case "${url}" in
    *"/workers/subdomain")
      if [ "${SUBDOMAIN_CODE}" = "200" ]; then
        printf '{"success":true,"result":{"subdomain":"example-sub"}}\n200'
      else printf '{"success":false}\n%s' "${SUBDOMAIN_CODE}"; fi ;;
    *"/values/server:id") printf '%s\n%s' "${SERVER_ID}" "${SERVER_ID_CODE}" ;;
    *"/values/server:code") printf '\n404' ;;
    *"/storage/kv/namespaces/ns-"*)
      if [ "${NS_CODE}" = "200" ]; then
        printf '{"success":true,"result":{"title":"%s"}}\n200' "${NS_TITLE}"
      else printf '{"success":false}\n%s' "${NS_CODE}"; fi ;;
    *"/workers/scripts/"*)
      for a in "$@"; do
        case "${a}" in metadata=@*) a="${a#metadata=@}"; cp "${a%%;*}" "${TMP}/meta.json" ;; esac
      done
      printf '%s' '{"success":true}' ;;
    *) printf '000' ;;
  esac
}

make_db() { # make_db SUBURI
  mkdir -p "${DIR}/db"
  SUBURI="$1" UUID="${UUID}" python3 - "${DBFILE}" <<'PYEOF'
import json, os, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE clients (name TEXT, config TEXT)")
con.execute("INSERT INTO clients VALUES (?,?)", ("client-one",
    json.dumps({"vless": {"uuid": os.environ["UUID"]}})))
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.executemany("INSERT INTO settings VALUES (?,?)",
    [("subURI", os.environ["SUBURI"]), ("webPath", "/example/"),
     ("webPort", "12095"), ("subPort", "12096")])
con.execute("CREATE TABLE inbounds (tag TEXT, enable INTEGER, options TEXT)")
con.execute("INSERT INTO inbounds VALUES (?,?,?)", ("vless-ws-tunnel", 1,
    json.dumps({"listen_port": 11087,
                "transport": {"type": "ws", "path": "/example-ws"}})))
con.commit(); con.close()
PYEOF
}
setup() { # setup SUBURI ; state written by caller afterwards
  rm -rf "${DIR}"; mkdir -p "${DIR}"
  cp "${REPO}/alerts.py" "${DIR}/alerts.py"; echo '// worker' > "${DIR}/worker.js"
  make_db "$1"; : > "${CALLS}"; rm -f "${TMP}/meta.json"
  WORKER_NAME_REQ=""; KV_TITLE_REQ=""; CF_API_TOKEN_REQ=""; CF_ACCOUNT_ID_REQ=""
  WORKER_NAME=""; KV_TITLE=""; WORKER_URL=""; KV_NAMESPACE_ID=""; CLIENT_NAME=""
  SERVER_CODE=""; SUB_SECRET=""; FRESH_DEPLOY=0; CURRENT_SUBDOMAIN=""
  SUBDOMAIN_CODE=200; NS_CODE=200; NS_TITLE="example-kv"
  SERVER_ID="${UUID}"; SERVER_ID_CODE=200
  KV_LIST='{"success":true,"result":[{"id":"ns-example","title":"example-kv"}]}'
}
base_state() {
  cat > "${STATE}" <<EOF
CLIENT_UUID=${UUID}
CLIENT_NAME=client-one
PANEL_BASE_PATH=/example/
CF_API_TOKEN=example-credential
CF_ACCOUNT_ID=example-account
EOF
}
db_uri() { panel_sub_uri; }

# 1. Stored install (alerts setup/off and deploy-worker share this
# path): same Worker, KV id/title, secret, URL and subURI.
URI="https://example-worker.example-sub.workers.dev/sub/example-secret-0000/"
setup "${URI}"; base_state
cat >> "${STATE}" <<'EOF'
SUB_SECRET=example-secret-0000
WORKER_NAME=example-worker
KV_TITLE=example-kv
KV_NAMESPACE_ID=ns-example
WORKER_URL=https://example-worker.example-sub.workers.dev
EOF
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "stored deploy succeeds" '[ "${rc}" = 0 ]'
assert "stored Worker name uploaded" 'grep -q "workers/scripts/example-worker" "${CALLS}"'
assert "no KV create or subdomain change" '! grep -qE "cf_api (POST .*/storage/kv/namespaces$|PUT .*/workers/subdomain)" "${CALLS}"'
assert "metadata keeps KV id and secret" 'python3 -c "
import json,sys
b={x[\"name\"]:x for x in json.load(open(sys.argv[1]))[\"bindings\"]}
assert b[\"SUB_KV\"][\"namespace_id\"]==\"ns-example\"
assert b[\"SUB_SECRET\"][\"text\"]==\"example-secret-0000\"" "${TMP}/meta.json"'
assert "subURI unchanged" '[ "$(db_uri)" = "${URI}" ]'
assert "state identity unchanged" 'grep -Fqx "WORKER_NAME=example-worker" "${STATE}" && grep -Fqx "KV_NAMESPACE_ID=ns-example" "${STATE}" && grep -Fqx "SUB_SECRET=example-secret-0000" "${STATE}"'

# Alerts on, then off: only alert bindings change.
cat > "${DIR}/alerts.json" <<'EOF'
{"enabled": true, "label": "example", "telegram_token": "example-credential", "telegram_chat_id": "123"}
EOF
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "alerts-on deploy keeps address" '[ "${rc}" = 0 ] && [ "$(db_uri)" = "${URI}" ] && grep -q ALERTS_ENABLED "${TMP}/meta.json"'
python3 "${DIR}/alerts.py" off >/dev/null
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "alerts-off deploy keeps address, drops alerts" '[ "${rc}" = 0 ] && [ "$(db_uri)" = "${URI}" ] && ! grep -q ALERTS_ENABLED "${TMP}/meta.json"'

# 2. Legacy no-secret install, no SUB_SECRET line, hostile ambient env.
URI="https://example-worker.example-sub.workers.dev/sub/"
setup "${URI}"; base_state
cat >> "${STATE}" <<'EOF'
WORKER_NAME=example-worker
KV_TITLE=example-kv
KV_NAMESPACE_ID=ns-example
WORKER_URL=https://example-worker.example-sub.workers.dev
EOF
SUB_SECRET="ambient-example-secret"
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "no-secret deploy succeeds plain" '[ "${rc}" = 0 ] && [ "$(db_uri)" = "${URI}" ]'
assert "no-secret Worker has no secret binding" '! grep -q SUB_SECRET "${TMP}/meta.json" && grep -Fqx "SUB_SECRET=" "${STATE}"'

# 3. Transient subdomain failure never registers a replacement.
SUBDOMAIN_CODE=503; : > "${CALLS}"
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "subdomain outage fails closed" '[ "${rc}" != 0 ] && [ "$(db_uri)" = "${URI}" ] && ! grep -q "cf_api PUT .*/workers/subdomain" "${CALLS}"'
# Proven-gone subdomain on an existing install also needs the explicit
# change command, not a silent random registration.
SUBDOMAIN_CODE=404; : > "${CALLS}"
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "gone subdomain is not silently replaced" '[ "${rc}" != 0 ] && ! grep -q "cf_api PUT .*/workers/subdomain" "${CALLS}"'
SUBDOMAIN_CODE=200

# 4. KV verification/list outages never move or duplicate the namespace.
NS_CODE=503; : > "${CALLS}"
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "KV verify outage fails before upload" '[ "${rc}" != 0 ] && ! grep -q "workers/scripts/example-worker" "${CALLS}"'
NS_CODE=200
sed -i '/^KV_NAMESPACE_ID=/d' "${STATE}"; KV_LIST='{"success":false}'; : > "${CALLS}"
KV_NAMESPACE_ID=""
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "KV list outage creates no duplicate" '[ "${rc}" != 0 ] && ! grep -qE "cf_api POST .*/storage/kv/namespaces$" "${CALLS}"'

# 5. Failed self-recognition stores no fallback names for the next run.
URI="https://example-worker.example-sub.workers.dev/sub/example-secret-0000/"
setup "${URI}"; base_state; echo 'SUB_SECRET=example-secret-0000' >> "${STATE}"
KV_LIST='{"success":false}'
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "failed recognition persists no default names" '[ "${rc}" != 0 ] && ! grep -q "^WORKER_NAME=" "${STATE}"'

# 6. Adoption: KV title may differ from the Worker in the subURI.
setup "${URI}"; base_state; echo 'SUB_SECRET=example-secret-0000' >> "${STATE}"
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "adoption keeps Worker name from subURI" '[ "${rc}" = 0 ] && grep -Fqx "WORKER_NAME=example-worker" "${STATE}" && grep -Fqx "KV_TITLE=example-kv" "${STATE}" && [ "$(db_uri)" = "${URI}" ]'

# 7. Legacy namespace with no server:id stamp: subURI still wins.
setup "${URI}"; base_state
SERVER_ID=""; SERVER_ID_CODE=404; NS_TITLE="example-worker"
KV_LIST='{"success":true,"result":[{"id":"ns-example","title":"example-worker"}]}'
deploy_worker >"${TMP}/out" 2>&1; rc=$?
assert "unstamped legacy address recovered, not reinvented" '[ "${rc}" = 0 ] && grep -Fqx "WORKER_NAME=example-worker" "${STATE}" && grep -Fqx "SUB_SECRET=example-secret-0000" "${STATE}" && [ "$(db_uri)" = "${URI}" ]'

# 8. Lost state.env: DB identity reused (secret and no-secret); a fresh
# SUB_SECRET set-but-empty really means no secret.
for uri in "https://example-worker.example-sub.workers.dev/sub/example-secret-0000/" \
           "https://example-worker.example-sub.workers.dev/sub/"; do
  setup "${uri}"; PANEL_PORT=12095; SUB_PORT=12096; IN_PORT=11087
  gen_state >"${TMP}/out" 2>&1
  assert "lost state reuses client/WS/panel path" 'grep -Fqx "CLIENT_UUID=${UUID}" "${STATE}" && grep -Fqx "CLIENT_NAME=client-one" "${STATE}" && grep -Fqx "WS_PATH=/example-ws" "${STATE}" && grep -Fqx "PANEL_BASE_PATH=/example/" "${STATE}"'
done
assert "lost no-secret state stays no-secret" 'grep -Fqx "SUB_SECRET=" "${STATE}"'
setup ""; rm -f "${DBFILE}"; PANEL_PORT=12095; SUB_PORT=12096; IN_PORT=11087
( SUB_SECRET=""; gen_state >/dev/null 2>&1 )
assert "fresh empty SUB_SECRET is honoured" 'grep -Fqx "SUB_SECRET=" "${STATE}"'

# 9. Restore: state-only backup refused over an existing panel.
setup "${URI}"
mkdir -p "${TMP}/bk"; printf 'A=1\n' > "${TMP}/bk/state.env"
tar czf "${TMP}/state-only.tar.gz" -C "${TMP}/bk" state.env
( validate_backup_db "${TMP}/state-only.tar.gz" auto ) >"${TMP}/out" 2>&1; rc=$?
assert "DB-less restore over live panel refused" '[ "${rc}" != 0 ] && grep -q "no s-ui database" "${TMP}/out"'

echo "---"
echo "preserve tests: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = "0" ]
