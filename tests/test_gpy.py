"""The Python side of the scripts' gpy wrapper, as it runs a single-file build's embedded zip."""

import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
# the code gpy passes to python3 -I -c (the same in every script: tests/bats/contract.bats)
GPY_CODE = re.search(r"-I -c '(.*?)' \"\$GPUDIRECT_SRC\"", (REPO / "gdcheck.sh").read_text(), re.S).group(1)


@pytest.fixture(scope="module")
def built(tmp_path_factory):
    out = tmp_path_factory.mktemp("dist")
    subprocess.run([sys.executable, str(REPO / "tools" / "build-dist.py"), "--out", str(out)], check=True)
    return out / "peermem-check.sh"


def gpy(src, *args, pre="", tmpdir=None):
    env = dict(os.environ, TMPDIR=str(tmpdir)) if tmpdir else None
    cmd = [sys.executable, "-I", "-c", pre + GPY_CODE, src, *args]
    return subprocess.run(cmd, capture_output=True, text=True, env=env)


def test_zip_via_memfd(built):
    r = gpy("zip:%s" % built, "gpudirect.peermem", "dmesg", "x: disagrees about version of symbol foo")
    assert (r.returncode, r.stdout) == (0, "KIND=other\nSYMBOL=foo\n")


@pytest.mark.parametrize("how", ["missing", "failing"])
def test_zip_without_memfd_uses_a_temp_file_and_removes_it(built, tmp_path, how):
    if how == "missing":
        pre = 'import os\nos.__dict__.pop("memfd_create", None)\n'
    else:  # e.g. seccomp: the call fails
        pre = "import os\ndef _no(*a):\n    raise OSError(38, 'ENOSYS')\nos.memfd_create = _no\n"
    r = gpy("zip:%s" % built, "gpudirect.peermem", "dmesg", "", pre=pre, tmpdir=tmp_path)
    assert (r.returncode, r.stdout) == (0, "KIND=\nSYMBOL=\n"), r.stderr
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("src", ["zip:/nonexistent", "zip:" + str(REPO / "gdcheck.sh")])
def test_zip_unreadable_or_without_payload_is_exit_2(src):
    r = gpy(src, "gpudirect.peermem", "dmesg", "x")
    assert r.returncode == 2 and "no Python helpers in" in r.stderr and "Traceback" not in r.stderr
