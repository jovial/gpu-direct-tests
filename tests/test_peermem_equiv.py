"""gpudirect.peermem gives the same answers as the bash it replaced (tests/fixtures/peermem-bash/),
over every combination of facts for install-deps' stale check and random ones for peermem-check's
verdict. (Exceptions on purpose: none so far; add them here, with the reason, if the logic changes.)"""

import collections
import itertools
import os
import random
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import peermem as pm

OLD = Path(__file__).parent / "fixtures" / "peermem-bash"
A, B, C = "0x1badb002", "0xcafef00d", "0x0000beef"
PEER = "[1.0] nvidia_peermem: disagrees about version of symbol ib_register_peer_memory_client (err -22)"
DMESG = {"none": "", "peer": PEER, "other": "[1.0] nvidia_peermem: disagrees about version of symbol foo"}
KVER = "6.8.0-99-generic"
ARCH = os.uname().machine

pytestmark = pytest.mark.skipif(not shutil.which("bash"), reason="needs bash")


def run_bash(script: str) -> str:
    return subprocess.run(["bash"], input=script, capture_output=True, text=True, check=True).stdout


def test_stale_matches_bash(tmp_path):
    combos = list(
        itertools.product([None, A, B], range(5), ["missing", A, B, "nosym"], ["", A, B],
                          ["ok", "notloaded", "stale"], DMESG)
    )  # fmt: skip
    script = [
        'warn(){ :; }; modinfo(){ echo "$PK"; }; ko_modversions(){ echo "$MV"; }',
        'ko_export_crc(){ echo "$ICRC"; }; peer_exporter_file(){ echo x; }',
        "peer_exporter(){ echo ib_uverbs; }",
        "dmesg(){ printf '%s\\n' \"$DM\"; }",
        (OLD / "stale.sh").read_text(),
    ]
    for i, (crc, k, sv, icrc, diag, dm) in enumerate(combos):
        root = tmp_path / str(i)
        root.mkdir()
        cands = [str(root) + c for c in pm.ofa_candidates(ARCH, KVER)]
        if k < 4:
            os.makedirs(cands[k])
            if sv != "missing":
                text = "0x1\tprintk\tvmlinux\tEXPORT_SYMBOL\t\n"
                if sv != "nosym":
                    text += "%s\t%s\tdrivers/infiniband/core/ib_core\tEXPORT_SYMBOL\t\n" % (sv, pm.SYM)
                Path(cands[k], "Module.symvers").write_text(text)
        (root / "pk.ko").touch()
        mv = "0x1 printk" + ("" if crc is None else "\n%s ib_register_peer_memory_client" % crc)
        args = (str(root), str(root / "pk.ko"), mv, icrc, diag, DMESG[dm], KVER)
        script.append(
            "R=%s PK=%s MV=%s ICRC=%s OFED_DIAG=%s DM=%s KVER=%s; rc=0; peermem_stale || rc=$?; "
            % tuple(map(shlex.quote, args))
            + 'printf \'%s\\x1f%s\\x1f%s\\x1f%s\\x1e\' $rc "$PEERMEM_SYMVERS_BAD" "$PEERMEM_STALE_WHY" '
            '"$PEERMEM_SYMVERS_DETAIL"'
        )
    out = run_bash("\n".join(script)).split("\x1e")
    seen = collections.Counter()
    for i, ((crc, _k, _sv, icrc, diag, dm), o) in enumerate(zip(combos, out)):
        rc, sbad, why, detail = o.split("\x1f")
        old = ("stale" if rc == "0" else "symvers_bad" if sbad == "1" else "ok", why, detail)
        ofa = pm.ofa(ARCH, KVER, str(tmp_path / str(i)))
        new = pm.stale(crc, ofa.symvers, ofa.symvers_crc, icrc, "ib_uverbs", diag, DMESG[dm])
        assert tuple(new) == old, (crc, _k, _sv, icrc, diag, dm)
        if i % 50 == 0:  # and through the CLI, as install-deps calls it
            args = ["crc=" + (crc or ""), "no_import=" + ("1" if crc is None else "0"),
                    "symvers=" + ofa.symvers, "symvers_crc=" + ofa.symvers_crc,
                    "installed_crc=" + icrc, "exporter=ib_uverbs",
                    "ofed_diag=" + diag, "dmesg=" + DMESG[dm]]  # fmt: skip
            assert cli("stale", args) == "VERDICT=%s\nWHY=%s\nDETAIL=%s\n" % old
        seen[new.verdict] += 1
    assert len(combos) == len(out) - 1 and set(seen) == {"stale", "symvers_bad", "ok"}


def test_verdict_matches_bash(tmp_path):
    rnd = random.Random(1)
    pre = [
        "SYM=ib_register_peer_memory_client",
        "say() { printf 'SAY=%s\\n' \"$*\"; }; good() { printf 'GOOD=%s\\n' \"$*\"; }",
        "bad() { printf 'BAD=%s\\n' \"$*\"; }; note() { printf 'NOTE=%s\\n' \"$*\"; }",
    ]
    old_code = (OLD / "verdict.sh").read_text()
    blocks, facts = [], []
    for i in range(800):
        d = tmp_path / str(i)
        d.mkdir()

        def f(name, d=d):  # a file with a random mtime, or absent
            p = d / name
            if rnd.random() < 0.8:
                p.touch()
                t = rnd.randint(1, 5) * 1000
                os.utime(p, (t, t))
            return str(p)

        pk, dkb, used, initrd, ib, o2, o3 = (f(n) for n in ("pk", "dkb", "used", "initrd", "ib", "o2", "o3"))
        F = pm.Facts(
            kver=KVER, pcrc=rnd.choice(["", A, B]), pread=rnd.random() < 0.9, pk=pk,
            dkb=rnd.choice(["", dkb]), stale_build=rnd.random() < 0.3, ofed_ib=rnd.random() < 0.9,
            expmod=rnd.choice(["ib_core", "ib_uverbs"]),
            ib=ib, icrc=rnd.choice(["", A, B, B]), iread=rnd.random() < 0.9, loaded_ok=rnd.random() < 0.8,
            initrd=initrd, initrd_bad=rnd.random() < 0.15, used=rnd.choice([used, used, ""]),
            ucrc=rnd.choice(["", A, B, C]), built_from=rnd.choice([[], [used], [o2], [o2, o3]]),
            good_sv=rnd.choice(["", used, o2, o3]), missing=rnd.choice([(), (), (), ("zstd",)]),
            dmesg=rnd.choice(list(DMESG.values())), nv=rnd.choice(["", "580.95"]),
        )  # fmt: skip
        facts.append(F)
        b = {True: "1", False: "0"}
        scalars = dict(
            KVER=F.kver, PCRC=F.pcrc, PREAD=b[F.pread], PK=F.pk, DKB=F.dkb, STALE_BUILD=b[F.stale_build],
            OFED_IB=b[F.ofed_ib], EXPMOD=F.expmod, IB=F.ib, ICRC=F.icrc, IREAD=b[F.iread],
            LOADED_OK=b[F.loaded_ok], INITRD=F.initrd, INITRD_BAD=b[F.initrd_bad], USED=F.used, UCRC=F.ucrc,
            GOOD_SV=F.good_sv, km=F.dmesg, NV=F.nv,
        )  # fmt: skip
        blocks.append(
            "TARGET=; declare -A MISSING_TOOLS=(); %s\n%s\nBUILT_FROM=(%s)\n%s\n"
            'printf \'ACTION=%%s\\nTARGET=%%s\\n\\x1e\' "$ACTION" "$TARGET"'
            % (
                " ".join("MISSING_TOOLS[%s]=1;" % m for m in F.missing),
                " ".join("%s=%s" % (k, shlex.quote(v)) for k, v in scalars.items()),
                " ".join(map(shlex.quote, F.built_from)),
                old_code,
            )
        )
    out = run_bash("\n".join(pre + blocks)).split("\x1e")
    assert len(facts) == len(out) - 1
    reached = collections.Counter()
    for i, (F, old) in enumerate(zip(facts, out)):
        v = pm.verdict(F)
        new = "".join("%s=%s\n" % kv for kv in v.lines) + "ACTION=%s\nTARGET=%s\n" % (v.action, v.target)
        assert new == old, F
        if i % 40 == 0:  # and through the CLI, as peermem-check calls it
            assert cli_verdict(F) == new, F
        for b in BRANCHES:
            reached[b] += b in new
    assert not [b for b in BRANCHES if not reached[b]], "verdict branches never reached"


# A phrase only each branch of the verdict prints: every one must come up
BRANCHES = [
    "Couldn't read the compressed",
    "Missing: zstd",
    "so both modules have it",
    "inbox one: OFED's kernel modules",
    "The loaded ib",
    "The initramfs has a different",
    "the initramfs predates",
    "SAY=Fix: reboot",
    "this OFED has no peer-memory support",
    "Fix (the build will find OFED's symbols now)",
    "doesn't match the installed ib_core either",
    "so compiling it again fixes this",
    "rebuild anyway, and if it still fails",
    "GOOD=nvidia_peermem matches",
    "changed after nvidia_peermem was built",
    "nvidia_peermem's version is the one in:",
    "where this tool expected the build to look",
    "and no Module.symvers for this kernel has",
    "but nvidia_peermem was built after it last changed",
    "already has the installed OFED's version, so a real rebuild",
    "ACTION=copy",
    "so it's unclear which the build reads",
    "No Module.symvers for this kernel matches",
]


def cli_verdict(F):
    """F through python3 -m gpudirect.peermem verdict key=value..., as peermem-check passes it."""
    b = {True: "1", False: "0"}
    args = [
        "%s=%s" % (k, b[v] if isinstance(v, bool) else v)
        for k, v in F._asdict().items()
        if k not in ("built_from", "missing")
    ]
    args += ["built_from=" + x for x in F.built_from] + ["missing=" + x for x in F.missing]
    return cli("verdict", args)


def cli(cmd, args):
    env = dict(os.environ, PYTHONPATH=str(Path(pm.__file__).parents[1]))
    argv = [sys.executable, "-m", "gpudirect.peermem", cmd, *args]
    return subprocess.run(argv, capture_output=True, text=True, env=env, check=True).stdout
