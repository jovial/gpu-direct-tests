"""gpudirect.redact: what the support bundle hides, and what it must leave readable."""

import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import redact

REDACT_PY = Path(redact.__file__)


def r(**words):
    return redact.Redactor({k: v if isinstance(v, list) else [v] for k, v in words.items()}, hosts_file=None)


def test_self_host_is_always_host1():
    x = r(host=["other"], self="gpunode7")
    assert x.redact("other then gpunode7") == "host2 then host1"


def test_hostname_as_given_or_lowercase_not_any_case():
    x = r(self="h100")
    assert x.redact("node h100 has an NVIDIA H100") == "node host1 has an NVIDIA H100"
    x = r(self="GPUNode7")
    assert x.redact("GPUNode7 gpunode7 GPUNODE7") == "host1 host1 GPUNODE7"


def test_generic_and_short_names_are_not_redacted():
    x = r(host=["ubuntu", "weka", "ab"])
    assert x.redact("ubuntu weka ab") == "ubuntu weka ab"


def test_username_only_in_paths():
    x = r(user="will")
    assert x.redact("/home/will/x and will do 'will'") == "/home/user1/x and will do 'will'"
    assert x.redact('path="/home/will"') == 'path="/home/user1"'


def test_ipv4_consistent_and_grouped_by_24():
    x = r()
    out = x.redact("a 10.1.2.37 b 10.1.2.38 c 192.168.5.1 d 10.1.2.37.")
    assert out == "a 10.99.1.37 b 10.99.1.38 c 10.99.2.1 d 10.99.1.37."
    assert x.maps["ipv4"]["10.1.2.37"] == "10.99.1.37"


@pytest.mark.parametrize(
    "text",
    [
        "version: 4.4.10.183",
        "GDS release version: 1.9.1.3",
        "weka CLI: 4.4.10.183",
        "v4.2.10.29",
        "MLNX_OFED_LINUX-24.10-4.1.4.0",
        "127.0.0.1 0.0.0.0 255.255.255.0 224.0.0.1",
        "ff:ff:ff:ff:ff:ff 00:00:00:00:00:00",
        "Serial Number: N/A",
        "Serial Number : 0",
        "::1 ::",
    ],
)
def test_left_unchanged(text):
    assert r().redact(text) == text


def test_dotted_quad_under_version_column():
    text = "CONTAINER  STATE    VERSION\nclient     Running  4.4.10.183\n"
    assert r().redact(text) == text


def test_ipv4_mapped_ipv6_and_perftest_gid_use_the_ipv4_placeholder():
    x = r()
    assert x.redact("10.1.2.37") == "10.99.1.37"
    assert x.redact("::ffff:10.1.2.37") == "::ffff:10.99.1.37"
    gid = "GID: 00:00:00:00:00:00:00:00:00:00:255:255:010:001:002:037"
    assert x.redact(gid) == "GID: 00:00:00:00:00:00:00:00:00:00:255:255:10:99:01:37"


def test_ipv4_range():
    assert r().redact("pool 10.1.2.10-10.1.2.20") == "pool 10.99.1.10-10.99.1.20"


def test_ipv6_global():
    x = r()
    assert x.redact("addr 2001:db8:abcd::17 and 2001:db8:abcd::17") == "addr 2001:db8::1 and 2001:db8::1"


def test_uuid_guid_mac_serial():
    x = r()
    out = x.redact(
        "GPU UUID: GPU-5f3c1e2a-1b2c-4d5e-8f90-123456789abc\n"
        "node_guid: 0c42:a103:00c1:2f34\n"
        "link/ether 52:54:00:12:34:56 brd ff:ff:ff:ff:ff:ff\n"
        "Serial Number: 1324521012345\n"
    )
    assert "5f3c1e2a" not in out and "00000000-0000-0000-0000-000000000001" in out
    assert "0c42:a103" not in out and "GUID-1" in out
    assert "52:54:00:12:34:56" not in out and "02:00:00:00:00:01" in out and "ff:ff:ff:ff:ff:ff" in out
    assert "1324521012345" not in out and "SERIAL-1" in out


def test_weka_cluster_name_from_status():
    x = redact.Redactor({}, hosts_file=None, weka_status="    cluster: prodcluster01 (abc)\n")
    assert x.redact("prodcluster01") == "host1"


def test_hosts_file(tmp_path):
    hosts = tmp_path / "hosts"
    hosts.write_text("127.0.0.1 localhost\n10.0.0.5 storage-a.corp.example storage-a  # comment\n")
    x = redact.Redactor({}, hosts_file=str(hosts))
    assert x.redact("storage-a localhost") == "host1 localhost"  # numbered in order of first use


@pytest.fixture
def logdir(tmp_path):
    src = tmp_path / "gdcheck-gpunode7-20261202"
    (src / "diag").mkdir(parents=True)
    (src / "gdcheck-report.txt").write_text("host gpunode7 at 10.1.2.37 by /home/jdoe/run\n")
    (src / "diag" / "ip-addr.log").write_text("ens65 UP 10.1.2.37/24\n")
    (src / "diag" / "gpunode7-notes.log").write_text("hello\n")
    (src / "gpunode7-dir").mkdir()
    (src / "gpunode7-dir" / "f").write_text("x\n")
    for helper in redact.SKIP:
        (src / helper).write_text("not for the bundle\n")
    return src


def run_cli(logdir, *extra):
    dst = logdir.parent / "stage"
    dst.mkdir()
    mapfile = logdir.parent / "map.txt"
    p = subprocess.run(
        [sys.executable, "-I", str(REDACT_PY), str(logdir), str(dst), str(mapfile), logdir.name, *extra],
        capture_output=True,
        text=True,
    )
    return p, dst, mapfile


def all_text(root):
    out = []
    for dirpath, dirs, files in os.walk(root):
        out.extend(dirs + files)
        for f in files:
            out.append(Path(dirpath, f).read_text())
    return "\n".join(out)


def test_tree_cli(logdir):
    p, dst, mapfile = run_cli(logdir, "self=gpunode7", "user=jdoe")
    assert p.returncode == 0, p.stderr
    assert p.stdout.strip() == "gdcheck-host1-20261202"
    out = dst / "gdcheck-host1-20261202"
    text = all_text(out)
    for secret in ("gpunode7", "10.1.2.37", "/home/jdoe"):
        assert secret not in text
    assert (out / "diag" / "host1-notes.log").exists()
    assert (out / "host1-dir" / "f").exists()  # directory names are redacted too
    for helper in redact.SKIP:
        assert not (out / helper).exists()
    m = mapfile.read_text()
    assert re.search(r"host\s+host1\s+gpunode7", m) and re.search(r"ipv4\s+10\.99\.1\.37\s+10\.1\.2\.37", m)


def test_tree_cli_fails_on_unreadable_file(logdir):
    if os.geteuid() == 0:
        pytest.skip("root can read anything")
    (logdir / "diag" / "ip-addr.log").chmod(0)
    p, _dst, _map = run_cli(logdir, "self=gpunode7")
    assert p.returncode != 0


def test_cli_usage():
    p = subprocess.run([sys.executable, "-I", str(REDACT_PY)], capture_output=True, text=True)
    assert p.returncode == 2
