#!/usr/bin/env bash
# Manual filtersui self-update: exact-commit download, safe tar, version
# gate, confirmation, journal, timer drain, declared future paths,
# stored-identity Worker deploy, binaries, lock and rollback.
# GitHub, Cloudflare, curl and systemctl are local stubs; no network or
# real systemd, and every value below is an obvious synthetic fixture.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
assert() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
SHA="0123456789abcdef0123456789abcdef01234567"
# Derived, never hard-coded: a version bump must not break this suite.
CURRENT_VERSION=$(sed -n 's/^FILTERSUI_VERSION="\([^"]*\)"$/\1/p' "${REPO}/install.sh")
NUMERIC_EQUAL=$(python3 -c 'import sys; a,b,c=sys.argv[1].split("."); print(f"{a}.0{b}.{c}")' "${CURRENT_VERSION}")
STUB="${TMP}/stub"; mkdir -p "${STUB}"

cat > "${STUB}/id" <<'EOF'
#!/bin/sh
[ "$1" = "-u" ] && echo 0 || echo root
EOF
cat > "${STUB}/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "${STUB}/python3" <<'EOF'
#!/usr/bin/env bash
# Argv audit only; stdin (heredocs) and the real interpreter pass through.
[ -n "${CALLS:-}" ] && echo "python-argv: $*" >> "${CALLS}"
exec /usr/bin/python3 "$@"
EOF
cat > "${STUB}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "${CALLS}"
unit="${@: -1}"
active=inactive; file_state=""
case "${unit}" in
  sui-panel|sui-panel.service)
    [ "${PANEL_ACTIVE:-1}" = "1" ] && active=active; file_state=enabled ;;
  sui-tunnel|sui-tunnel.service)
    active=active; [ "${TUNNEL_DISABLED:-0}" = "1" ] && file_state=disabled || file_state=enabled ;;
  sui-panel-tunnel|sui-panel-tunnel.service)
    [ "${PANEL_OFF:-0}" = "0" ] && active=active
    if [ "${MASKED:-0}" = "1" ]; then file_state=masked
    elif [ "${PANEL_OFF:-0}" = "1" ]; then file_state=disabled; else file_state=enabled; fi ;;
  sui-sync.timer|sui-sync.path|sui-watchdog.timer|sui-extra.timer) active=active; file_state=enabled ;;
  sui-sync.service|sui-watchdog.service) file_state=static ;;
esac
case "$*" in
  *"show -p ActiveState -p Job"*)
    job=""
    if [ "${unit}" = "sui-sync.service" ] && [ "${ACTIVATING_CALLS:-0}" != "0" ]; then
      count=$(cat "${CASE}/activating-count" 2>/dev/null || echo 0)
      count=$((count+1)); echo "${count}" > "${CASE}/activating-count"
      if [ "${count}" -le "${ACTIVATING_CALLS}" ]; then active=activating; job="42 /example"; fi
    fi
    printf 'ActiveState=%s\nJob=%s\n' "${active}" "${job}" ;;
  *"show -p ActiveState -p UnitFileState"*)
    printf 'ActiveState=%s\nUnitFileState=%s\n' "${active}" "${file_state}" ;;
  *"UnitFileState --value"*) echo "${file_state}" ;;
  *"MainPID"*) echo 0 ;;
  "is-active --quiet "*) [ "${active}" = "active" ] ;;
  "start sui-watchdog.timer") [ "${RESUME_FAIL:-0}" = "0" ] ;;
  *) exit 0 ;;
esac
EOF
cat > "${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
out=""; url=""; prev=""; config=""; method=GET
for a in "$@"; do
  [ "${prev}" = "-o" ] && out="${a}"
  [ "${prev}" = "-X" ] && method="${a}"
  case "${a}" in http://*|https://*) url="${a}" ;; esac
  prev="${a}"
done
case " $* " in *" -K - "*) config=$(cat) ;; esac
if [ -z "${url}" ]; then
  url=$(printf '%s' "${config}" | sed -n 's/^url = "\(.*\)"$/\1/p')
fi
echo "argv: $*" >> "${CALLS}"
echo "curl ${method} ${url}" >> "${CALLS}"
case "${url}" in
  *api.github.com/repos/davang4/S-UI-Panel-For-Filtered-VPS/commits/main)
    if [ "${API_CODE:-200}" != "200" ]; then printf '%s' "${API_CODE}"; exit 0; fi
    printf '{"sha":"%s"}' "${API_SHA:-${SHA}}" > "${out}"; printf '200' ;;
  *codeload.github.com/*)
    cp "${BUNDLE_TAR}" "${out}"; printf '200' ;;
  *api.github.com/repos/alireza0/s-ui/releases/latest)
    [ -n "${SUI_LATEST:-}" ] && printf '{"tag_name":"v%s"}' "${SUI_LATEST}" || exit 1 ;;
  *api.github.com/repos/cloudflare/cloudflared/releases/latest)
    [ -n "${CFD_LATEST:-}" ] || exit 1
    printf '{"tag_name":"%s","assets":[{"name":"cloudflared-linux-amd64","digest":"sha256:%064d"}],"body":""}' "${CFD_LATEST}" 0 ;;
  *github.com/alireza0/s-ui/releases/download/*)
    /usr/bin/python3 - "${out}" "${SUI_LATEST}" <<'PYEOF'
import io, sys, tarfile
body = ('#!/bin/sh\necho "s-ui %s"\n' % sys.argv[2]).encode()
with tarfile.open(sys.argv[1], "w:gz") as tar:
    info = tarfile.TarInfo("s-ui/sui"); info.size = len(body); info.mode = 0o755
    tar.addfile(info, io.BytesIO(body))
PYEOF
    ;;
  *api.cloudflare.com*"/storage/kv/namespaces/ns-example/values/server:id")
    printf '11111111-1111-4111-8111-111111111111\n200' ;;
  *api.cloudflare.com*"/storage/kv/namespaces/ns-example")
    printf '{"success":true,"result":{"title":"example-kv"}}\n200' ;;
  *api.cloudflare.com*"/workers/scripts/"*"/schedules")
    printf '%s' '{"success":true,"result":{}}' ;;
  *api.cloudflare.com*"/workers/scripts/"*)
    for a in "$@"; do
      case "${a}" in worker.js=@*) a="${a#worker.js=@}"; cp "${a%%;*}" "${CASE}/uploaded-worker.js" ;; esac
    done
    echo upload >> "${CASE}/uploads"
    if [ "${WORKER_UPLOAD_FAIL:-0}" = "1" ]; then
      printf '%s' '{"success":false,"errors":[{"message":"example-account ns-example example-worker https://example-worker.example.workers.dev example-secret-0000"}]}'
    else printf '%s' '{"success":true,"result":{}}'; fi ;;
  *api.cloudflare.com*)
    echo "unexpected-cloudflare ${method} ${url}" >> "${CALLS}"
    printf '%s' '{"success":false}' ;;
  *"/login") printf '%s' "${PANEL_CODE:-200}" ;;
  *".workers.dev/health") printf '%s' "${WORKER_HEALTH_CODE:-200}" ;;
  http://127.0.0.1:*) printf '404' ;;
  *) printf '000' ;;
esac
EOF
chmod +x "${STUB}/id" "${STUB}/sleep" "${STUB}/systemctl" "${STUB}/curl" "${STUB}/python3"

stub_sync() { # stub_sync DIR LABEL — a sync that writes no network
  cat > "$1/sync.py" <<EOF
# filtersui-capability: timestamped-tunnel-cache-v1
import os
if __name__ == "__main__":
    with open(os.path.join(os.path.dirname(__file__), "synced-by"), "a") as f:
        f.write("$2\n")
EOF
}

setup() { # setup NAME
  CASE="${TMP}/$1"; HOME_DIR="${CASE}/home"; DIR="${HOME_DIR}/sui-vpn"
  mkdir -p "${DIR}/db" "${DIR}/bin" "${CASE}/systemd" "${CASE}/bin"
  local f
  for f in install.sh sync.py sui_setup.py watchdog.py alerts.py doctor.py \
           worker.js tar-progress.sh filtersui-runtime-files.txt \
           filtersui-external-paths.txt; do
    cp "${REPO}/${f}" "${DIR}/${f}"
  done
  cat > "${DIR}/state.env" <<'EOF'
PANEL_PORT=12095
SUB_PORT=12096
IN_PORT=11087
PANEL_BASE_PATH=/example-secret-path/
WORKER_URL=https://example-worker.example.workers.dev
SUB_SECRET=example-secret-0000
CLIENT_UUID=11111111-1111-4111-8111-111111111111
EOF
  printf '{"enabled":true,"example":"alerts"}' > "${DIR}/alerts.json"
  python3 - "${DIR}/db/s-ui.db" <<'PYEOF'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE settings (key TEXT, value TEXT)")
con.executemany("INSERT INTO settings VALUES (?,?)", [
    ("webPort", "12095"), ("subPort", "12096"),
    ("webListen", "127.0.0.1"), ("subListen", "127.0.0.1"),
    ("webPath", "/example-secret-path/"),
    ("subURI", "https://example-worker.example.workers.dev/sub/example-secret-0000/")])
con.execute("CREATE TABLE inbounds (tag TEXT, enable INTEGER, options TEXT)")
con.execute("INSERT INTO inbounds VALUES (?,?,?)", ("vless-ws-tunnel", 1,
    json.dumps({"listen_port": 11087})))
con.commit(); con.close()
PYEOF
  printf 'old-panel-unit\n' > "${CASE}/systemd/sui-panel.service"
  ln -s "${DIR}/install.sh" "${CASE}/bin/sui-vpn"
  ln -s "${DIR}/install.sh" "${CASE}/bin/filtersui"
  CALLS="${CASE}/calls"; : > "${CALLS}"; : > "${CASE}/uploads"
  API_CODE=200; API_SHA="${SHA}"; PANEL_CODE=200; PANEL_OFF=0; PANEL_ACTIVE=1
  MASKED=0; TUNNEL_DISABLED=0; ACTIVATING_CALLS=0; RESUME_FAIL=0
  WORKER_UPLOAD_FAIL=0; WORKER_HEALTH_CODE=200; SUI_LATEST=""; CFD_LATEST=""
  unset WORKER_NAME KV_TITLE CF_API_TOKEN CF_ACCOUNT_ID SUI_VERSION CFD_VERSION
  export CALLS SHA API_CODE API_SHA PANEL_CODE PANEL_OFF PANEL_ACTIVE MASKED \
    TUNNEL_DISABLED ACTIVATING_CALLS RESUME_FAIL WORKER_UPLOAD_FAIL \
    WORKER_HEALTH_CODE SUI_LATEST CFD_LATEST CASE
}

add_identity() {
  cat >> "${DIR}/state.env" <<'EOF'
CF_API_TOKEN=example-token-0000
CF_ACCOUNT_ID=example-account
WORKER_NAME=example-worker
KV_TITLE=example-kv
KV_NAMESPACE_ID=ns-example
EOF
}

make_bundle() { # make_bundle VERSION [mutator-name]
  local version="$1" mutator="${2:-}" top="S-UI-Panel-For-Filtered-VPS-${SHA}"
  local src="${CASE}/src/${top}" f
  rm -rf "${CASE}/src"; mkdir -p "${src}"
  for f in install.sh sync.py sui_setup.py watchdog.py alerts.py doctor.py \
           worker.js tar-progress.sh filtersui-runtime-files.txt \
           filtersui-external-paths.txt README.md; do
    cp "${REPO}/${f}" "${src}/${f}"
  done
  python3 - "${src}/install.sh" "${version}" <<'PYEOF'
import re, sys
p, v = sys.argv[1], sys.argv[2]
s = open(p).read()
s = re.sub(r'(?m)^FILTERSUI_VERSION="[^"]+"$', f'FILTERSUI_VERSION="{v}"', s)
open(p, "w").write(s)
PYEOF
  case "${mutator}" in
    bad-syntax) printf '\ndef broken(:\n' >> "${src}/sync.py" ;;
    no-contract) python3 -c 'import sys; p=sys.argv[1]; open(p,"w").write(open(p).read().replace("# filtersui-upgrade-contract: v1",""))' "${src}/install.sh" ;;
    comment-contract)
      python3 -c 'import sys; p=sys.argv[1]; s=open(p).read(); s=s.replace("  __upgrade-apply-v1) cmd_upgrade_apply_v1 ;;","  # __upgrade-apply-v1 cmd_upgrade_apply_v1"); open(p,"w").write(s)' "${src}/install.sh" ;;
    worker)
      printf '\n// changed example worker\n' >> "${src}/worker.js"
      stub_sync "${src}" new ;;
    extra)
      printf 'VALUE = 1\n' > "${src}/extra_runtime.py"
      printf 'extra_runtime.py\n' >> "${src}/filtersui-runtime-files.txt" ;;
    bad-json)
      printf '{not json' > "${src}/extra.json"
      printf 'extra.json\n' >> "${src}/filtersui-runtime-files.txt" ;;
    reserved)
      printf '{}\n' > "${src}/alerts.json"
      printf 'alerts.json\n' >> "${src}/filtersui-runtime-files.txt" ;;
    bad-external) printf 'unit other.service\n' >> "${src}/filtersui-external-paths.txt" ;;
    import-fail)
      printf 'raise RuntimeError("example")\n' > "${src}/extra_runtime.py"
      printf 'extra_runtime.py\n' >> "${src}/filtersui-runtime-files.txt" ;;
    crash|signal)
      local sig=KILL; [ "${mutator}" = "signal" ] && sig=TERM
      python3 - "${src}/install.sh" "${sig}" <<'PYEOF'
import sys
p, sig = sys.argv[1], sys.argv[2]
s = open(p).read()
s = s.replace('  echo "upgrade apply health check passed."',
              f'  kill -{sig} "${{PPID}}"; echo "upgrade apply health check passed."', 1)
open(p, "w").write(s)
PYEOF
      ;;
    future-unit)
      printf 'oneshot sui-extra.service\ntimer sui-extra.timer\n' \
        >> "${src}/filtersui-external-paths.txt"
      python3 - "${src}/install.sh" <<'PYEOF'
import sys
p = sys.argv[1]; s = open(p).read()
extra = '''  write_unit_file "${SYSTEMD_DIR}/sui-extra.service" <<'UNIT' || return 1
[Unit]
Description=example future oneshot
[Service]
Type=oneshot
ExecStart=/bin/true
UNIT
  write_unit_file "${SYSTEMD_DIR}/sui-extra.timer" <<'UNIT' || return 1
[Unit]
Description=example future timer
[Timer]
OnUnitActiveSec=1h
[Install]
WantedBy=timers.target
UNIT
'''
s = s.replace('  systemctl daemon-reload >/dev/null 2>&1 || return 1\n}\n\nbackup_before_change',
              extra + '  systemctl daemon-reload >/dev/null 2>&1 || return 1\n}\n\nbackup_before_change', 1)
open(p, "w").write(s)
PYEOF
      ;;
  esac
  BUNDLE_TAR="${CASE}/bundle.tar.gz"
  tar czf "${BUNDLE_TAR}" -C "${CASE}/src" "${top}"
  export BUNDLE_TAR
}

run_cmd() { # run_cmd INPUT SCRIPT [args...]
  local input="$1" script="$2"; shift 2
  printf '%s' "${input}" | env HOME="${HOME_DIR}" SUDO_USER= \
    PATH="${STUB}:${PATH}" SUI_SYSTEMD_DIR="${CASE}/systemd" \
    SUI_LOGROTATE_FILE="${CASE}/logrotate.d/sui-vpn" \
    SUI_VPN_LINK="${CASE}/bin/sui-vpn" \
    SUI_FILTERSUI_LINK="${CASE}/bin/filtersui" \
    bash "${script}" "$@" 2>&1
}
run_update() { # run_update INPUT [args...]
  local input="$1"; shift
  run_cmd "${input}" "${DIR}/install.sh" update-filtersui "$@"
}
version_of() { sed -n 's/^FILTERSUI_VERSION="\([^"]*\)"$/\1/p' "${DIR}/install.sh"; }
no_secrets() {
  case "$1" in *example-secret*|*11111111-1111*|*example-worker.example*|*example-token*|*example-account*|*ns-example*) return 1 ;; *) return 0 ;; esac
}
argv_clean() {
  ! grep -E '^(argv|python-argv):' "${CALLS}" \
    | grep -qE 'example-secret|example-token|example-account|ns-example|example-worker|11111111-1111'
}

# Successful manual update, panel-off preserved, exact SHA, no traffic restart.
setup success; PANEL_OFF=1; export PANEL_OFF; make_bundle 1.7.0
before_state=$(sha256sum "${DIR}/state.env" | awk '{print $1}')
out=$(run_update $'y\n'); code=$?
assert "successful self-update" '[ "${code}" = 0 ] && [ "$(version_of)" = "1.7.0" ]'
assert "exact commit archive downloaded" 'grep -Fq "codeload.github.com/davang4/S-UI-Panel-For-Filtered-VPS/tar.gz/${SHA}" "${CALLS}"'
assert "state and alerts preserved" '[ "$(sha256sum "${DIR}/state.env" | awk "{print \$1}")" = "${before_state}" ] && grep -q alerts "${DIR}/alerts.json"'
assert "units, logrotate and links updated" '[ -f "${CASE}/systemd/sui-watchdog.timer" ] && [ -f "${CASE}/logrotate.d/sui-vpn" ] && [ "$(readlink "${CASE}/bin/filtersui")" = "${DIR}/install.sh" ]'
assert "timers paused and resumed" 'grep -q "stop sui-watchdog.timer" "${CALLS}" && grep -q "start sui-watchdog.timer" "${CALLS}"'
assert "healthy panel and tunnels not restarted" '! grep -qE "restart sui-(panel|tunnel|panel-tunnel)" "${CALLS}"'
assert "panel-off not resurrected" '! grep -qE "(start|restart|enable).*sui-panel-tunnel" "${CALLS}"'
assert "backup and rollback snapshot kept" 'ls "${DIR}"/backups/pre-change-*.tar.gz >/dev/null && ls -d "${DIR}"/backups/self-update-* >/dev/null'
no_secrets "${out}" && ok "no secrets or addresses in update output" || bad "secret in output: ${out}"

# Check only.
setup check; make_bundle 1.7.0
out=$(run_update "" --check); code=$?
assert "check reports update with exit 2" '[ "${code}" = 2 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
assert "check changes no units or backups" '[ ! -e "${DIR}/backups" ] && grep -q old-panel-unit "${CASE}/systemd/sui-panel.service"'

# Equal unversioned commit and downgrade are refused as no-ops.
setup equal; make_bundle "${CURRENT_VERSION}"; out=$(run_update $'y\n'); code=$?
assert "equal version commit not installed" '[ "${code}" = 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ] && [ ! -e "${DIR}/backups" ]'
setup older; make_bundle 1.5.9; out=$(run_update $'y\n'); code=$?
assert "automatic downgrade refused" '[ "${code}" = 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
case "${out}" in *downgrade*) ok "downgrade explained" ;; *) bad "downgrade message" ;; esac

# Declining changes nothing.
setup decline; make_bundle 1.7.0; out=$(run_update $'n\n'); code=$?
assert "declined update changes nothing" '[ "${code}" = 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ] && [ ! -e "${DIR}/backups" ]'

# Network/rate-limit, bad SHA, corrupt and dangerous archives, syntax, contract.
setup rate; make_bundle 1.7.0; API_CODE=403; export API_CODE
out=$(run_update $'y\n'); code=$?
assert "GitHub rate limit fails closed" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup badsha; make_bundle 1.7.0; API_SHA="not-a-sha"; export API_SHA
out=$(run_update $'y\n'); code=$?
assert "bad commit SHA refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup corrupt; make_bundle 1.7.0; printf 'not gzip' > "${BUNDLE_TAR}"
out=$(run_update $'y\n'); code=$?
assert "corrupt tar refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup dangerous; make_bundle 1.7.0
python3 - "${BUNDLE_TAR}" "${SHA}" <<'PYEOF'
import io, sys, tarfile
top = "S-UI-Panel-For-Filtered-VPS-" + sys.argv[2]
with tarfile.open(sys.argv[1], "w:gz") as tar:
    info = tarfile.TarInfo(top + "/evil.py"); info.type = tarfile.SYMTYPE
    info.linkname = "/etc/passwd"; tar.addfile(info)
    data = b"x"; info = tarfile.TarInfo(top + "/../escape.py"); info.size = 1
    tar.addfile(info, io.BytesIO(data))
PYEOF
out=$(run_update $'y\n'); code=$?
assert "symlink and traversal tar refused" '[ "${code}" != 0 ] && [ ! -e "${CASE}/escape.py" ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup syntax; make_bundle 1.7.0 bad-syntax; out=$(run_update $'y\n'); code=$?
assert "bad syntax refused before confirmation" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup contract; make_bundle 1.7.0 no-contract; out=$(run_update $'y\n'); code=$?
assert "bundle without v1 contract refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'

# Health failure rolls code, units and a newly added runtime file back.
setup rollback; make_bundle 1.7.0 extra; PANEL_CODE=500; export PANEL_CODE
out=$(run_update $'y\n'); code=$?
assert "health failure is not success" '[ "${code}" != 0 ]'
assert "rollback restores old code and unit" '[ "$(version_of)" = "${CURRENT_VERSION}" ] && grep -q old-panel-unit "${CASE}/systemd/sui-panel.service"'
assert "rollback removes newly added runtime file" '[ ! -e "${DIR}/extra_runtime.py" ]'
assert "rollback resumes timers" 'grep -q "start sui-watchdog.timer" "${CALLS}"'
no_secrets "${out}" && ok "rollback output has no secrets" || bad "rollback secret: ${out}"

# Changed Worker without stored Cloudflare credentials: loud warning.
setup worker; make_bundle 1.7.0 worker; out=$(run_update $'y\n'); code=$?
assert "changed Worker without token warns" '[ "${code}" = 0 ]'
case "${out}" in *"live Worker is still the old code"*) ok "worker warning is explicit" ;; *) bad "worker warning: ${out}" ;; esac


# Activating oneshot with a job is drained, not walked into.
setup activating; ACTIVATING_CALLS=3; export ACTIVATING_CALLS; make_bundle 1.7.0
out=$(run_update $'y\n'); code=$?
assert "activating oneshot drained then update succeeds" \
  '[ "${code}" = 0 ] && [ "$(cat "${CASE}/activating-count")" -gt 3 ] && [ "$(version_of)" = "1.7.0" ]'
argv_clean && ok "no secret or identity in curl/python argv" || bad "argv leak"

# Only the installed script, exact arguments, no binary pins, numeric equal.
setup clone; make_bundle 1.7.0; mkdir -p "${CASE}/clone"; cp "${DIR}/install.sh" "${CASE}/clone/install.sh"
out=$(run_cmd $'y\n' "${CASE}/clone/install.sh" update-filtersui); code=$?
assert "a stray clone is refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup emptyarg; make_bundle 1.7.0; out=$(run_update "" ""); code=$?
assert "empty argument is usage" '[ "${code}" != 0 ]'
case "${out}" in *usage*) ok "usage explained" ;; *) bad "usage message" ;; esac
setup pin; make_bundle 1.7.0; export SUI_VERSION=1.0.0
out=$(run_update $'y\n'); code=$?; unset SUI_VERSION
assert "binary pin refused in self-update" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
setup numericequal; make_bundle "${NUMERIC_EQUAL}"; out=$(run_update $'y\n'); code=$?
assert "zero-padded version is numerically equal" '[ "${code}" = 0 ] && [ ! -e "${DIR}/backups" ]'

# Archive and manifest refusals: device, duplicate, wrong top, gzip bomb,
# reserved state file, bad JSON, undeclared-shaped external path, a
# contract that only exists in a comment, and an import that raises.
for kind in device duplicate wrongtop bomb; do
  setup "tar-${kind}"; make_bundle 1.7.0
  python3 - "${BUNDLE_TAR}" "${SHA}" "${kind}" <<'PYEOF'
import gzip, io, sys, tarfile
path, sha, kind = sys.argv[1:4]
top = "S-UI-Panel-For-Filtered-VPS-" + sha
if kind == "bomb":
    with gzip.open(path, "wb") as f:
        f.write(b"\0" * (41 * 1024 * 1024))
    raise SystemExit
with tarfile.open(path, "w:gz") as tar:
    if kind == "device":
        info = tarfile.TarInfo(top + "/dev"); info.type = tarfile.CHRTYPE
        info.devmajor = 1; info.devminor = 3; tar.addfile(info)
    elif kind == "duplicate":
        for _ in range(2):
            info = tarfile.TarInfo(top + "/a.py"); info.size = 1
            tar.addfile(info, io.BytesIO(b"x"))
    else:
        info = tarfile.TarInfo("other-top/a.py"); info.size = 1
        tar.addfile(info, io.BytesIO(b"x"))
PYEOF
  out=$(run_update $'y\n'); code=$?
  assert "tar ${kind} refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
done
for kind in reserved bad-json bad-external comment-contract import-fail; do
  setup "bundle-${kind}"; make_bundle 1.7.0 "${kind}"
  out=$(run_update $'y\n'); code=$?
  assert "bundle ${kind} refused or rolled back" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
done

# Stored-identity Worker deploy: one upload, existing cron, no KV create,
# subdomain, route, prompt, state or subURI change; one sync after it.
setup workerok; add_identity; stub_sync "${DIR}" old; make_bundle 1.7.0 worker
before_state=$(sha256sum "${DIR}/state.env" | awk '{print $1}')
out=$(run_update $'y\n'); code=$?
assert "changed Worker deployed from stored identity" \
  '[ "${code}" = 0 ] && [ "$(wc -l < "${CASE}/uploads")" = "1" ] && grep -q "changed example worker" "${CASE}/uploaded-worker.js"'
assert "no KV create, subdomain, route or unexpected Cloudflare call" \
  '! grep -qE "unexpected-cloudflare|/workers/subdomain|scripts/example-worker/subdomain|POST .*storage/kv/namespaces$" "${CALLS}"'
assert "existing alert cron kept" 'grep -q "/schedules" "${CALLS}"'
assert "one controlled sync after Worker" '[ "$(cat "${DIR}/synced-by")" = "new" ]'
assert "Worker deploy changes no state" '[ "$(sha256sum "${DIR}/state.env" | awk "{print \$1}")" = "${before_state}" ]'
python3 - "${DIR}/db/s-ui.db" <<'PYEOF' && ok "panel subURI unchanged" || bad "subURI changed"
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
assert con.execute("SELECT value FROM settings WHERE key='subURI'").fetchone()[0].endswith("/sub/example-secret-0000/")
PYEOF
argv_clean && ok "Cloudflare identity never in argv" || bad "Cloudflare argv leak"
no_secrets "${out}" && ok "Worker deploy output redacted" || bad "worker output: ${out}"

# Upload failure: nothing was deployed, so rollback uploads nothing again,
# and a Cloudflare error echoing the identity is redacted.
setup workerfail; add_identity; WORKER_UPLOAD_FAIL=1; export WORKER_UPLOAD_FAIL
make_bundle 1.7.0 worker; out=$(run_update $'y\n'); code=$?
assert "Worker upload failure rolls back" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
assert "undeployed Worker is not rolled back" '[ "$(wc -l < "${CASE}/uploads")" = "1" ]'
no_secrets "${out}" && ok "Cloudflare error redacted" || bad "error leak: ${out}"

# Deployed, synced, then unhealthy: previous Worker and one old sync.
setup workerhealth; add_identity; stub_sync "${DIR}" old
WORKER_HEALTH_CODE=500; export WORKER_HEALTH_CODE; make_bundle 1.7.0 worker
out=$(run_update $'y\n'); code=$?
assert "unhealthy deployed Worker rolls back" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
assert "previous Worker redeployed" \
  '[ "$(wc -l < "${CASE}/uploads")" = "2" ] && ! grep -q "changed example worker" "${CASE}/uploaded-worker.js"'
assert "KV re-synced by restored code" '[ "$(cat "${DIR}/synced-by")" = "$(printf "new\nold")" ]'

# An env override that disagrees with the stored identity is refused.
setup override; add_identity; make_bundle 1.7.0 worker; export WORKER_NAME=example-other
out=$(run_update $'y\n'); code=$?; unset WORKER_NAME
assert "incompatible identity override refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ] && [ ! -s "${CASE}/uploads" ]'

# Declared future unit: installed by new code, stopped/disabled/removed
# by old-code rollback. Masked panel tunnel stays a masked symlink.
setup future; make_bundle 1.7.0 future-unit; PANEL_CODE=500; export PANEL_CODE
ln -s /dev/null "${CASE}/systemd/sui-panel-tunnel.service"; PANEL_OFF=1; MASKED=1; export PANEL_OFF MASKED
out=$(run_update $'y\n'); code=$?
assert "future unit rollback removes its files" \
  '[ "${code}" != 0 ] && [ ! -e "${CASE}/systemd/sui-extra.timer" ] && [ ! -e "${CASE}/systemd/sui-extra.service" ]'
assert "future unit stopped and disabled on rollback" \
  'grep -q "stop sui-extra.timer" "${CALLS}" && grep -q "disable sui-extra.timer" "${CALLS}"'
assert "masked symlink preserved through apply and rollback" \
  '[ "$(readlink "${CASE}/systemd/sui-panel-tunnel.service")" = "/dev/null" ]'
setup futureok; make_bundle 1.7.0 future-unit; out=$(run_update $'y\n'); code=$?
assert "future timer enabled and started on success" \
  '[ "${code}" = 0 ] && [ -f "${CASE}/systemd/sui-extra.timer" ] && grep -q "enable sui-extra.timer" "${CALLS}" && grep -q "start sui-extra.timer" "${CALLS}"'
setup maskedok; make_bundle 1.7.0
ln -s /dev/null "${CASE}/systemd/sui-panel-tunnel.service"; PANEL_OFF=1; MASKED=1; export PANEL_OFF MASKED
out=$(run_update $'y\n'); code=$?
assert "masked panel tunnel not unmasked by success" \
  '[ "${code}" = 0 ] && [ "$(readlink "${CASE}/systemd/sui-panel-tunnel.service")" = "/dev/null" ]'

# A runtime file dropped by the new manifest goes on success and returns
# on rollback; a directory where a file is declared refuses the update.
setup removed; printf 'OLD = 1\n' > "${DIR}/old_runtime.py"
printf 'old_runtime.py\n' >> "${DIR}/filtersui-runtime-files.txt"; make_bundle 1.7.0
mkdir -p "${DIR}/backups/self-update-keepme"
out=$(run_update $'y\n'); code=$?
assert "dropped runtime file removed on success" '[ "${code}" = 0 ] && [ ! -e "${DIR}/old_runtime.py" ]'
assert "snapshot cleanup touches only our exact pattern" '[ -d "${DIR}/backups/self-update-keepme" ]'
setup removedrollback; printf 'OLD = 1\n' > "${DIR}/old_runtime.py"
printf 'old_runtime.py\n' >> "${DIR}/filtersui-runtime-files.txt"
make_bundle 1.7.0; PANEL_CODE=500; export PANEL_CODE; out=$(run_update $'y\n'); code=$?
assert "dropped runtime file restored on rollback" '[ "${code}" != 0 ] && grep -q "OLD = 1" "${DIR}/old_runtime.py"'
setup dirpath; mkdir -p "${DIR}/old_runtime.py"
printf 'old_runtime.py\n' >> "${DIR}/filtersui-runtime-files.txt"; make_bundle 1.7.0
out=$(run_update $'y\n'); code=$?
assert "directory at a declared path refused before apply" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'

# Journal: a killed parent is recovered by the next run, which stops
# clearly; a TERM recovers in the trap; a failed resume keeps the journal.
setup crash; make_bundle 1.7.0 crash; out=$(run_update $'y\n'); code=$?
assert "killed update leaves a secret-free journal" \
  '[ "${code}" != 0 ] && [ -f "${DIR}/.self-update-journal.json" ] && ! grep -qE "example-secret|example-token" "${DIR}/.self-update-journal.json"'
out=$(run_update $'y\n'); code=$?
assert "next run rolls the interrupted update back and stops" \
  '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ] && [ ! -e "${DIR}/.self-update-journal.json" ]'
case "${out}" in *"Run update-filtersui again"*) ok "recovery says to run again" ;; *) bad "recovery message: ${out}" ;; esac
setup signal; make_bundle 1.7.0 signal; out=$(run_update $'y\n'); code=$?
assert "TERM trap rolls back and resumes" \
  '[ "${code}" = 130 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ] && [ ! -e "${DIR}/.self-update-journal.json" ] && grep -q "start sui-watchdog.timer" "${CALLS}"'
setup resumefail; make_bundle 1.7.0; RESUME_FAIL=1; export RESUME_FAIL
out=$(run_update $'y\n'); code=$?
assert "failed timer resume is not success and keeps journal" \
  '[ "${code}" != 0 ] && [ -f "${DIR}/.self-update-journal.json" ] && [ "$(version_of)" = "1.7.0" ]'
RESUME_FAIL=0; export RESUME_FAIL; out=$(run_update $'y\n'); code=$?
assert "applied journal only resumes timers" \
  '[ "${code}" != 0 ] && [ "$(version_of)" = "1.7.0" ] && [ ! -e "${DIR}/.self-update-journal.json" ]'

# One maintenance lock: update, --check and another mutating command.
setup lock; make_bundle 1.7.0
exec 8>"${HOME_DIR}/.sui-vpn-maintenance.lock"; flock -n 8
out=$(run_update $'y\n'); code=$?
assert "update refused while maintenance lock held" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'
out=$(run_update "" --check); code=$?
assert "check refused while an update could be running" '[ "${code}" != 0 ] && [ "${code}" != 2 ]'
out=$(run_cmd "" "${DIR}/install.sh" panel-off); code=$?
assert "mutating command refused while lock held" '[ "${code}" != 0 ]'
flock -u 8; exec 8>&-

# Binaries: already latest downloads and restarts nothing, and an active
# but disabled tunnel is not enabled; a stopped panel gets the verified
# s-ui binary without being started.
setup binaries
printf '#!/bin/sh\necho "s-ui 1.6.8"\n' > "${DIR}/bin/sui"
printf '#!/bin/sh\necho "cloudflared version 2026.12.1"\n' > "${DIR}/bin/cloudflared"
chmod +x "${DIR}/bin/sui" "${DIR}/bin/cloudflared"
SUI_LATEST=1.6.8; CFD_LATEST=2026.12.1; TUNNEL_DISABLED=1
export SUI_LATEST CFD_LATEST TUNNEL_DISABLED; make_bundle 1.7.0
out=$(run_update $'y\n'); code=$?
assert "already-latest binaries in self-update" '[ "${code}" = 0 ]'
assert "already latest downloads no binary and restarts nothing" \
  '! grep -q "releases/download" "${CALLS}" && ! grep -qE "restart sui-(panel|tunnel)" "${CALLS}"'
assert "active disabled tunnel not enabled" '! grep -qE "systemctl enable( --now)? sui-(tunnel|watchdog)" "${CALLS}"'
setup stoppedpanel
printf '#!/bin/sh\necho "s-ui 1.6.8"\n' > "${DIR}/bin/sui"
printf '#!/bin/sh\necho "cloudflared version 2026.12.1"\n' > "${DIR}/bin/cloudflared"
chmod +x "${DIR}/bin/sui" "${DIR}/bin/cloudflared"
SUI_LATEST=1.6.9; CFD_LATEST=2026.12.1; PANEL_ACTIVE=0
export SUI_LATEST CFD_LATEST PANEL_ACTIVE; make_bundle 1.7.0
out=$(run_update $'y\n'); code=$?
assert "stopped panel binary replaced, panel not started" \
  '[ "${code}" = 0 ] && "${DIR}/bin/sui" -v | grep -q 1.6.9 && ! grep -qE "(restart|start) sui-panel($| )" "${CALLS}"'
case "${out}" in *"stays stopped"*) ok "stopped panel explained" ;; *) bad "stopped message: ${out}" ;; esac

# HTTP 000 is one code, never 000000.
setup http000; make_bundle 1.7.0; PANEL_CODE=000; export PANEL_CODE
out=$(run_update $'y\n'); code=$?
case "${out}" in *000000*) bad "HTTP 000000" ;; *"HTTP 000"*) ok "HTTP 000 exactly" ;; *) bad "HTTP 000 message: ${out}" ;; esac

# The menu never continues on old code: it execs the new install.
setup menu; make_bundle 1.7.0
out=$(run_cmd $'19\ny\n0\n' "${DIR}/install.sh" menu); code=$?
assert "menu restarts on the new code after update" '[ "${code}" = 0 ] && [ "$(version_of)" = "1.7.0" ]'
case "${out}" in *"restarting the menu"*"v1.7.0"*) ok "new menu banner shown" ;; *) bad "menu exec: ${out}" ;; esac

# Internal apply without a journal and one-time token is refused.
setup applydirect; make_bundle 1.7.0
mkdir -p "${CASE}/bundle"; tar xzf "${BUNDLE_TAR}" -C "${CASE}/bundle" --strip-components=1
out=$(FILTERSUI_UPGRADE_TOKEN=example run_cmd "" "${CASE}/bundle/install.sh" __upgrade-apply-v1); code=$?
assert "apply without journal/token refused" '[ "${code}" != 0 ] && [ "$(version_of)" = "${CURRENT_VERSION}" ]'

# Fixed source and no periodic self-update in any unit/timer code.
grep -Fq 'SELF_UPDATE_REPO="davang4/S-UI-Panel-For-Filtered-VPS"' "${REPO}/install.sh" \
  && ok "self-update source is fixed in code" || bad "fixed source"
python3 - "${REPO}/install.sh" <<'PYEOF' && ok "self-update is in no unit or timer" || bad "self-update timer"
import re, sys
src = open(sys.argv[1]).read()
m = re.search(r"(?ms)^write_units\(\) \{\n(.*?)^\}", src)
assert m and "update-filtersui" not in m.group(1)
assert "curl |" not in src and "| bash" not in src
# The secret panel path reaches Python in the environment and curl on
# stdin, in fix_db_bindings, wait_panel and init_panel_db alike.
for line in src.splitlines():
    if "python3 -" in line or "curl -s" in line:
        assert "PANEL_BASE_PATH" not in line or "FILTERSUI_WEB_PATH=" in line, line
assert "--max-redirs 0" in src and "curl -sSL" not in src.split("filtersui self-update")[1]
PYEOF

echo "---"
echo "self-update tests: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = "0" ]
