"""gpudirect.peermem: nvidia_peermem vs OFED. (tests/test_peermem_equiv.py covers the decisions
against the bash they replaced; these cover the parts and the CLI.)"""

import os
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import peermem as pm

SV_LINE = "0x1BADB002\tib_register_peer_memory_client\tdrivers/infiniband/core/ib_uverbs\tEXPORT_SYMBOL\t\n"


@pytest.mark.parametrize(
    "text,kind",
    [
        ("", ("", "")),
        ("x: disagrees about version of symbol ib_register_peer_memory_client", ("peer", pm.SYM)),
        (
            "nvidia_peermem: disagrees about version of symbol ib_unregister_peer_memory_client",
            ("peer", "ib_unregister_peer_memory_client"),
        ),
        ("x: disagrees about version of symbol nvidia_p2p_get_pages", ("other", "nvidia_p2p_get_pages")),
        ("nvidia_peermem: Unknown symbol ib_register_peer_memory_client (err -2)", ("unknown_ib", pm.SYM)),
        # the peer-memory API wins over another symbol in the same messages
        (
            "x: disagrees about version of symbol foo\nx: disagrees about version of symbol "
            "ib_register_peer_memory_client",
            ("peer", pm.SYM),
        ),
    ],
)
def test_dmesg_kind(text, kind):
    assert pm.dmesg_kind(text) == kind


def test_symvers_entry_and_crc_norm():
    assert pm.symvers_entry("0x1\tprintk\tvmlinux\tEXPORT_SYMBOL\n" + SV_LINE) == ("0x1badb002", "ib_uverbs")
    assert pm.symvers_entry("0x1\tprintk\tvmlinux\tEXPORT_SYMBOL\n") is None
    assert pm.crc_norm("0xBEEF") == "0x0000beef" and pm.crc_norm("") == ""


def test_ofa_first_existing_directory_is_used(tmp_path):
    cands = [str(tmp_path) + c for c in pm.ofa_candidates("x86_64", "6.8.0-1")]
    os.makedirs(cands[2])  # /usr/src/ofa_kernel/default
    Path(cands[2], "Module.symvers").write_text(SV_LINE)
    o = pm.ofa("x86_64", "6.8.0-1", str(tmp_path))
    assert (o.used, o.symvers_crc, o.exporter) == (cands[2], "0x1badb002", "ib_uverbs")
    os.makedirs(cands[1])  # an earlier candidate without Module.symvers: the build uses it anyway
    o = pm.ofa("x86_64", "6.8.0-1", str(tmp_path))
    assert (o.used, o.symvers, o.symvers_crc) == (cands[1], "", "")
    assert o.exporter == "ib_uverbs" and o.exporter_from == cands[2] + "/Module.symvers"


def test_ofa_nothing():
    o = pm.ofa("x86_64", "6.8.0-1", "/nonexistent")
    assert (o.used, o.symvers, o.exporter, o.exporter_from) == ("", "", "ib_core", "")


def test_stale_examples():
    assert pm.stale(None).verdict == "stale"
    assert pm.stale("0x1", installed_crc="0x1", ofed_diag="ok").verdict == "ok"
    s = pm.stale("0x1", "/sv", "0x2", "0x2", "ib_core", "ok")
    assert s.verdict == "stale" and "/sv, which a rebuild uses, has 0x00000002" in s.why
    s = pm.stale("0x1", "/sv", "0x1", "0x2", "ib_core", "notloaded")
    assert s.verdict == "symvers_bad" and "/sv (what a rebuild uses) has 0x00000001" in s.detail
    # the installed CRC is ignored when an inbox/older ib_core is loaded: then Module.symvers decides
    assert pm.stale("0x1", "/sv", "0x1", "0x2", "ib_core", "stale").verdict == "ok"


def run_cli(*args):
    env = dict(os.environ, PYTHONPATH=str(Path(pm.__file__).parents[1]))
    cmd = [sys.executable, "-m", "gpudirect.peermem", *args]
    return subprocess.run(cmd, capture_output=True, text=True, env=env)


def test_cli(tmp_path):
    r = run_cli("ofa", "arch=x86_64", "kver=6.8.0-1", "root=" + str(tmp_path))
    assert r.returncode == 0 and "USED=\n" in r.stdout and "EXPORTER=ib_core\n" in r.stdout
    assert r.stdout.count("CANDIDATE=") == 4
    r = run_cli("stale", "no_import=1")
    assert r.stdout.startswith("VERDICT=stale\nWHY=was built without")
    r = run_cli("stale", "crc=0x1", "symvers=/sv", "symvers_crc=0x1", "ofed_diag=ok", "dmesg=" + pm.SYM)
    assert r.stdout == "VERDICT=ok\nWHY=\nDETAIL=\n"
    r = run_cli("verdict", "kver=k", "pcrc=0x1", "icrc=0x1", "built_from=/a", "built_from=/b", "missing=zstd")
    assert r.stdout.startswith("BAD=Couldn't read") and "SAY=Missing: zstd." in r.stdout
    assert r.stdout.endswith("ACTION=\nTARGET=\n")
    r = run_cli("verdict", "kver=k", "pcrc=0x1", "icrc=0x1")
    assert r.stdout.startswith("GOOD=nvidia_peermem matches the installed OFED ib_core (0x00000001)")
    r = run_cli("dmesg", "x: disagrees about version of symbol foo")
    assert r.stdout == "KIND=other\nSYMBOL=foo\n"


@pytest.mark.parametrize(
    "args",
    [[], ["bogus"], ["stale"], ["stale", "crc"], ["verdict", "kver=k", "pread=yes"], ["verdict", "nope=1"],
     ["ofa", "arch=x"], ["ofa", "arch=x", "kver=k", "extra=1"]],
)  # fmt: skip
def test_cli_usage_errors(args):
    r = run_cli(*args)
    assert r.returncode == 2 and "Traceback" not in r.stderr
    assert "python3 -m gpudirect.peermem verdict" in r.stderr  # the usage
