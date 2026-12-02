"""gpudirect.kmod: symbol versions (CRCs) from kernel module files.

Fixture modules are assembled with `as` (binutils), so they hold exactly the sections under test.
"""

import gzip
import lzma
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from gpudirect import kmod

SYM = "ib_register_peer_memory_client"

pytestmark = pytest.mark.skipif(not shutil.which("as"), reason="needs as (binutils) to build fixtures")


def assemble(tmp_path: Path, name: str, asm: str, pad_sections: int = 0) -> Path:
    """An ELF64 relocatable object from asm; pad_sections adds dummy sections, so section
    indexes go past 9 (a two-digit index broke a readelf-based parser once)."""
    pad = "".join('.section s%d,"a"\n.byte 0\n' % i for i in range(pad_sections))
    src = tmp_path / (name + ".s")
    src.write_text(pad + asm)
    out = tmp_path / (name + ".ko")
    subprocess.run(["as", "--64", "-o", str(out), str(src)], check=True)
    return out


CLASSIC = (
    """
.section __versions,"a"
.balign 64
.quad 0xaabbccdd
.asciz "%s"
.balign 64
.quad 0x11223344
.asciz "printk"
.balign 64
"""
    % SYM
)

# u32 entry length, u32 crc, name padded to 4 bytes
VARLEN = (
    """
.section __versions,"a"
e1: .long e2-e1
    .long 0xaabbccdd
    .asciz "%s"
    .balign 4
e2: .long e3-e2
    .long 0x11223344
    .asciz "printk"
    .balign 4
e3:
"""
    % SYM
)

# Variable-length entries whose total size is a multiple of 64 (2 x 32 bytes): must not be taken
# for the classic format
VARLEN_64 = """
.section __versions,"a"
e1: .long e2-e1
    .long 0xaabbccdd
    .asciz "abcdefghijklmnopqrstuvw"
e2: .long e3-e2
    .long 0x11223344
    .asciz "ABCDEFGHIJKLMNOPQRSTUVW"
e3:
"""

EXPECTED = [(0xAABBCCDD, SYM), (0x11223344, "printk")]


@pytest.mark.parametrize("asm", [CLASSIC, VARLEN], ids=["classic", "variable-length"])
def test_import_crcs_both_formats(tmp_path, asm):
    ko = assemble(tmp_path, "m", asm)
    assert kmod.import_crcs(ko.read_bytes()) == EXPECTED
    assert kmod.import_crc(ko.read_bytes(), SYM) == 0xAABBCCDD
    assert kmod.import_crc(ko.read_bytes(), "nope") is None


def test_variable_length_multiple_of_64_is_not_classic(tmp_path):
    ko = assemble(tmp_path, "m", VARLEN_64)
    assert kmod.import_crcs(ko.read_bytes()) == [
        (0xAABBCCDD, "abcdefghijklmnopqrstuvw"),
        (0x11223344, "ABCDEFGHIJKLMNOPQRSTUVW"),
    ]


@pytest.mark.parametrize("length", [8, 14])  # < 12, not a multiple of 4
def test_corrupt_variable_length_entry(tmp_path, length):
    ko = assemble(tmp_path, "m", '.section __versions,"a"\n.long %d\n.long 1\n.asciz "abcdefgh"\n' % length)
    with pytest.raises(kmod.ModuleError):
        kmod.import_crcs(ko.read_bytes())


def test_no_versions_section(tmp_path):
    ko = assemble(tmp_path, "m", ".text\nret\n")
    assert kmod.import_crcs(ko.read_bytes()) == []


def test_export_crc_from_crc_symbol_in_kcrctab(tmp_path):
    ko = assemble(
        tmp_path,
        "m",
        """
.section __kcrctab_gpl,"a"
.long 0x01020304
.globl __crc_%s
__crc_%s: .long 0xcafef00d
"""
        % (SYM, SYM),
        pad_sections=12,
    )
    assert kmod.export_crc(ko.read_bytes(), SYM) == 0xCAFEF00D


def test_export_crc_absolute_symbol(tmp_path):
    ko = assemble(tmp_path, "m", ".globl __crc_%s\n.set __crc_%s, 0x1badb002\n" % (SYM, SYM))
    assert kmod.export_crc(ko.read_bytes(), SYM) == 0x1BADB002


KSYMTAB = """
.text
.globl sym_a, sym_b
sym_a: ret
sym_b: ret
.section __ksymtab_strings,"a"
s_a: .asciz "sym_a"
s_b: .asciz "sym_b"
.section __ksymtab{gpl},"a"
.long sym_a - .
.long s_a - .
.long 0
.long sym_b - .
.long s_b - .
.long 0
{kcrctab}
"""


@pytest.mark.parametrize("gpl", ["", "_gpl"])
def test_export_crc_via_ksymtab_relocations(tmp_path, gpl):
    """No __crc_ symbols: __kcrctab is parallel to __ksymtab. The second entry proves the index
    arithmetic (entry size 12 bytes, 4-byte CRCs)."""
    asm = KSYMTAB.format(gpl=gpl, kcrctab='.section __kcrctab%s,"a"\n.long 0x0f0f0f0f, 0xfeedface' % gpl)
    data = assemble(tmp_path, "m", asm, pad_sections=11).read_bytes()
    assert kmod.export_crc(data, "sym_a") == 0x0F0F0F0F
    assert kmod.export_crc(data, "sym_b") == 0xFEEDFACE
    assert kmod.export_crc(data, "sym_c") is None


def test_export_crc_ksymtab_without_kcrctab(tmp_path):
    data = assemble(tmp_path, "m", KSYMTAB.format(gpl="_gpl", kcrctab="")).read_bytes()
    assert kmod.export_crc(data, "sym_a") is None


def test_not_elf():
    with pytest.raises(kmod.ModuleError):
        kmod.Elf(b"not an elf file at all" * 4)


@pytest.fixture
def module(tmp_path):
    return assemble(tmp_path, "m", CLASSIC + ".globl __crc_%s\n.set __crc_%s, 0x1badb002\n" % (SYM, SYM))


@pytest.mark.parametrize("ext", ["", ".xz", ".gz", ".zst"])
def test_read_compressed(module, ext):
    raw = module.read_bytes()
    path = Path(str(module) + ext)
    if ext == ".xz":
        path.write_bytes(lzma.compress(raw))
    elif ext == ".gz":
        path.write_bytes(gzip.compress(raw))
    elif ext == ".zst":
        if not shutil.which("zstd"):
            pytest.skip("zstd not installed")
        subprocess.run(["zstd", "-q", "-f", "-o", str(path), str(module)], check=True)
    assert kmod.read_module(str(path)) == raw


def test_zst_without_zstd(module, monkeypatch):
    path = Path(str(module) + ".zst")
    path.write_bytes(b"whatever")
    monkeypatch.setattr(kmod.shutil, "which", lambda _: None)
    with pytest.raises(kmod.ModuleError, match="zstd not installed"):
        kmod.read_module(str(path))


def test_corrupt_xz(module):
    path = Path(str(module) + ".xz")
    path.write_bytes(b"\xfd7zXZ\x00garbage")
    with pytest.raises(kmod.ModuleError):
        kmod.read_module(str(path))


def run_cli(*args):
    env = dict(os.environ, PYTHONPATH=str(Path(kmod.__file__).parents[1]))
    return subprocess.run(
        [sys.executable, "-m", "gpudirect.kmod", *args], capture_output=True, text=True, env=env
    )


def test_cli(module, tmp_path):
    r = run_cli("imports", str(module))
    assert (r.returncode, r.stdout) == (0, "0xaabbccdd %s\n0x11223344 printk\n" % SYM)
    assert run_cli("import-crc", str(module), SYM).stdout == "0xaabbccdd\n"
    assert run_cli("export-crc", str(module), SYM).stdout == "0x1badb002\n"
    assert run_cli("export-crc", str(module), "nope").returncode == 1
    nover = assemble(tmp_path, "plain", ".text\nret\n")
    assert (run_cli("imports", str(nover)).returncode, run_cli("imports", str(nover)).stdout) == (0, "")
    assert run_cli("imports", str(tmp_path / "missing.ko")).returncode == 2
    assert run_cli("bogus").returncode == 2


REAL = Path("/lib/modules") / os.uname().release / "kernel"


@pytest.mark.skipif(not REAL.is_dir(), reason="no kernel modules on this host")
def test_real_modules_imports_match_exports():
    """On this host's own modules: every import CRC of a symbol some module exports matches that
    module's export CRC (which is what the kernel checks at load time)."""
    mods = sorted(REAL.rglob("*.ko*"))[:400]
    data = {m: kmod.read_module(str(m)) for m in mods}
    exporter = {}
    for m, d in data.items():
        for name, _v, _ndx in kmod.Elf(d).symbols():
            if name.startswith("__crc_"):
                exporter[name[6:]] = m
    checked = 0
    for d in data.values():
        for crc, sym in kmod.import_crcs(d):
            if sym in exporter:
                assert kmod.export_crc(data[exporter[sym]], sym) == crc, sym
                checked += 1
    if not checked:
        pytest.skip("no module here imports from another")


def test_truncated_gz_and_elf_are_errors_not_crashes(module):
    gz = Path(str(module) + ".gz")
    gz.write_bytes(gzip.compress(module.read_bytes())[:40])
    with pytest.raises(kmod.ModuleError):
        kmod.read_module(str(gz))
    data = bytearray(gzip.compress(module.read_bytes()))
    data[20:60] = bytes(40)  # corrupt deflate stream: zlib.error
    gz.write_bytes(bytes(data))
    with pytest.raises(kmod.ModuleError):
        kmod.read_module(str(gz))
    cut = module.parent / "cut.ko"
    cut.write_bytes(module.read_bytes()[:200])  # header intact, section table gone
    r = run_cli("imports", str(cut))
    assert r.returncode == 2 and "Traceback" not in r.stderr
