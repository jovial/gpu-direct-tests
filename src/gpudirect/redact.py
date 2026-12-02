#!/usr/bin/env python3
"""Redact a gdcheck / esxi-gdcheck log directory for a support bundle.

    redact.py SRC DSTPARENT MAPFILE BASENAME [self=H] [host=H] [domain=D] [user=U]...

Writes a redacted copy of SRC to DSTPARENT/<redacted BASENAME>, prints that name, and writes
placeholder -> original to MAPFILE (which stays with the user). Any error exits non-zero: the
callers then make no bundle rather than an unredacted one.

Standalone and stdlib only: esxi-gdcheck.sh runs it with the ESXi host's python (3.8), so it must not
import the rest of the package.
"""

import ipaddress
import os
import re
import sys

# Generic names that are never redacted: as a host/user name they identify nothing, and
# replacing them would mangle unrelated text (os-release, library paths, product names).
GENERIC = {
    "localhost",
    "localdomain",
    "localhost.localdomain",
    "ubuntu",
    "debian",
    "rocky",
    "rhel",
    "centos",
    "fedora",
    "almalinux",
    "linux",
    "weka",
    "storage",
    "nvidia",
    "cuda",
    "gpu",
    "node",
    "host",
    "admin",
    "user",
    "test",
    "root",
    "nobody",
    "daemon",
    "local",
    "lib",
    "share",
    "bin",
    "opt",
    "data",
    "home",
    "mnt",
    "tmp",
    "var",
    "usr",
    "etc",
    "cloud-user",
    "ec2-user",
    "none",
    "unknown",
    "example",
    "mellanox",
}

# Helper files the scripts keep in the log dir that never go in a bundle
SKIP = {".created-dirs", "cufile_tool.py", "redact.py", "redaction-map.txt", "redact-errors.log"}

# Placeholders that contain an IPv4 (e.g. '::ffff:10.99.1.5') are wrapped in these until the end
# of redact(), so the IPv4 rule doesn't redact them a second time.
P0, P1 = "\ue000", "\ue001"

V4 = r"\d{1,3}(?:\.\d{1,3}){3}"
# A dotted quad right after one of these words is a version, not an address
# ('GDS release version: 1.9.1.3', 'weka CLI: 4.4.10.183', 'v4.2.10.29').
VERSION_BEFORE = re.compile(r"(?i)\b(?:version|release|ver|rev|cli|firmware|fw|driver|v)\W{0,3}$")
TABLE_HEADER = re.compile(r"[A-Z][A-Z0-9_ /().#-]*")
NOT_A_SERIAL = re.compile(r"(?i)^(?:\[?n/?a\]?|not|none|unknown|0+|to)$")


def host_fmt(n):
    return "host%d" % n


def in_version_column(s, start):
    """True if start is under a 'VERSION' column of an all-caps table header (weka local ps)."""
    ls = s.rfind("\n", 0, start) + 1
    col = start - ls
    for line in reversed(s[max(0, ls - 4000) : ls].splitlines()[-20:]):
        if not TABLE_HEADER.fullmatch(line.strip()):
            continue
        m = re.search(r"(?<![A-Z])VERSION(?![A-Z])", line)
        if m and abs(m.start() - col) <= 2:
            return True
    return False


class Redactor:
    """Replaces identifying values with consistent placeholders; remembers the mapping."""

    def __init__(self, words=None, hosts_file="/etc/hosts", weka_status=None):
        """words: {'self'|'host'|'domain'|'user': [names]}. Host names from hosts_file and the
        Weka cluster name from the weka_status text are added."""
        self.words = {"self": [], "host": [], "domain": [], "user": []}
        for kind, vals in (words or {}).items():
            for v in vals:
                self.add(kind, v)
        if weka_status:
            m = re.search(r"^\s*cluster:\s*(\S+)", weka_status, re.M)
            if m:
                self.add("host", m.group(1))
        if hosts_file:
            try:
                with open(hosts_file) as f:
                    for line in f:
                        for n in line.split("#")[0].split()[1:]:
                            self.add("host", n)
            except OSError:
                pass
        self.maps = {}  # kind -> {original: placeholder}
        self.nets = {}  # IPv4 /24 prefix -> number
        for h in self.words["self"]:  # this node is always host1, whatever order names turn up in
            self.ph("host", h, host_fmt)
        self.rules = self._word_rules() + self._value_rules()

    def add(self, kind, val):
        val = val.strip()
        if (
            kind in self.words
            and len(val) >= 3
            and val.lower() not in GENERIC
            and not val.startswith(("localhost", "ip6-"))
            and val not in self.words[kind]
        ):
            self.words[kind].append(val)

    def ph(self, kind, orig, fmt):
        d = self.maps.setdefault(kind, {})
        if orig not in d:
            d[orig] = fmt(len(d) + 1)
        return d[orig]

    # ---------------------------------------------------------------- IPv4 ---
    def map_v4(self, s):
        """Placeholder for dotted-quad s, or None if it isn't an address worth hiding."""
        try:
            ip = ipaddress.IPv4Address(s)
        except ValueError:
            return None
        if ip.is_loopback or ip.is_unspecified or ip.is_multicast or s.startswith(("255.", "0.")):
            return None
        net, last = s.rsplit(".", 1)  # keep /24 grouping and the host octet
        if net not in self.nets:
            self.nets[net] = len(self.nets) + 1
        new = "10.99.%d.%s" % (self.nets[net], last)
        self.maps.setdefault("ipv4", {})[s] = new
        return P0 + new + P1

    def _v4(self, m):
        s, start = m.group(0), m.start()
        if VERSION_BEFORE.search(m.string[max(0, start - 30) : start]) or in_version_column(m.string, start):
            return s
        return self.map_v4(s) or s

    def _v4_range(self, m):
        return "%s-%s" % (self.map_v4(m.group(1)) or m.group(1), self.map_v4(m.group(2)) or m.group(2))

    # ---------------------------------------------------------------- IPv6 ---
    def _v6(self, m):
        s = m.group(0)
        if s.count(":") < 2:
            return s
        try:
            ip = ipaddress.IPv6Address(s)
        except ValueError:
            return s
        if ip.is_loopback or ip.is_unspecified or int(ip) == 0:
            return s
        if ip.ipv4_mapped:  # ::ffff:a.b.c.d (RoCE v2 GIDs): same placeholder as the IPv4
            v = self.map_v4(str(ip.ipv4_mapped))
            return "::ffff:" + v if v else s
        return self.ph("ipv6", s, lambda n: "2001:db8::%x" % n)

    def _perftest_gid(self, m):
        """perftest prints GIDs as 16 decimal bytes: 'GID: 00:00:...:255:255:192:168:01:05'."""
        b = [int(x) for x in m.group(2).split(":")]
        if any(x > 255 for x in b):
            return m.group(0)
        if b[:10] == [0] * 10 and b[10:12] == [255, 255]:  # RoCE v2: IPv4-mapped
            v = self.map_v4(".".join(map(str, b[12:])))
            if not v:
                return m.group(0)
            v = v.strip(P0 + P1)
            return m.group(1) + ":".join("%02d" % x for x in b[:12] + [int(x) for x in v.split(".")])
        if not any(b):
            return m.group(0)
        return m.group(1) + self.ph("gid", m.group(2), lambda n: "GID-%d" % n)

    def _serial(self, m):
        if NOT_A_SERIAL.match(m.group(2)):
            return m.group(0)
        return m.group(1) + self.ph("serial", m.group(2), lambda n: "SERIAL-%d" % n)

    def _mac(self, m):
        if len(set(re.sub("[:-]", "", m.group(0).lower()))) == 1:  # ff:ff.., 00:00..
            return m.group(0)
        return self.ph("mac", m.group(0), lambda n: "02:00:00:00:%02x:%02x" % (n >> 8, n & 255))

    def _value_rules(self):
        return [
            # UUIDs (GPU/MIG UUIDs, Weka cluster GUID, filesystem UUIDs on the kernel command line)
            (
                re.compile(
                    r"(?i)(?<![0-9a-f])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9a-f])"
                ),
                lambda m: self.ph("uuid", m.group(0), lambda n: "00000000-0000-0000-0000-%012d" % n),
            ),
            # 'Serial Number : X', '[SN] Serial number: X' (but not 'N/A')
            (re.compile(r"(?i)(serial[ _]?(?:number|no)?\s*[:=]\s*)([^\s,;]+)"), self._serial),
            # node_guid / sys_image_guid / port_guid values
            (
                re.compile(r"(?i)(guid\S*\s*[:=]?\s*)((?:0x)?[0-9a-f]{4}(?::?[0-9a-f]{4}){3})(?![\w:])"),
                lambda m: m.group(1) + self.ph("guid", m.group(2), lambda n: "GUID-%d" % n),
            ),
            # perftest GIDs (decimal bytes)
            (re.compile(r"(?i)(GID:\s*)((?:\d{1,3}:){15}\d{1,3})(?![\d:])"), self._perftest_gid),
            # MACs, IPoIB hardware addresses, PCIe Device Serial Numbers (xx-xx-..)
            (
                re.compile(r"(?i)(?<![\w:-])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?:[:-][0-9a-f]{2})*(?![\w:-])"),
                self._mac,
            ),
            # IPv6, including IPv4-mapped '::ffff:192.168.1.5'
            (
                re.compile(
                    r"(?i)(?<![\w:.])(?:[0-9a-f]{0,4}:){2,7}(?:" + V4 + r"|[0-9a-f]{0,4})(?![\w:])(?!\.\d)"
                ),
                self._v6,
            ),
            # IPv4 ranges 'a.b.c.d-e.f.g.h'
            (
                re.compile(r"(?<![\w.\-" + P0 + r"])(" + V4 + r")-(" + V4 + r")(?![\w\-])(?!\.\d)"),
                self._v4_range,
            ),
            # IPv4: a trailing '.' (end of sentence) is fine; a '-' either side means a version
            # string like MLNX_OFED_LINUX-24.10-4.1.4.0. Not right after P0: already a placeholder.
            (re.compile(r"(?<![\w.\-" + P0 + r"])" + V4 + r"(?![\w\-])(?!\.\d)"), self._v4),
        ]

    def _word_rules(self):
        rules = []
        for kind, fmt, path_only in (
            ("domain", lambda n: "domain%d.example" % n, False),
            ("host", host_fmt, False),
            ("user", lambda n: "user%d" % n, True),
        ):
            names = self.words[kind] + (self.words["self"] if kind == "host" else [])
            for w in sorted(set(names), key=len, reverse=True):
                if path_only:  # usernames only as path components ('will' is also an English word)
                    rx = re.compile(r"(?<=/)" + re.escape(w) + r'(?=/|\s|$|[\'"])', re.M)
                else:  # as given or lowercase (DNS), not any case: host 'h100' mustn't eat 'NVIDIA H100'
                    alts = "|".join(re.escape(x) for x in sorted({w, w.lower()}))
                    rx = re.compile(r"(?<![A-Za-z0-9])(?:" + alts + r")(?![A-Za-z0-9])")
                rules.append((rx, self._word_sub(kind, w, fmt)))
        return rules

    def _word_sub(self, kind, orig, fmt):
        return lambda m: self.ph(kind, orig, fmt)

    def redact(self, text):
        for rx, fn in self.rules:
            text = rx.sub(fn, text)
        return text.replace(P0, "").replace(P1, "")

    def redact_tree(self, src, dstparent, base):
        """Copy src to dstparent/<redacted base>, redacting file contents and file and directory
        names. Returns the redacted base name."""
        rbase = self.redact(base)
        dst = os.path.join(dstparent, rbase)
        for root, _dirs, files in os.walk(src):
            rel = os.path.relpath(root, src)
            rdir = dst if rel == "." else os.path.join(dst, *[self.redact(p) for p in rel.split(os.sep)])
            os.makedirs(rdir, exist_ok=True)
            for f in files:
                if rel == "." and f in SKIP:
                    continue
                with open(os.path.join(root, f), "rb") as fh:
                    data = fh.read()
                out = self.redact(data.decode("utf-8", "surrogateescape")).encode("utf-8", "surrogateescape")
                with open(os.path.join(rdir, self.redact(f)), "wb") as fh:
                    fh.write(out)
        return rbase

    def write_map(self, path):
        with open(path, "w") as fh:
            fh.write("# gdcheck redaction map: placeholder -> original. Keep this file; do not share it.\n")
            for kind, d in self.maps.items():
                for orig, new in d.items():
                    fh.write("%-8s %-40s %s\n" % (kind, new, orig))


def main(argv):
    if len(argv) < 4:
        sys.stderr.write(__doc__)
        return 2
    src, dstparent, mapfile, base = argv[:4]
    words = {}
    for a in argv[4:]:
        kind, _, val = a.partition("=")
        words.setdefault(kind, []).append(val)
    try:
        with open(os.path.join(src, "diag/weka-status.log")) as f:
            weka_status = f.read()
    except OSError:
        weka_status = None
    r = Redactor(words, weka_status=weka_status)
    rbase = r.redact_tree(src, dstparent, base)
    r.write_map(mapfile)
    print(rbase)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
