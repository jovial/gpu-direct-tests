"""Choose cufile.json's rdma_dev_addr_list: this node's RDMA NIC IPs that WekaFS GDS should use.

    python3 -m gpudirect.netsel plan --cufile JSON --rdma-ips TEXT [--weka-resources TEXT]
                                     [--mounts FILE] [--addrs A,B]

--rdma-ips: "<ip> <netdev> <rdma dev/port> <prefix len>" lines, one per IPv4 address on (or stacked
on) the netdev of an ACTIVE RDMA port. --weka-resources: the output of "weka local resources" for
the running client containers. --mounts: /proc/mounts (wekafs sources name the backends).

Prints what install-deps should change, one KEY=value per line:
    CUR=<current list>  WANT=<list to write>  SET=addrs=A,B  SET=weka_write=true  WHY=<reason>
    NONE_WHY=<why no address could be chosen>
or ERROR=<reason> (exit 1) when the cufile.json can't be parsed.
"""

import argparse
import ipaddress
import re
import socket
import sys
from typing import Dict, List, NamedTuple, Optional, Sequence, Tuple

from gpudirect import cufile


class RdmaIp(NamedTuple):
    ip: str
    netdev: str
    rdma: str  # rdma device/port, e.g. mlx5_0/1
    prefix: int


class WekaNet(NamedTuple):
    netdev: str
    ip: str
    prefix: int


IPV4 = re.compile(r"^\d+(?:\.\d+){3}$")
IPV4_LIST = re.compile(r"^\d+(?:\.\d+){3}(?:,\d+(?:\.\d+){3})*$")


def parse_rdma_ips(text: str) -> List[RdmaIp]:
    out = []
    for line in text.splitlines():
        f = line.split()
        if len(f) >= 4 and IPV4.match(f[0]) and f[3].isdigit():
            out.append(RdmaIp(f[0], f[1], f[2], int(f[3])))
    return out


def parse_weka_resources(text: str) -> List[WekaNet]:
    """The dataplane NICs from "weka local resources" output: its NET DEVICE table. Values aren't
    aligned exactly under the headers, so tokens are placed by where they end: the IPs are the
    first token ending at or after the IPS column (the gateway column, also IPv4, ends before it),
    the netmask the number after them."""
    out: List[WekaNet] = []
    col = 0
    for line in text.splitlines():
        if line.startswith("NET DEVICE"):
            col = line.find(" IPS ") + 1
            continue
        if not col:
            continue
        if not line.strip():
            col = 0
            continue
        ips, mask = None, 32
        for m in re.finditer(r"\S+", line):
            if m.end() - 1 < col:
                continue
            t = m.group(0)
            if ips is None and IPV4_LIST.match(t):
                ips = t
            elif ips is not None and t.isdigit():
                mask = int(t)
                break
        if ips:
            dev = line.split()[0]
            out.extend(WekaNet(dev, ip, mask) for ip in ips.split(","))
    return sorted(set(out))


def resolve4(host: str) -> Optional[str]:
    try:
        infos = socket.getaddrinfo(host, None, socket.AF_INET)
    except (OSError, UnicodeError):
        return None
    return infos[0][4][0] if infos else None


def weka_backends(mounts_text: str, resolve=resolve4) -> List[str]:
    """Backend IPv4 addresses from the sources of wekafs mounts ("10.0.1.5,10.0.1.6/fs" or
    "host1+host2/fs", as df shows them). A bare filesystem name (local client mount) names none;
    names that don't resolve are skipped."""
    out = set()
    for line in mounts_text.splitlines():
        f = line.split()
        if len(f) < 3 or f[2] != "wekafs" or "/" not in f[0]:
            continue
        for h in re.split(r"[,+]", f[0].split("/", 1)[0]):
            if not h:
                continue
            ip = h if IPV4.match(h) else resolve(h)
            if ip:
                out.add(ip)
    return sorted(out)


def same_net(a: str, b: str, prefix: int) -> bool:
    try:
        return ipaddress.IPv4Address(b) in ipaddress.IPv4Network("%s/%d" % (a, prefix), strict=False)
    except ValueError:
        return False


def detect(rdma: Sequence[RdmaIp], weka: Sequence[WekaNet], backends: Sequence[str]) -> Tuple[List[str], str]:
    """IPs for rdma_dev_addr_list and a note on how they were chosen. Prefers those on a Weka
    dataplane NIC, on the same network as a Weka dataplane IP (Weka's prefix), or on a backend's
    network (the NIC's prefix); else all of them."""
    pick: List[str] = []
    note = ""
    if weka or backends:
        for r in rdma:
            if any(w.netdev == r.netdev or same_net(w.ip, r.ip, w.prefix) for w in weka) or any(
                same_net(r.ip, b, r.prefix) for b in backends
            ):
                pick.append(r.ip)
        if pick:
            note = "on Weka's networks"
    if not pick:
        pick = [r.ip for r in rdma]
        if pick and (weka or backends):
            note = "none on Weka's networks, so all RDMA NIC IPs"
    return list(dict.fromkeys(pick)), note


def describe(ips: Sequence[str], rdma: Sequence[RdmaIp]) -> str:
    """'ip (netdev rdma-dev/port), ...'."""
    by_ip: Dict[str, RdmaIp] = {}
    for r in rdma:
        by_ip.setdefault(r.ip, r)
    return ", ".join(
        "%s (%s %s)" % (ip, by_ip[ip].netdev, by_ip[ip].rdma) if ip in by_ip else ip for ip in ips
    )


def none_why(rdma: Sequence[RdmaIp], weka: Sequence[WekaNet], backends: Sequence[str]) -> str:
    """Why no address could be chosen, naming Weka's NICs that have no OS address."""
    have = {r.netdev for r in rdma}
    missing = ["%s (Weka: %s/%d)" % (w.netdev, w.ip, w.prefix) for w in weka if w.netdev not in have]
    if missing:
        return (
            "no IPv4 address in the OS on Weka's dataplane NICs %s: in DPDK mode those IPs exist only "
            "inside Weka, and cuFile finds its RDMA NICs by OS address. Give each NIC an OS address on "
            "Weka's data network (netplan), then re-run, or pass --cufile-addrs A,B" % " ".join(missing)
        )
    extra = " (Weka backends: %s)" % " ".join(backends) if backends else ""
    return (
        "no IPv4 address on an ACTIVE RDMA port found%s. Configure the NIC IPs, or pass --cufile-addrs A,B"
        % extra
    )


class Plan(NamedTuple):
    cur: List[str]
    want: List[str]
    set_args: List[str]  # for "gpudirect.cufile set"
    why: List[str]
    none_why: str


def plan(
    cfg: dict,
    rdma: Sequence[RdmaIp],
    weka: Sequence[WekaNet] = (),
    backends: Sequence[str] = (),
    override: Optional[Sequence[str]] = None,
) -> Plan:
    """What to change in cufile.json. The address list: the override if given; else kept if every
    entry is on an ACTIVE RDMA port; if only some are, the others are dropped (a hand-picked list,
    e.g. one NIC per GPU, stays); if none are, or it's empty, detected."""
    cur = list(cufile.get(cfg, "properties", "rdma_dev_addr_list") or [])
    on_port = {r.ip for r in rdma}
    bad = [ip for ip in cur if ip not in on_port]
    note = ""
    if override:
        want = list(override)
    elif cur and bad and len(set(cur) - set(bad)) > 0:
        want = [ip for ip in cur if ip not in bad]
    elif not cur or bad:
        want, note = detect(rdma, weka, backends)
    else:
        want = cur
    set_args: List[str] = []
    why: List[str] = []
    if want and want != cur:
        set_args.append("addrs=" + ",".join(want))
        why.append(
            "rdma_dev_addr_list=[%s]%s (was [%s]%s)"
            % (
                describe(want, rdma),
                " (%s)" % note if note else "",
                ", ".join(cur),
                "; not on an ACTIVE RDMA port: " + " ".join(bad) if bad else "",
            )
        )
    if cufile.get(cfg, "fs", "weka", "rdma_write_support") is not True:
        set_args.append("weka_write=true")
        why.append("fs.weka.rdma_write_support=true (GPU-direct writes to WekaFS)")
    return Plan(cur, want, set_args, why, "" if want else none_why(rdma, weka, backends))


def main(argv: List[str]) -> int:
    ap = argparse.ArgumentParser(prog="python3 -m gpudirect.netsel")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--cufile", required=True)
    p.add_argument("--rdma-ips", default="")
    p.add_argument("--weka-resources", default="")
    p.add_argument("--mounts")
    p.add_argument("--addrs", default="")
    a = ap.parse_args(argv)

    try:
        cfg = cufile.load(a.cufile)
    except (OSError, ValueError) as e:
        print("ERROR=can't parse %s: %s" % (a.cufile, str(e).replace("\n", " ")))
        return 1
    weka = parse_weka_resources(a.weka_resources)
    backends: List[str] = []
    if a.mounts:
        try:
            with open(a.mounts) as f:
                backends = weka_backends(f.read())
        except OSError:
            pass
    override = [x for x in a.addrs.split(",") if x] or None
    pl = plan(cfg, parse_rdma_ips(a.rdma_ips), weka, backends, override)
    print("CUR=" + ",".join(pl.cur))
    print("WANT=" + ",".join(pl.want))
    for s in pl.set_args:
        print("SET=" + s)
    for w in pl.why:
        print("WHY=" + w)
    if pl.none_why:
        print("NONE_WHY=" + pl.none_why)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
