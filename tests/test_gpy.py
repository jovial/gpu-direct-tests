"""The Python side of the scripts' gpy wrapper, as it runs a single-file build's embedded zip."""

import os
import re
import subprocess
import sys
import threading
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
# the code gpy passes to python3 -I -c (the same in every script: tests/bats/contract.bats)
GPY_CODE = re.search(r"-I -c '(.*?)' \"\$GPUDIRECT_SRC\"", (REPO / "gdcheck.sh").read_text(), re.S).group(1)

# Any attempt to put the package on disk fails the run
NO_DISK = """import os, tempfile
def _no(*a, **k):
    raise AssertionError("gpy tried to write a file")
os.__dict__.pop("memfd_create", None)
tempfile.mkstemp = tempfile.mkdtemp = tempfile.NamedTemporaryFile = _no
"""


@pytest.fixture(scope="module")
def payload(tmp_path_factory):
    """A single-file build's GPUDIRECT_ZIP value, as gpy passes it on fd 9 (a here-string)."""
    out = tmp_path_factory.mktemp("dist")
    subprocess.run([sys.executable, str(REPO / "tools" / "build-dist.py"), "--out", str(out)], check=True)
    text = (out / "peermem-check.sh").read_text()
    return text.split("\nGPUDIRECT_ZIP='", 1)[1].split("'\n", 1)[0] + "\n"


def run_fd9(cmd, fd9):
    """cmd with fd9 (text) readable on its fd 9, as bash's 9<<<"$GPUDIRECT_ZIP" gives it (None: closed)."""
    if fd9 is None:
        return subprocess.run(cmd, capture_output=True, text=True)
    r, w = os.pipe()
    # (written from a thread: a payload bigger than the pipe's buffer mustn't block)
    writer = threading.Thread(target=_write_all, args=(w, fd9.encode()))
    writer.start()
    saved = os.dup(9) if _is_open(9) else None
    os.dup2(r, 9)
    os.close(r)
    try:
        return subprocess.run(cmd, capture_output=True, text=True, pass_fds=(9,))
    finally:
        os.close(9)
        if saved is not None:
            os.dup2(saved, 9)
            os.close(saved)
        writer.join()


def _write_all(fd, data):
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
    except BrokenPipeError:  # (the child stopped reading: its result says why)
        pass


def _is_open(fd):
    try:
        os.fstat(fd)
        return True
    except OSError:
        return False


def gpy(fd9, *args, pre=NO_DISK):
    """gpy's python in a single-file build (GPUDIRECT_SRC=zip:)."""
    return run_fd9([sys.executable, "-I", "-c", pre + GPY_CODE, "zip:", *args], fd9)


def test_imports_from_memory(payload):
    r = gpy(payload, "gpudirect.peermem", "dmesg", "x: disagrees about version of symbol foo")
    assert (r.returncode, r.stdout) == (0, "KIND=other\nSYMBOL=foo\n"), r.stderr


def test_package_modules_import_each_other(payload):
    """netsel imports cufile: submodules come from the zip too."""
    r = gpy(payload, "gpudirect.netsel", "plan", "--cufile", str(REPO / "tests/fixtures/cufile.json"))
    assert r.returncode == 0 and "WANT=" in r.stdout, r.stderr


def test_tracebacks_show_the_module_and_line(payload):
    """A crash in a helper names its module in the zip, with the failing line's source."""
    code = GPY_CODE.replace(
        "runpy.run_module(", "import gpudirect.cufile as c; c.loads(None); runpy.run_module("
    )
    r = run_fd9([sys.executable, "-I", "-c", NO_DISK + code, "zip:", "gpudirect.cufile"], payload)
    assert 'File "single-file-build/gpudirect/cufile.py", line' in r.stderr, r.stderr
    assert "len(" in r.stderr or "for " in r.stderr  # the source line, from the zip


@pytest.mark.parametrize(
    "fd9", [None, "", "not base64 ~~~\n", "aGVsbG8=\n"], ids=["closed", "empty", "junk", "not-zip"]
)
def test_no_payload_is_exit_2(fd9):
    r = gpy(fd9, "gpudirect.peermem", "dmesg", "x")
    assert r.returncode == 2 and "no Python helpers on fd 9" in r.stderr and "Traceback" not in r.stderr


def test_payload_bigger_than_a_pipe_buffer(payload):
    """Padding base64 ignores (newlines) pushes it past 64 KiB, the pipe's buffer."""
    r = gpy(payload + "\n" * 200_000, "gpudirect.peermem", "dmesg", "")
    assert (r.returncode, r.stdout) == (0, "KIND=\nSYMBOL=\n"), r.stderr
