"""gpudirect.netsel: choosing cufile.json's rdma_dev_addr_list."""

import os
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import netsel
from gpudirect.netsel import RdmaIp, WekaNet

FIX = Path(__file__).parent / "fixtures"

# As captured from a Weka 4.4 client in DPDK mode: values aren't aligned under the headers
WEKA_RES = """ROLES       NODE ID  CORE ID
MANAGEMENT  0         <auto>
FRONTEND    1         <auto>

NET DEVICE  IDENTIFIER    DEFAULT GATEWAY  IPS           NETMASK  NETWORK LABEL  VLAN
ens65       0000:03:01.0  10.99.1.254     10.99.1.94        24
ens66       0000:03:02.0  10.99.1.254     10.99.1.243       24

Allow Protocols         false
Management IPs          10.99.1.165
"""


def test_parse_weka_resources():
    assert netsel.parse_weka_resources(WEKA_RES) == [
        WekaNet("ens65", "10.99.1.94", 24),
        WekaNet("ens66", "10.99.1.243", 24),
    ]


def test_parse_weka_resources_no_gateway_several_ips_no_mask():
    text = (
        "NET DEVICE  IDENTIFIER    DEFAULT GATEWAY  IPS           NETMASK  NETWORK LABEL  VLAN\n"
        "ib0         0000:03:01.0                   10.1.0.5,10.1.0.6  16\n"
        "ib1         0000:03:02.0                   10.2.0.5\n"
        "\n"
        "Management IPs          10.9.9.9\n"
    )
    assert netsel.parse_weka_resources(text) == [
        WekaNet("ib0", "10.1.0.5", 16),
        WekaNet("ib0", "10.1.0.6", 16),
        WekaNet("ib1", "10.2.0.5", 32),
    ]


def test_parse_weka_resources_udp_mode_or_empty():
    assert netsel.parse_weka_resources("") == []
    assert netsel.parse_weka_resources("NET DEVICE  IDENTIFIER  DEFAULT GATEWAY  IPS  NETMASK\n\n") == []


def test_parse_rdma_ips_skips_junk():
    assert netsel.parse_rdma_ips("10.0.0.1 ens1 mlx5_0/1 24\n\nbad line\n10.0.0.2 ens2 mlx5_1/1 x\n") == [
        RdmaIp("10.0.0.1", "ens1", "mlx5_0/1", 24)
    ]


MOUNTS = """sysfs /sys sysfs rw 0 0
10.0.1.5,10.0.1.6/fs1 /mnt/a wekafs rw 0 0
backend1+backend2/fs2 /mnt/b wekafs rw 0 0
gds-test /mnt/c wekafs rw 0 0
nosuch/fs3 /mnt/d wekafs rw 0 0
10.0.9.9/x /mnt/e nfs rw 0 0
"""


def test_weka_backends():
    names = {"backend1": "10.0.2.1", "backend2": "10.0.2.2"}
    got = netsel.weka_backends(MOUNTS, resolve=names.get)
    # bare fs name skipped (no backend), unresolvable skipped, non-wekafs ignored, sorted unique
    assert got == ["10.0.1.5", "10.0.1.6", "10.0.2.1", "10.0.2.2"]


@pytest.mark.parametrize(
    "a,b,prefix,same",
    [
        ("10.0.1.5", "10.0.1.200", 24, True),
        ("10.0.1.5", "10.0.2.5", 24, False),
        ("10.0.1.5", "10.0.200.1", 16, True),
        ("10.0.2.5", "10.0.3.9", 23, True),
        ("10.0.3.5", "10.0.4.9", 23, False),
        ("10.0.0.1", "10.0.0.1", 32, True),
        ("10.0.0.1", "10.0.0.2", 32, False),
        ("10.0.0.1", "192.168.0.1", 0, True),
        ("10.0.0.1", "not-an-ip", 24, False),
    ],
)
def test_same_net(a, b, prefix, same):
    assert netsel.same_net(a, b, prefix) is same


R65 = RdmaIp("10.99.1.94", "ens65", "mlx5_0/1", 24)
R66 = RdmaIp("10.99.1.243", "ens66", "mlx5_1/1", 24)
R67 = RdmaIp("172.16.0.5", "ens67", "mlx5_2/1", 24)
W65 = WekaNet("ens65", "10.99.1.94", 24)
W66 = WekaNet("ens66", "10.99.1.243", 24)


def test_detect_prefers_weka_nics_and_networks():
    assert netsel.detect([R65, R66, R67], [W65, W66], []) == (
        ["10.99.1.94", "10.99.1.243"],
        "on Weka's networks",
    )


def test_detect_by_netdev_name_even_on_another_subnet():
    r = RdmaIp("192.168.7.7", "ens65", "mlx5_0/1", 24)
    assert netsel.detect([r, R67], [W65], [])[0] == ["192.168.7.7"]


def test_detect_by_backend_network_uses_the_nics_prefix():
    assert netsel.detect([R65, R67], [], ["172.16.0.9"]) == (["172.16.0.5"], "on Weka's networks")
    assert netsel.detect([R65, R67], [], ["172.16.1.9"])[0] == ["10.99.1.94", "172.16.0.5"]


def test_detect_without_weka_info_takes_all():
    assert netsel.detect([R65, R67], [], []) == (["10.99.1.94", "172.16.0.5"], "")


def test_detect_no_match_takes_all_with_note():
    assert netsel.detect([R67], [W65], []) == (["172.16.0.5"], "none on Weka's networks, so all RDMA NIC IPs")


def test_detect_dedups_keeping_order():
    vlan = RdmaIp("10.99.1.94", "ens65.100", "mlx5_0/1", 24)
    assert netsel.detect([R66, R65, vlan], [], [])[0] == ["10.99.1.243", "10.99.1.94"]


def test_none_why_names_weka_nics_without_os_address():
    msg = netsel.none_why([], [W65, W66], [])
    assert "ens65 (Weka: 10.99.1.94/24) ens66 (Weka: 10.99.1.243/24)" in msg
    assert "DPDK" in msg
    assert "Weka backends: 10.0.0.1" in netsel.none_why([], [], ["10.0.0.1"])


def cfg(addrs=None, weka_write=None):
    c = {"properties": {}}
    if addrs is not None:
        c["properties"]["rdma_dev_addr_list"] = addrs
    if weka_write is not None:
        c["fs"] = {"weka": {"rdma_write_support": weka_write}}
    return c


def test_plan_empty_list_detects():
    p = netsel.plan(cfg([]), [R65, R66], [W65, W66])
    assert p.want == ["10.99.1.94", "10.99.1.243"]
    assert p.set_args == ["addrs=10.99.1.94,10.99.1.243", "weka_write=true"]
    assert p.why[0].startswith(
        "rdma_dev_addr_list=[10.99.1.94 (ens65 mlx5_0/1), 10.99.1.243 (ens66 mlx5_1/1)]"
    )
    assert "(on Weka's networks) (was [])" in p.why[0]
    assert p.none_why == ""


def test_plan_valid_list_is_kept():
    p = netsel.plan(cfg(["10.99.1.243"], True), [R65, R66])
    assert (p.want, p.set_args, p.why) == (["10.99.1.243"], [], [])


def test_plan_partly_valid_list_drops_only_the_bad():
    p = netsel.plan(cfg(["10.99.1.243", "192.168.9.9", "10.99.1.94"], True), [R65, R66])
    assert p.want == ["10.99.1.243", "10.99.1.94"]
    assert "not on an ACTIVE RDMA port: 192.168.9.9" in p.why[0]


def test_plan_all_bad_detects():
    p = netsel.plan(cfg(["192.168.9.9"], True), [R65])
    assert p.want == ["10.99.1.94"]


def test_plan_override_used_verbatim():
    p = netsel.plan(cfg([], True), [R65], override=["1.2.3.4"])
    assert p.set_args == ["addrs=1.2.3.4"]


def test_plan_nothing_detected_leaves_list_and_explains():
    p = netsel.plan(cfg([]), [], [W65])
    assert p.want == [] and p.set_args == ["weka_write=true"]
    assert "ens65 (Weka: 10.99.1.94/24)" in p.none_why


def test_plan_down_port_keeps_unchanged_list_if_nothing_detected():
    p = netsel.plan(cfg(["10.99.1.94"], True), [])
    assert p.set_args == [] and p.want == []


def run_cli(*args):
    env = dict(os.environ, PYTHONPATH=str(Path(netsel.__file__).parents[1]))
    return subprocess.run(
        [sys.executable, "-m", "gpudirect.netsel", *args], capture_output=True, text=True, env=env
    )


def test_cli(tmp_path):
    mounts = tmp_path / "mounts"
    mounts.write_text("10.99.1.10/fs /mnt/w wekafs rw 0 0\n")
    r = run_cli(
        "plan",
        "--cufile", str(FIX / "cufile.json"),
        "--rdma-ips", "10.99.1.94 ens65 mlx5_0/1 24\n172.16.0.5 ens67 mlx5_2/1 24\n",
        "--weka-resources", WEKA_RES,
        "--mounts", str(mounts),
    )  # fmt: skip
    assert r.returncode == 0, r.stderr
    lines = r.stdout.splitlines()
    assert "CUR=" in lines and "WANT=10.99.1.94" in lines
    assert "SET=addrs=10.99.1.94" in lines and "SET=weka_write=true" in lines


def test_cli_unparseable(tmp_path):
    bad = tmp_path / "c.json"
    bad.write_text("{")
    r = run_cli("plan", "--cufile", str(bad))
    assert r.returncode == 1 and r.stdout.startswith("ERROR=can't parse")
