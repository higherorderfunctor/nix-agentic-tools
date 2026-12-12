#!/usr/bin/env python3
"""Write the measured Kiro 3.9.0 bundles for kas_sites.py and the AST probes.

Set KIRO_PKG to the prebuilt package. Run `python3 bundles.py <out-dir>` to
copy the launcher's KAS 0.66.153 and extract the TUI from the native binary.
"""
import hashlib
import os
import pathlib
import re
import subprocess
import sys

BINARY_SHA = "4e7d9aea7b7354ace92b3976cc22612d5350bd8bfa599caa71367607be492134"
KAS_SHA = "513e931c1dfde4e06b092e6702af7641b08899432f5bd1ff7e71a6d1dd8ab8f5"
TUI_SHA = "3b8640d751da2ff48d78482ae613363272c20dd47b50ef6d0139a800fee66055"
TUI_OFFSET = 71386731


def verify(name: str, data: bytes, expected: str) -> None:
    """Reject inputs that would give the probes evidence for a different release."""
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        sys.exit(f"{name}: sha256 {actual} != {expected}")


if len(sys.argv) != 2 or not os.environ.get("KIRO_PKG"):
    sys.exit(__doc__)
out = pathlib.Path(sys.argv[1])
bin_dir = pathlib.Path(os.environ["KIRO_PKG"]) / "bin"
binary = (bin_dir / ".kiro-cli-wrapped").read_bytes()
verify(".kiro-cli-wrapped", binary, BINARY_SHA)
launcher = (bin_dir / "kiro-cli").read_text()
server = re.search(r"^export KIRO_KAS_SERVER_PATH=\$\{KIRO_KAS_SERVER_PATH-'(/[^'\n]+)'\}$", launcher, re.M)
if not server:
    sys.exit("kiro-cli launcher: missing KIRO_KAS_SERVER_PATH default")
kas = pathlib.Path(server[1]).read_bytes()
# zstd stops at the unrelated bytes after the frame; verify its output instead of its exit code.
tui = subprocess.run(["zstd", "-dcq"], input=binary[TUI_OFFSET:], capture_output=True).stdout
verify("kas.js", kas, KAS_SHA)
verify("tui.js", tui, TUI_SHA)
out.mkdir(parents=True, exist_ok=True)
for name, data, digest in (("kas.js", kas, KAS_SHA), ("tui.js", tui, TUI_SHA)):
    (out / name).write_bytes(data)
    print(f"{out / name} {digest}")
