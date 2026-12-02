"""gpudirect.cufile: parsing and editing cufile.json (comments, trailing commas)."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import cufile

FIX = Path(__file__).parent / "fixtures"


def test_strip_comments_keeps_strings():
    src = '{\n // "a": 1\n "p": "x // y /* z */", /* "b": 2 */ "q": [1, 2,],\n}'
    assert cufile.loads(src) == {"p": "x // y /* z */", "q": [1, 2]}


def test_escaped_quote_in_string():
    assert cufile.loads(r'{"a": "say \"hi\" // not a comment"}') == {"a": 'say "hi" // not a comment'}


def test_top_level_must_be_object():
    with pytest.raises(ValueError):
        cufile.loads("[1, 2]")


def test_show_shipped_default():
    lines = cufile.show(cufile.load(str(FIX / "cufile.json")))
    assert "allow_compat_mode=true" in lines
    assert "rdma_dev_addr_list=" in lines
    assert "weka_rdma_write_support=false" in lines


def test_show_missing_keys_are_empty():
    assert cufile.show({}) == [
        "allow_compat_mode=",
        "rdma_dev_addr_list=",
        "use_poll_mode=",
        "max_direct_io_size_kb=",
        "weka_rdma_write_support=",
        "logging_level=",
        "gds_rdma_write_support=",
    ]


@pytest.mark.parametrize("compat", [False, True])
def test_test_copy(compat):
    cfg = {"properties": {"allow_compat_mode": not compat, "x": 1}, "logging": {"level": "ERROR"}}
    out = cufile.test_copy(cfg, compat, "/logs")
    assert out["properties"] == {"allow_compat_mode": compat, "x": 1}
    assert out["logging"] == {"dir": "/logs", "level": "INFO"}
    assert cfg["properties"]["allow_compat_mode"] is (not compat)  # input not modified


def expect(src, addrs=None, weka_write=None):
    cfg = cufile.loads(src)
    if addrs is not None:
        cfg.setdefault("properties", {})["rdma_dev_addr_list"] = addrs
    if weka_write is not None:
        cfg.setdefault("fs", {}).setdefault("weka", {})["rdma_write_support"] = weka_write
    return cfg


def test_edit_shipped_default_in_place():
    """On the file libcufile installs: only the two values change, every comment stays."""
    src = (FIX / "cufile.json").read_text()
    out, in_place = cufile.edit(src, ["10.0.0.1", "10.0.0.2"], True)
    assert in_place
    assert cufile.loads(out) == expect(src, ["10.0.0.1", "10.0.0.2"], True)
    changed = [(a, b) for a, b in zip(src.splitlines(), out.splitlines()) if a != b]
    assert len(changed) == 2
    assert len(src.splitlines()) == len(out.splitlines())
    assert '"10.0.0.1", "10.0.0.2"' in changed[0][1]
    assert "true" in changed[1][1]


CASES = {
    "missing weka inside fs": '{\n "fs": { "nfs": {"rdma_write_support": false} },\n "properties": {}\n}',
    "empty object": "{}",
    "only a comment": "{ // nothing here\n}",
    "comment marker in a string": '{ "p": "a // b", "properties": { "x": 1 } }',
    "commented-out key": (
        '{\n // "properties": { "rdma_dev_addr_list": ["1.1.1.1"] },\n "properties": {"x": 1}\n}'
    ),
    "block comment with braces": '{ /* "fs": { "weka": {} } */ "properties": { "rdma_dev_addr_list": [ ] } }',
    "trailing comma": '{ "properties": { "rdma_dev_addr_list": [ ], }, }',
}


@pytest.mark.parametrize("src", CASES.values(), ids=CASES.keys())
def test_edit_cases_give_the_wanted_config(src):
    out, _ = cufile.edit(src, ["1.2.3.4"], True)
    assert cufile.loads(out) == expect(src, ["1.2.3.4"], True)


def test_edit_keeps_comments():
    src = '{\n  // keep me\n  "properties": {\n    /* and me */\n    "rdma_dev_addr_list": [ ]\n  }\n}\n'
    out, in_place = cufile.edit(src, ["1.2.3.4"])
    assert in_place
    assert "// keep me" in out and "/* and me */" in out


def test_edit_never_adds_trailing_commas():
    """libcufile's parser takes comments but maybe not trailing commas: inserting into an empty
    object mustn't leave one."""
    out, _ = cufile.edit("{}", ["1.2.3.4"], True)
    assert json.loads(out)  # plain JSON: no comments, no trailing commas


def test_edit_ambiguous_falls_back_to_plain_json():
    """A nested "properties" before the top-level one: the in-place edit lands in the wrong place,
    the check catches it, and the whole file is rewritten (correctly, without comments)."""
    src = (
        '{ "x": { "properties": { "rdma_dev_addr_list": [] } }, "properties": { "rdma_dev_addr_list": [] } }'
    )
    out, in_place = cufile.edit(src, ["1.2.3.4"])
    assert not in_place
    assert json.loads(out) == expect(src, ["1.2.3.4"])


def run_cli(*args):
    env = dict(os.environ, PYTHONPATH=str(Path(cufile.__file__).parents[1]))
    return subprocess.run(
        [sys.executable, "-m", "gpudirect.cufile", *args], capture_output=True, text=True, env=env
    )


def test_cli_show_and_unparseable(tmp_path):
    r = run_cli("show", str(FIX / "cufile.json"))
    assert r.returncode == 0 and "allow_compat_mode=true" in r.stdout
    bad = tmp_path / "bad.json"
    bad.write_text("{ not json")
    r = run_cli("show", str(bad))
    assert r.returncode == 1 and r.stdout.startswith("ERROR=")


def test_cli_strict_and_compat(tmp_path):
    for cmd, compat in (("strict", False), ("compat", True)):
        out = tmp_path / (cmd + ".json")
        assert run_cli(cmd, str(FIX / "cufile.json"), str(out), "/logs").returncode == 0
        cfg = json.loads(out.read_text())
        assert cfg["properties"]["allow_compat_mode"] is compat
        assert cfg["logging"] == {"dir": "/logs", "level": "INFO"}


def test_cli_set(tmp_path):
    r = run_cli("set", str(FIX / "cufile.json"), "addrs=10.0.0.1", "weka_write=true")
    assert r.returncode == 0 and r.stderr == ""
    assert cufile.get(cufile.loads(r.stdout), "properties", "rdma_dev_addr_list") == ["10.0.0.1"]
    assert run_cli("set", str(FIX / "cufile.json"), "bogus=1").returncode == 2


def test_tool_shim_still_works():
    shim = Path(cufile.__file__).parents[2] / "tools" / "cufile-tool.py"
    r = subprocess.run(
        [sys.executable, str(shim), "show", str(FIX / "cufile.json")], capture_output=True, text=True
    )
    assert r.returncode == 0 and "allow_compat_mode=true" in r.stdout
