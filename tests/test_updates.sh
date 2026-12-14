#!/usr/bin/env bash
# Tests for the repository update policy (docs/LEAKS_AND_UPDATES.md):
# every maintenance change checks s-ui + cloudflared, a failed check
# never breaks a working install, cloudflared is SHA-256 verified with
# rollback, and no address/secret state is touched. Stubs only.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
extract_fn() {
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { print; if ($0 ~ "\\}$") exit; on=1; next }
    on { print } on && /^}$/ { exit }' "${REPO}/install.sh"
}
FN="${TMP}/fns.sh"; : > "${FN}"
for fn in die http_code acquire_maintenance_lock release_maintenance_lock _upgrade_mark sync_or_defer sui_version_of sui_version_major latest_sui_version version_gt \
          replace_binary confirm_sui_update tunnel_answers cloudflared_release_info download_cloudflared \
          update_cloudflared_binary check_and_update_binaries \
          update_sui_binary _url_from_log tunnel_url panel_tunnel_url \
          wait_url wait_panel_url vpn_healthy_code cmd_sync_now; do
  extract_fn "${fn}" >> "${FN}"
done
# shellcheck disable=SC1090
source "${FN}"

DIR="${TMP}/sui-vpn"; BIN="${DIR}/bin"; mkdir -p "${BIN}"
TLOG="${DIR}/tunnel.log"; PTLOG="${DIR}/panel-tunnel.log"
PANEL_PORT=12095; IN_PORT=11087; PANEL_BASE_PATH="/example/"
CFD_VERSION_REQ=""; SUI_VERSION=""
printf 'WORKER_URL=https://example-worker.example.workers.dev\nSUB_SECRET=example-secret\n' > "${DIR}/state.env"
printf 'import pathlib\npathlib.Path(__file__).with_name("synced").write_text("1")\n' > "${DIR}/sync.py"
printf 'Requesting new quick Tunnel\nhttps://old-vpn.trycloudflare.com\n' > "${TLOG}"
printf 'Requesting new quick Tunnel\nhttps://old-panel.trycloudflare.com\n' > "${PTLOG}"
sleep() { :; }

curl_stub_url() {
  # The installer sends sensitive URLs as curl stdin config, never argv.
  case " $* " in
    *" -K - "*) sed -n 's/^url = "\(.*\)"$/\1/p' ;;
    *) local a url=""; for a in "$@"; do case "${a}" in http://*|https://*) url="${a}" ;; esac; done; printf '%s' "${url}" ;;
  esac
}
panel_port_squatter() { return 1; }
ensure_reconciled_tunnels() { :; }
reconcile_existing_install() { echo reconciled >> "${TMP}/calls"; }
need_root() { :; }
load_state() { :; }
backup_before_change() { :; }
wait_panel() { return 0; }
download_sui() { echo downloaded >> "${TMP}/calls"; return 1; }

mk_cfd() { printf '#!/bin/sh\necho "cloudflared version %s"\n' "$1" > "${BIN}/cloudflared"; chmod +x "${BIN}/cloudflared"; }
NEW_BODY='#!/bin/sh
echo "cloudflared version 2026.12.1"
'
CFD_SHA=$(printf '%s' "${NEW_BODY}" | sha256sum | awk '{print $1}')
API_DOWN=0; SUI_LATEST=""; TUNNEL_CODE=404; VPN_UP=1; PANEL_UP=0; N=0
systemctl() {
  echo "systemctl $*" >> "${TMP}/calls"
  case "$*" in
    "is-active --quiet sui-tunnel") [ "${VPN_UP}" = "1" ] ;;
    "is-active --quiet sui-panel-tunnel") [ "${PANEL_UP}" = "1" ] ;;
    "restart sui-tunnel")
      N=$((N+1)); printf 'Requesting new quick Tunnel\nhttps://vpn-%s.trycloudflare.com\n' "${N}" >> "${TLOG}" ;;
    "restart sui-panel-tunnel")
      N=$((N+1)); printf 'Requesting new quick Tunnel\nhttps://panel-%s.trycloudflare.com\n' "${N}" >> "${PTLOG}" ;;
    *) return 0 ;;
  esac
}
curl() {
  local out="" prev="" url a; url=$(curl_stub_url "$@")
  for a in "$@"; do [ "${prev}" = "-o" ] && out="${a}"; prev="${a}"; done
  case "${url}" in
    *api.github.com/repos/cloudflare/*)
      [ "${API_DOWN}" = "1" ] && return 1
      printf '{"tag_name":"2026.12.1","assets":[{"name":"cloudflared-linux-amd64","digest":"sha256:%s"}],"body":""}' "${CFD_SHA}" ;;
    *api.github.com/repos/alireza0/*)
      [ -n "${SUI_LATEST}" ] && printf '{"tag_name":"v%s"}' "${SUI_LATEST}" || return 1 ;;
    *releases/download/*) printf '%s' "${NEW_BODY}" > "${out}" ;;
    *trycloudflare.com/*) printf '%s' "${TUNNEL_CODE}" ;;
    *) printf '000' ;;
  esac
}

# Verified update: running VPN tunnel restarted + synced, panel-off stays
# down, old binary kept, state (address/secret) byte-identical.
mk_cfd 2026.11.2; : > "${TMP}/calls"; rm -f "${DIR}/synced"
before=$(sha256sum "${DIR}/state.env")
update_cloudflared_binary >/dev/null 2>&1 && ok "cloudflared update succeeds" || bad "cloudflared update"
"${BIN}/cloudflared" --version | grep -q 2026.12.1 && ok "new cloudflared in place" || bad "new binary"
ls "${BIN}"/cloudflared.bak-* >/dev/null 2>&1 && ok "old cloudflared kept" || bad "backup binary"
grep -q "restart sui-tunnel" "${TMP}/calls" && ! grep -q "restart sui-panel-tunnel" "${TMP}/calls" \
  && ok "only running tunnels restarted (panel-off respected)" || bad "tunnel restarts"
[ -f "${DIR}/synced" ] && ok "rotated hostname synced to KV" || bad "sync after update"
[ "$(sha256sum "${DIR}/state.env")" = "${before}" ] \
  && ok "subscription address/secret state untouched" || bad "state changed"

# Already latest: no download, no restart.
: > "${TMP}/calls"
out=$(update_cloudflared_binary 2>&1)
case "${out}" in *"already at version"*) ok "already latest is a no-op" ;; *) bad "already latest (${out})" ;; esac
grep -q restart "${TMP}/calls" && bad "already latest restarted a tunnel" || ok "already latest restarts nothing"

# Failed check: working binary kept, and the incidental wrapper still
# lets the operator's command continue.
API_DOWN=1; mk_cfd 2026.11.2
update_cloudflared_binary >/dev/null 2>&1 && bad "API-down update claimed success" \
  || ok "failed cloudflared check fails that half only"
"${BIN}/cloudflared" --version | grep -q 2026.11.2 && ok "working binary kept" || bad "binary lost"
printf '#!/bin/sh\necho "s-ui 1.6.8"\n' > "${BIN}/sui"; chmod +x "${BIN}/sui"
: > "${TMP}/calls"
check_and_update_binaries >/dev/null 2>&1 \
  && ok "failed update checks do not break the command" || bad "wrapper failed"
grep -q downloaded "${TMP}/calls" && bad "best-effort s-ui downloaded on a failed check" \
  || ok "best-effort s-ui downloads nothing when the check is down"
API_DOWN=0

# Unhealthy restarted tunnel: old binary back, tunnels restarted, synced.
TUNNEL_CODE=502; mk_cfd 2026.11.2; : > "${TMP}/calls"; rm -f "${DIR}/synced"
update_cloudflared_binary >/dev/null 2>&1 && bad "unhealthy tunnel accepted" \
  || ok "unhealthy cloudflared update is not a success"
"${BIN}/cloudflared" --version | grep -q 2026.11.2 && ok "rollback restores old cloudflared" || bad "rollback binary"
[ "$(grep -c 'restart sui-tunnel' "${TMP}/calls")" = "2" ] && [ -f "${DIR}/synced" ] \
  && ok "rollback restarts and syncs again" || bad "rollback restart/sync"
TUNNEL_CODE=404

# Installed-newer is never downgraded without an explicit pin.
mk_cfd 2027.1.1; : > "${TMP}/calls"
update_cloudflared_binary >/dev/null 2>&1
"${BIN}/cloudflared" --version | grep -q 2027.1.1 && ok "no silent downgrade" || bad "downgraded"

# The policy is wired into every maintenance change, and into nothing
# read-only, timed, emergency-off or destructive.
python3 - "${REPO}/install.sh" <<'PYEOF' && ok "update checks wired into change paths only" || bad "update call sites"
import re, sys
src = open(sys.argv[1]).read()
bodies = {}
for m in re.finditer(r"^(\w+)\(\) \{\n(.*?)^\}", src, re.M | re.S):
    bodies[m.group(1)] = m.group(2)
for fn in ("cmd_install", "cmd_deploy_worker", "cmd_sync_now", "cmd_alerts_setup",
           "cmd_alerts_off", "cmd_panel_on", "cmd_change_subdomain", "cmd_restore",
           "cmd_upgrade_apply_v1"):
    assert "check_and_update_binaries" in bodies[fn], fn
assert "update_cloudflared_binary" in bodies["cmd_update_sui"]
assert "--dry-run" in bodies["cmd_sync_now"]
for fn in ("cmd_show", "cmd_status", "cmd_version", "cmd_backup", "cmd_panel_off",
           "cmd_uninstall", "cmd_alerts_test", "cmd_alerts_status",
           "cmd_doctor"):
    assert "check_and_update_binaries" not in bodies[fn], fn
assert "--no-autoupdate" in src
# Doctor is manual only: no unit, timer or path this installer writes
# may run it, and it updates nothing.
assert "doctor" not in bodies["write_units"], "doctor in a unit"
assert "doctor.py" in bodies["cmd_doctor"]
PYEOF
grep -q 'compatibility_date.*2025-01-01' "${REPO}/alerts.py" \
  && grep -q 'compatibility_date' "${REPO}/docs/LEAKS_AND_UPDATES.md" \
  && ok "Worker compatibility date reviewed and documented" || bad "compatibility date"

# Inspector regressions: reconcile before an incidental s-ui check, a
# major jump skipped before any download when there is no terminal, an
# unreadable installed version treated the same, rollback by rename
# (cp over a running executable is ETXTBSY), and a sync typo that
# updates nothing.
printf '#!/bin/sh\necho "s-ui 1.6.8"\n' > "${BIN}/sui"; chmod +x "${BIN}/sui"
mk_cfd 2026.12.1; SUI_LATEST="2.0.0"; : > "${TMP}/calls"
check_and_update_binaries </dev/null >/dev/null 2>&1
grep -q reconciled "${TMP}/calls" && ok "incidental check reconciles DB ports first" || bad "no reconcile"
grep -q downloaded "${TMP}/calls" && bad "unapproved major downloaded" || ok "major skipped before download, no terminal"
printf '#!/bin/sh\necho mystery\n' > "${BIN}/sui"; chmod +x "${BIN}/sui"; : > "${TMP}/calls"
check_and_update_binaries </dev/null >/dev/null 2>&1
grep -q downloaded "${TMP}/calls" && bad "unknown installed version updated blind" || ok "unknown installed version not updated blind"
SUI_LATEST=""
printf 'new\n' > "${TMP}/live-bin"; printf 'old\n' > "${TMP}/old-bin"
before_inode=$(stat -c %i "${TMP}/live-bin")
replace_binary "${TMP}/old-bin" "${TMP}/live-bin"
[ "$(cat "${TMP}/live-bin")" = "old" ] && [ "$(stat -c %i "${TMP}/live-bin")" != "${before_inode}" ] \
  && ok "rollback replaces by rename, not cp-over-running" || bad "replace_binary"
: > "${TMP}/calls"
( cmd_sync_now --bogus ) >/dev/null 2>&1 && bad "sync typo accepted" || ok "sync typo refused"
grep -q reconciled "${TMP}/calls" && bad "sync typo ran update checks" || ok "sync typo updates nothing"
cloudflared_release_info "../latest" >/dev/null 2>&1 && bad "bad cloudflared pin accepted" || ok "bad cloudflared pin refused"

echo "---"
echo "update tests: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = "0" ]
