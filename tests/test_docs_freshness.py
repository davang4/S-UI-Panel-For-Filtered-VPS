#!/usr/bin/env python3
"""Documentation freshness gate.

Standing rule: every change updates every affected text in the same
change. This test enforces the version lines that historically went
stale: the README (EN and FA) "latest live proof" / "Supported
versions" lines and the current FILTERSUI_VERSION mention must agree
with install.sh and with each other, and the CHANGELOG must carry an
entry for the current version.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f" — {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


install = (ROOT / "install.sh").read_text()
m = re.search(r'^FILTERSUI_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$', install, re.M)
version = m.group(1) if m else None
check("install.sh declares FILTERSUI_VERSION", bool(version))

readme = (ROOT / "README.md").read_text()
readme_fa = (ROOT / "README-fa.md").read_text()
changelog = (ROOT / "CHANGELOG.md").read_text()

for label, text in (("README.md", readme), ("README-fa.md", readme_fa)):
    check(f"{label} names current filtersui {version}", version in text)
    proof = re.search(r"filtersui " + re.escape(version or "") +
                      r"[\s\S]{0,160}?s-ui ([0-9]+\.[0-9]+\.[0-9]+)[\s\S]{0,160}?"
                      r"cloudflared ([0-9]{4}\.[0-9]+\.[0-9]+)", text, re.S)
    check(f"{label} has a latest-live-proof line for {version}", bool(proof))
    if proof:
        sui, cfd = proof.groups()
        check(f"{label} supported-versions s-ui matches proof ({sui})",
              text.count(sui) >= 2)
        check(f"{label} supported-versions cloudflared matches proof ({cfd})",
              text.count(cfd) >= 2)

check("CHANGELOG has an entry for the current version",
      f"filtersui {version}" in changelog)

# The two READMEs must agree on the proven upstream versions.
def proof_versions(text):
    m = re.search(r"s-ui ([0-9]+\.[0-9]+\.[0-9]+)[\s\S]{0,160}?"
                  r"cloudflared ([0-9]{4}\.[0-9]+\.[0-9]+)", text, re.S)
    return m.groups() if m else None

check("README EN/FA agree on proven s-ui/cloudflared versions",
      proof_versions(readme) == proof_versions(readme_fa) and proof_versions(readme) is not None,
      f"EN={proof_versions(readme)} FA={proof_versions(readme_fa)}")

print(f"\n{len(failures)} failure(s)")
sys.exit(1 if failures else 0)
