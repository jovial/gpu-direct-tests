#!/usr/bin/env python3
"""Build single-file copies of the scripts: each one you can copy to a node on its own.

    python3 tools/build-dist.py [--out DIR] [--version VERSION]

The scripts that call Python helpers (gpy) get src/gpudirect/ appended, zipped and base64-encoded
after a __GPUDIRECT_ZIP__ line; their GPUDIRECT_SRC line points gpy at that (zip:<the script>).
Nothing else in them changes. The other files are copied as they are. The output is the same for
the same sources (fixed zip timestamps), and SHA256SUMS lists it.

CI builds this on every push and publishes it as release assets (see .github/workflows/dist.yml).
"""

import argparse
import base64
import hashlib
import io
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
# script -> its name in the output
WITH_HELPERS = {
    "gdcheck.sh": "gdcheck.sh",
    "install-deps.sh": "install-deps.sh",
    "tools/peermem-check.sh": "peermem-check.sh",
    "tools/gds-bench.sh": "gds-bench.sh",
}
AS_IS = {
    "tools/gdr-vm-test.sh": "gdr-vm-test.sh",
    "tools/gdr-verify.c": "gdr-verify.c",  # (gdr-vm-test.sh needs it next to it)
    "tools/gdr-perftest-2node.sh": "gdr-perftest-2node.sh",
    "tools/esxi-gdcheck.sh": "esxi-gdcheck.sh",
    "src/gpudirect/redact.py": "redact.py",  # (esxi-gdcheck.sh needs it next to it)
}
SRC_LINE = re.compile(r"^GPUDIRECT_SRC=\$\{GPUDIRECT_SRC-\$SELF_DIR/(\.\./)?src\}$", re.M)
MARK = "__GPUDIRECT_ZIP__"


def package_zip() -> bytes:
    """src/gpudirect/*.py, zipped with fixed timestamps (the same sources give the same bytes)."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for p in sorted((REPO / "src" / "gpudirect").glob("*.py")):
            info = zipfile.ZipInfo("gpudirect/" + p.name, date_time=(1980, 1, 1, 0, 0, 0))
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, p.read_bytes())
    return buf.getvalue()


def single_file(script: str, version: str, blob: bytes) -> str:
    text = (REPO / script).read_text()
    if len(SRC_LINE.findall(text)) != 1:
        raise SystemExit("%s: expected one GPUDIRECT_SRC=${GPUDIRECT_SRC-$SELF_DIR/...src} line" % script)
    if re.search("^%s$" % MARK, text, re.M):
        raise SystemExit("%s already contains %s" % (script, MARK))
    line = (
        "# (single-file build %s: the Python helpers are zipped at the end of this file)\n"
        "GPUDIRECT_BUILD=%s\n"
        'GPUDIRECT_SRC=${GPUDIRECT_SRC-zip:$(readlink -f "${BASH_SOURCE[0]:-$0}")}' % (version, version)
    )
    text = SRC_LINE.sub(lambda _m: line, text)
    # bash stops reading at exit, so it never parses what follows
    return text.rstrip("\n") + "\nexit $?\n%s\n%s" % (MARK, base64.encodebytes(blob).decode())


def git_version() -> str:
    try:
        out = subprocess.run(
            ["git", "-C", str(REPO), "describe", "--always", "--dirty", "--tags", "--match", "v*"],
            capture_output=True,
            text=True,
            check=True,
        )
        return out.stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def main(argv):
    ap = argparse.ArgumentParser(prog="build-dist.py")
    ap.add_argument("--out", default=str(REPO / "dist" / "scripts"))
    ap.add_argument("--version", default="")
    a = ap.parse_args(argv)
    version = a.version or git_version()
    if not re.fullmatch(r"[\w.+-]+", version):
        raise SystemExit("bad version: %r" % version)
    out = Path(a.out)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    blob = package_zip()
    for src, name in WITH_HELPERS.items():
        (out / name).write_text(single_file(src, version, blob))
    for src, name in AS_IS.items():
        shutil.copyfile(REPO / src, out / name)
    for p in out.iterdir():
        p.chmod(0o755 if p.suffix == ".sh" else 0o644)
    sums = ["%s  %s\n" % (hashlib.sha256(p.read_bytes()).hexdigest(), p.name) for p in sorted(out.iterdir())]
    (out / "SHA256SUMS").write_text("".join(sums))
    (out / "SHA256SUMS").chmod(0o644)
    print("%s: %s (%s)" % (out, " ".join(sorted(p.name for p in out.iterdir())), version))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
