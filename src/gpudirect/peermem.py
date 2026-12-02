"""Why nvidia_peermem won't load, and whether rebuilding the NVIDIA DKMS module fixes it.

nvidia_peermem imports ib_register_peer_memory_client from OFED (ib_core, or ib_uverbs in some
builds). The kernel loads it only if the symbol version (CRC) it was built with matches the one
the loaded OFED module exports. The bash scripts collect the facts (CRCs via gpudirect.kmod, file
dates, srcversions, dmesg); this module decides.

    python3 -m gpudirect.peermem ofa arch=ARCH kver=KVER [root=DIR]
    python3 -m gpudirect.peermem stale KEY=VALUE...      (install-deps: will a rebuild fix it?)
    python3 -m gpudirect.peermem verdict KEY=VALUE...    (peermem-check: verdict and fix)
    python3 -m gpudirect.peermem dmesg TEXT              (gdcheck: what a failed load logged)

Output is KEY=value lines; see each command's function for its keys.
"""

import os
import sys
from typing import Callable, Dict, List, NamedTuple, Optional, Sequence, Tuple

SYM = "ib_register_peer_memory_client"
OFA = "/usr/src/ofa_kernel"
DKMS_OFED = "/var/lib/dkms/mlnx-ofed-kernel"


def ofa_candidates(arch: str, kver: str) -> List[str]:
    """OFA_CANDIDATES in NVIDIA's nvidia-peermem.Kbuild: its build takes OFED's symbols from
    Module.symvers in the first of these directories that exists."""
    return ["%s/%s/%s" % (OFA, arch, kver), "%s/%s" % (OFA, kver), OFA + "/default", DKMS_OFED]


def symvers_entry(text: str, sym: str = SYM) -> Optional[Tuple[str, str]]:
    """(crc, exporting module's name) for sym in a Module.symvers, or None.
    Lines: <crc> <symbol> <module path> <export type> [namespace]."""
    for line in text.splitlines():
        f = line.split()
        if len(f) >= 3 and f[1] == sym:
            return crc_norm(f[0]), f[2].rsplit("/", 1)[-1]
    return None


def crc_norm(crc: str) -> str:
    """0x%08x, whatever the case or zero padding ("" stays "")."""
    crc = crc.strip().lower()
    try:
        return "0x%08x" % int(crc, 16)
    except ValueError:
        return crc


class Ofa(NamedTuple):
    candidates: List[str]
    used: str  # the directory NVIDIA's build uses ("" if none exists)
    symvers: str  # used/Module.symvers if readable, else ""
    symvers_crc: str  # SYM's CRC in it ("" if none)
    exporter: str  # module exporting SYM, per the first OFED Module.symvers that has it
    exporter_from: str  # that Module.symvers ("" if none: then ib_core is assumed)


def ofa(arch: str, kver: str, root: str = "", sym: str = SYM) -> Ofa:
    """What the NVIDIA build would use from OFED, read from the filesystem under root."""
    cands = [root + c for c in ofa_candidates(arch, kver)]
    used = next((c for c in cands if os.path.isdir(c)), "")
    sv = crc = ""
    if used and os.access(used + "/Module.symvers", os.R_OK):
        sv = used + "/Module.symvers"
        e = _read_entry(sv, sym)
        crc = e[0] if e else ""
    exporter, src = "ib_core", ""
    for c in cands[:3]:  # (the DKMS tree has no Module.symvers of its own)
        e = _read_entry(c + "/Module.symvers", sym)
        if e:
            exporter, src = e[1], c + "/Module.symvers"
            break
    return Ofa(cands, used, sv, crc, exporter, src)


def _read_entry(path: str, sym: str) -> Optional[Tuple[str, str]]:
    try:
        with open(path, errors="replace") as f:
            return symvers_entry(f.read(), sym)
    except OSError:
        return None


def dmesg_kind(text: str) -> Tuple[str, str]:
    """What nvidia_peermem's kernel messages say went wrong: (kind, symbol), kind one of
    "peer" (disagrees about the peer-memory API's version: built against another OFED),
    "other" (disagrees about another symbol), "unknown_ib" (Unknown symbol ib_*: no OFED
    peer-memory API loaded), or ""."""
    other = ""
    unknown = ""
    for line in text.splitlines():
        if "disagrees about version of symbol " in line:
            s = line.split("disagrees about version of symbol ", 1)[1].split()
            s0 = s[0] if s else ""
            if s0 in ("ib_register_peer_memory_client", "ib_unregister_peer_memory_client"):
                return "peer", s0
            other = other or s0
        elif "Unknown symbol ib_" in line:
            unknown = unknown or line.split("Unknown symbol ", 1)[1].split()[0]
    if other:
        return "other", other
    if unknown:
        return "unknown_ib", unknown
    return "", ""


class Stale(NamedTuple):
    verdict: str  # stale (a rebuild fixes it) | symvers_bad (a rebuild won't) | ok (not this)
    why: str  # for stale: what's wrong with the module ("nvidia_peermem <why>")
    detail: str  # for symvers_bad: what doesn't match


def stale(
    crc: Optional[str],
    symvers: str = "",
    symvers_crc: str = "",
    installed_crc: str = "",
    exporter: str = "ib_core",
    ofed_diag: str = "",
    dmesg: str = "",
) -> Stale:
    """Will rebuilding the NVIDIA DKMS module fix nvidia_peermem?

    crc: the CRC of SYM nvidia_peermem expects; None if it imports no SYM (built without OFED).
    symvers / symvers_crc: the OFED Module.symvers NVIDIA's build uses, and SYM's CRC in it.
    installed_crc: what the installed OFED exporter module exports (the best evidence: it's what
    the kernel checks), used when OFED's module is the loaded one or none is loaded yet
    (ofed_diag ok | notloaded). dmesg: nvidia_peermem's last kernel messages, used when OFED's
    module is the loaded one (ofed_diag ok)."""
    if crc is None:
        return Stale("stale", "was built without OFED's peer-memory API (before OFED was installed)", "")
    crc, symvers_crc = crc_norm(crc), crc_norm(symvers_crc)
    icrc = crc_norm(installed_crc) if ofed_diag in ("ok", "notloaded") else ""
    if icrc:
        if crc == icrc:
            return Stale("ok", "", "")
        if symvers and symvers_crc == icrc:
            return Stale(
                "stale",
                "expects %s version %s, but the installed OFED %s exports %s (and %s, which a rebuild "
                "uses, has %s)" % (SYM, crc, exporter, icrc, symvers, icrc),
                "",
            )
        detail = "the installed OFED %s exports %s version %s, nvidia_peermem expects %s, and " % (
            exporter,
            SYM,
            icrc,
            crc,
        )
        if symvers:
            detail += "%s (what a rebuild uses) has %s" % (symvers, symvers_crc or "no such symbol")
        else:
            detail += "there is no OFED Module.symvers for a rebuild to use"
        return Stale("symvers_bad", "", detail)
    disagree = ofed_diag == "ok" and dmesg_kind(dmesg)[0] == "peer"
    if symvers:
        if symvers_crc == crc:
            if disagree:
                return Stale(
                    "symvers_bad",
                    "",
                    "nvidia_peermem matches %s, but the loaded OFED ib_core rejects it ('disagrees about "
                    "version of symbol' in dmesg)" % symvers,
                )
            return Stale("ok", "", "")
        return Stale(
            "stale",
            "was built against a different OFED (its %s symbol version %s isn't the one in %s)"
            % (SYM, crc, symvers),
            "",
        )
    if disagree:
        return Stale(
            "stale",
            "was built against a different ib_core than the loaded OFED one (dmesg: 'disagrees about "
            "version of symbol %s')" % SYM,
            "",
        )
    return Stale("ok", "", "")


def older(a: str, b: str) -> bool:
    """bash's [[ a -ot b ]]: a is older than b, or b exists and a doesn't."""
    try:
        tb = os.stat(b).st_mtime
    except OSError:
        return False
    try:
        return os.stat(a).st_mtime < tb
    except OSError:
        return True


def same_file(a: str, b: str) -> bool:
    """bash's [[ a -ef b ]]."""
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False


class Facts(NamedTuple):
    """What peermem-check found (see tools/peermem-check.sh)."""

    kver: str
    pcrc: str = ""  # CRC nvidia_peermem expects ("": none, or unreadable: see pread)
    pread: bool = True  # nvidia_peermem's symbol versions could be read
    pk: str = ""  # the nvidia_peermem module file
    dkb: str = ""  # its identical copy in the DKMS tree (when DKMS compiled it), or ""
    stale_build: bool = False  # that DKMS build predates OFED's Module.symvers
    ofed_ib: bool = True  # ib_core for kver is OFED's (not the inbox one)
    expmod: str = "ib_core"  # the module exporting SYM
    ib: str = ""  # its file
    icrc: str = ""  # the CRC it exports ("": none, or unreadable: see iread)
    iread: bool = True
    loaded_ok: bool = True  # the loaded exporter is the installed file (or isn't loaded)
    initrd: str = ""
    initrd_bad: bool = False  # the initramfs has a different exporter, which loads first
    used: str = ""  # the Module.symvers NVIDIA's build uses
    ucrc: str = ""  # SYM's CRC in it
    built_from: Sequence[str] = ()  # this kernel's Module.symvers files with nvidia_peermem's CRC
    good_sv: str = ""  # this kernel's Module.symvers with the installed exporter's CRC
    missing: Sequence[str] = ()  # tools needed to read the modules that aren't installed
    dmesg: str = ""  # nvidia_peermem's last kernel messages
    nv: str = ""  # NVIDIA DKMS module version to rebuild


class Verdict(NamedTuple):
    lines: List[Tuple[str, str]]  # (BAD | GOOD | NOTE | SAY, text)
    action: str  # what --fix would do: rebuild | copy | ""
    target: str  # for copy: the Module.symvers to replace with good_sv


def verdict(
    f: Facts,
    older: Callable[[str, str], bool] = older,
    same_file: Callable[[str, str], bool] = same_file,
) -> Verdict:
    """peermem-check's verdict: what's wrong with nvidia_peermem and how to fix it."""
    out: List[Tuple[str, str]] = []

    def bad(s: str) -> None:
        out.append(("BAD", s))

    def say(s: str) -> None:
        out.append(("SAY", s))

    pcrc, icrc, ucrc = crc_norm(f.pcrc), crc_norm(f.icrc), crc_norm(f.ucrc)
    exp, used, kver = f.expmod, f.used, f.kver
    nv = f.nv or "<version>"
    # (build, then install: "dkms install --force" alone reinstalls the old build without compiling)
    rebuild = (
        "sudo dkms build --force nvidia/%s -k %s && sudo dkms install --force nvidia/%s -k %s"
        " && sudo modprobe nvidia_peermem" % (nv, kver, nv, kver)
    )
    action = ""
    target = ""
    disagree = dmesg_kind(f.dmesg)[0] == "peer"
    mism = "nvidia_peermem expects %s, but the installed OFED %s exports %s" % (pcrc, exp, icrc)
    if f.missing or not f.pread or (f.ofed_ib and not f.iread):
        bad("Couldn't read the compressed kernel modules, so there's no verdict")
        if f.missing:
            m = " ".join(f.missing)
            say("Missing: %s. Install it (sudo apt install %s) and re-run" % (m, m))
    elif disagree and (not pcrc or not icrc) and f.loaded_ok:
        bad(
            "The kernel says nvidia_peermem 'disagrees about version of symbol %s', so both modules have it, "
            "but this tool read: expects '%s', exports '%s'" % (SYM, pcrc or "none", icrc or "none")
        )
        say(
            "So reading the module files went wrong here: no verdict. Please report the output of: "
            "readelf -sW <decompressed %s.ko> | grep %s" % (exp, SYM)
        )
    elif not f.ofed_ib:
        bad(
            "The ib_core for %s is the inbox one: OFED's kernel modules aren't installed for this kernel"
            % kver
        )
        say("Fix: install/build OFED's kernel part for %s (install-deps.sh does), then reboot" % kver)
    elif not f.loaded_ok or f.initrd_bad:
        if not f.loaded_ok:
            bad("The loaded %s isn't the installed OFED one" % exp)
        if f.initrd_bad:
            bad(
                "The initramfs has a different %s from the installed one, so it's the one that loads at boot"
                % exp
            )
        if f.initrd_bad or older(f.initrd, f.ib):
            say(
                "Fix: sudo update-initramfs -u -k %s, then reboot (the initramfs predates the installed %s)"
                % (kver, exp)
            )
        else:
            say("Fix: reboot")
    elif not icrc:
        bad(
            "The installed %s doesn't export %s: this OFED has no peer-memory support. Use DMA-BUF, or an "
            "OFED with peer memory" % (exp, SYM)
        )
    elif not pcrc:
        bad("nvidia_peermem was built without OFED's peer-memory API (built before OFED was installed)")
        if ucrc == icrc:
            say("Fix (the build will find OFED's symbols now): " + rebuild)
            action = "rebuild"
        else:
            say(
                "And %s doesn't match the installed %s either: see the Module.symvers list above"
                % (used, exp)
            )
    elif f.stale_build and pcrc != icrc:
        bad(mism)
        say(
            "DKMS last compiled it before OFED was installed or last updated; every 'dkms install --force' "
            "since just reinstalled that old build."
        )
        if ucrc and ucrc == icrc:
            say(
                "%s has the installed OFED's version (%s), so compiling it again fixes this: %s"
                % (used, icrc, rebuild)
            )
        else:
            out.append(
                (
                    "NOTE",
                    "But %s has %s, not %s: rebuild anyway, and if it still fails, reinstall "
                    "mlnx-ofed-kernel-dkms" % (used, ucrc or "no " + SYM, icrc),
                )
            )
            say("  " + rebuild)
        action = "rebuild"
    elif pcrc == icrc:
        out.append(("GOOD", "nvidia_peermem matches the installed OFED %s (%s)" % (exp, pcrc)))
        say("So %s isn't why it fails. Try: sudo modprobe nvidia_peermem; sudo dmesg | tail" % SYM)
    elif ucrc and ucrc == icrc and older(f.dkb or f.pk, used):
        bad(mism)
        say(
            "%s (what a rebuild uses) has %s and changed after nvidia_peermem was built (OFED updated "
            "since), so a rebuild should fix it: %s" % (used, icrc, rebuild)
        )
        action = "rebuild"
    else:
        # Which Module.symvers the build really reads: one with nvidia_peermem's version, if any
        target = used
        if len(f.built_from) == 1:
            target = f.built_from[0]
        elif len(f.built_from) > 1:
            target = ""
        bad(mism)
        if f.built_from:
            say("nvidia_peermem's version is the one in: " + " ".join(f.built_from))
            if used and ucrc != pcrc:
                say(
                    "(not %s, where this tool expected the build to look: see the build log lines above)"
                    % used
                )
        else:
            say(
                "The Module.symvers the NVIDIA build should use (%s) has %s, and no Module.symvers for this "
                "kernel has %s (other kernels' are only listed above)"
                % (used or "none found", ucrc or "no " + SYM, pcrc)
            )
        if used and ucrc == icrc:
            say(
                "%s does match the installed %s, but nvidia_peermem was built after it last changed, so the "
                "build doesn't read it." % (used, exp)
            )
        say(
            "So every rebuild reproduces the mismatch: the build reads OFED symbols that aren't from "
            "the installed OFED."
        )
        good = f.good_sv
        if good and target and same_file(good, target):
            say(
                "But %s already has the installed OFED's version, so a real rebuild should pick it up (one "
                "that compiles, not just 'dkms install'): %s" % (target, rebuild)
            )
            action = "rebuild"
        elif good and target:
            say("%s matches the installed %s (%s). Fix:" % (good, exp, icrc))
            say("  sudo cp -a %s %s.orig" % (target, target))
            say("  sudo cp %s %s" % (good, target))
            say("  " + rebuild)
            say("(or reinstall mlnx-ofed-kernel-dkms, which should regenerate /usr/src/ofa_kernel)")
            action = "copy"
        elif good:
            say(
                "%s matches the installed %s (%s), but several files have nvidia_peermem's version, so it's "
                "unclear which the build reads: see the build log lines above" % (good, exp, icrc)
            )
        else:
            say(
                "No Module.symvers for this kernel matches the installed %s (a match listed above for "
                "another kernel, or without a kernel in its path, isn't used). Fix: reinstall OFED's kernel "
                "part (apt install --reinstall mlnx-ofed-kernel-dkms), then %s" % (exp, rebuild)
            )
    return Verdict(out, action, target)


def _kv(args: Sequence[str], multi: Sequence[str] = ()) -> Dict[str, object]:
    """KEY=VALUE arguments; keys in multi may repeat and become lists."""
    d: Dict[str, object] = {k: [] for k in multi}
    for a in args:
        k, sep, v = a.partition("=")
        if not sep:
            raise ValueError("expected KEY=VALUE: " + a)
        if k in multi:
            d[k].append(v)  # type: ignore[union-attr]
        else:
            d[k] = v
    return d


def _bool(v: object) -> bool:
    if v not in ("0", "1"):
        raise ValueError("expected 0 or 1, got %r" % (v,))
    return v == "1"


def _one_line(s: str) -> str:
    return s.replace("\n", " ")


def main(argv: List[str]) -> int:
    usage = __doc__.split("\n\n")[2]
    if not argv:
        print(usage, file=sys.stderr)
        return 2
    cmd, args = argv[0], argv[1:]
    try:
        if cmd == "ofa":
            kv = _kv(args)
            o = ofa(str(kv.pop("arch")), str(kv.pop("kver")), str(kv.pop("root", "")))
            if kv:
                raise ValueError("unknown: " + ", ".join(kv))
            for c in o.candidates:
                print("CANDIDATE=" + c)
            for k in ("used", "symvers", "symvers_crc", "exporter", "exporter_from"):
                print("%s=%s" % (k.upper(), getattr(o, k)))
            return 0
        if cmd == "stale":
            kv = _kv(args)
            noimp = _bool(kv.pop("no_import", "0"))
            crc = None if noimp else str(kv.pop("crc"))
            kv.pop("crc", None)
            s = stale(crc, **{k: str(v) for k, v in kv.items()})  # type: ignore[arg-type]
            print("VERDICT=" + s.verdict)
            print("WHY=" + _one_line(s.why))
            print("DETAIL=" + _one_line(s.detail))
            return 0
        if cmd == "verdict":
            kv = _kv(args, multi=("built_from", "missing"))
            for k in ("pread", "stale_build", "ofed_ib", "iread", "loaded_ok", "initrd_bad"):
                if k in kv:
                    kv[k] = _bool(kv[k])
            v = verdict(Facts(**kv))  # type: ignore[arg-type]
            for kind, text in v.lines:
                print("%s=%s" % (kind, _one_line(text)))
            print("ACTION=" + v.action)
            print("TARGET=" + v.target)
            return 0
        if cmd == "dmesg" and len(args) == 1:
            kind, sym = dmesg_kind(args[0])
            print("KIND=" + kind)
            print("SYMBOL=" + sym)
            return 0
    except (KeyError, TypeError, ValueError) as e:
        print("%s: bad arguments: %s\n%s" % (cmd, e, usage), file=sys.stderr)
        return 2
    print(usage, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
