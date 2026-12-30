# Contributing

Issues and pull requests are welcome. Please keep the project's
promises: one-command install, no public ports, no domain required,
and no secret ever committed.

## Before opening a PR

- Read `docs/ARCHITECTURE.md` and `docs/SECURITY.md` first.
- `bash -n install.sh` must pass; Python files must compile
  (`python3 -m py_compile sync.py sui_setup.py`).
- If you touch `worker.js`, test it with the harness pattern in the
  repo history: import the module in Node with a mocked KV env and
  check `/health`, `/sub/<id>` (base64 and sing-box JSON), and the
  `SUB_SECRET` behaviour.
- If you touch the installer, test a fresh install on a throwaway
  Ubuntu/Debian VPS — never on a server that runs a live panel.
- Never commit `state.env`, tokens, UUIDs, passwords, or tunnel
  hostnames. The `.gitignore` covers the generated files; keep it
  that way.
- Self-update contract v1: a new runtime file goes in
  `filtersui-runtime-files.txt` (never state or secrets, Python
  import-safe), every external path apply may touch in
  `filtersui-external-paths.txt`, and KV stays readable by the previous
  Worker and sync for one version, with the sync digest bumped on a
  format change. Apply runs as root; the manifests are a contract, not a
  sandbox, so an undeclared external write is a bug even if it works.
  Bump `FILTERSUI_VERSION` for anything operators should receive:
  equal-version main commits are never installed.
- **Documentation freshness rule (standing, no exceptions):** every
  change — code, installer, Worker, menu, client format, or an
  upstream s-ui / cloudflared / sing-box version that a live update
  has proven — must update every affected text in the same change:
  README (EN **and** FA, kept in parity), `CHANGELOG.md`, and every
  relevant doc under `docs/` (architecture, security, troubleshooting,
  leaks/updates). That includes the "latest live proof" and
  "Supported versions" lines: when a newer s-ui or cloudflared is
  proven live, those lines move to the proven versions in the same
  change, never later. Before pushing, grep the repo for the old
  version numbers and stale feature claims and fix or explicitly
  justify every hit (historical CHANGELOG entries and named fallback
  tags are the only allowed old versions). A change whose docs are
  stale is not done and must not be pushed.
  `tests/test_docs_freshness.py` enforces the version lines.
- Keep the one-command install working: the installer must still run
  end-to-end from a bare `tar.gz` download with nothing but the
  Cloudflare token asked interactively.

## Reporting a problem

Open an issue with: what you ran (exact command), what you expected,
what happened (exact output or log lines from `install.sh status`),
your OS, and the s-ui version (`install.sh status` does not show it —
run `~/sui-vpn/bin/sui -v`). Do not paste secrets, tokens, UUIDs, or
subscription links in issues.
