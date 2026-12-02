"""Read symbol versions (modversions CRCs) from kernel module files, without kmod or binutils.

    python3 -m gpudirect.kmod imports MODULE          "0x<crc> <symbol>" for each symbol it needs
    python3 -m gpudirect.kmod import-crc MODULE SYM   the CRC MODULE expects for SYM
    python3 -m gpudirect.kmod export-crc MODULE SYM   the CRC MODULE exports for SYM

MODULE may be compressed (.ko.zst, .ko.xz, .ko.gz). Exit status 1 when the symbol isn't there
(``imports`` prints nothing and exits 0 for a module without symbol versions), 2 on a file that
can't be read.

Why not kmod: Ubuntu 6.8 kernels write variable-length __versions entries that kmod 31's
``modprobe --dump-modversions`` rejects ("Invalid argument").
"""

import gzip
import lzma
import shutil
import struct
import subprocess
import sys
import zlib
from typing import Dict, List, Optional, Tuple

ELF_MAGIC = b"\x7fELF"
SHN_ABS = 0xFFF1


class ModuleError(Exception):
    """The module file can't be read or isn't a 64-bit little-endian ELF object."""


def read_module(path: str) -> bytes:
    """The module's ELF bytes, decompressing .zst (needs the zstd tool), .xz and .gz."""
    try:
        if path.endswith(".zst"):
            zstd = shutil.which("zstd")
            if not zstd:
                raise ModuleError("zstd not installed: can't read " + path)
            out = subprocess.run([zstd, "-dc", "--", path], capture_output=True, check=False)
            if out.returncode != 0:
                raise ModuleError(
                    "zstd failed on %s: %s" % (path, out.stderr.decode(errors="replace").strip())
                )
            return out.stdout
        if path.endswith(".xz"):
            with lzma.open(path) as f:
                return f.read()
        if path.endswith(".gz"):
            with gzip.open(path) as f:
                return f.read()
        with open(path, "rb") as f:
            return f.read()
    except (OSError, EOFError, lzma.LZMAError, zlib.error) as e:  # truncated or corrupt .gz/.xz
        raise ModuleError("can't read %s: %s" % (path, e)) from e


class Elf:
    """Just enough of an ELF64 little-endian relocatable object (a .ko) to read symbol versions."""

    def __init__(self, data: bytes):
        if len(data) < 64 or data[:4] != ELF_MAGIC:
            raise ModuleError("not an ELF file")
        if data[4] != 2 or data[5] != 1:
            raise ModuleError("only 64-bit little-endian ELF is handled")
        self.data = data
        (shoff,) = struct.unpack_from("<Q", data, 0x28)
        shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
        if shoff == 0 or shentsize < 64 or shoff + shnum * shentsize > len(data):
            raise ModuleError("bad section header table")
        raw = []
        for i in range(shnum):
            # name, type, flags, addr, offset, size, link, info, addralign, entsize
            raw.append(struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize))
        self.sections: List[dict] = []
        stroff = raw[shstrndx][4] if shstrndx < shnum else 0
        for i, s in enumerate(raw):
            self.sections.append(
                {
                    "index": i,
                    "name": self._cstr(stroff + s[0]) if stroff else "",
                    "type": s[1],
                    "offset": s[4],
                    "size": s[5],
                    "link": s[6],
                    "info": s[7],
                    "entsize": s[9],
                }
            )
        self.by_name: Dict[str, dict] = {}
        for s in self.sections:
            self.by_name.setdefault(s["name"], s)

    def _cstr(self, off: int) -> str:
        end = self.data.find(b"\0", off)
        return self.data[off : end if end >= 0 else len(self.data)].decode("latin-1")

    def section(self, name: str) -> Optional[dict]:
        return self.by_name.get(name)

    def contents(self, sec: dict) -> bytes:
        if sec["offset"] + sec["size"] > len(self.data):
            raise ModuleError("section %s runs past the end of the file" % sec["name"])
        return self.data[sec["offset"] : sec["offset"] + sec["size"]]

    def symbols(self) -> List[Tuple[str, int, int]]:
        """(name, value, section index) for each entry of .symtab."""
        st = next((s for s in self.sections if s["type"] == 2), None)  # SHT_SYMTAB
        if st is None:
            return []
        strtab = self.sections[st["link"]]
        out = []
        body = self.contents(st)
        for off in range(0, len(body) - 23, 24):
            name, _info, _other, shndx, value, _size = struct.unpack_from("<IBBHQQ", body, off)
            out.append((self._cstr(strtab["offset"] + name), value, shndx))
        return out


def import_crcs(data: bytes) -> List[Tuple[int, str]]:
    """(crc, symbol) for each entry of the module's __versions section: the symbol versions it
    was built against. Handles the classic fixed 64-byte entries (u64 crc, 56-byte name) and the
    variable-length ones some kernels write (u32 entry length, u32 crc, name padded to 4 bytes)."""
    elf = Elf(data)
    sec = elf.section("__versions")
    if sec is None:
        return []
    body = elf.contents(sec)
    size = len(body)
    out = []
    classic = size % 64 == 0 and size >= 64 and body[4:8] == b"\0\0\0\0"
    p = 0
    while p + 8 < size:
        if classic:
            (crc,) = struct.unpack_from("<I", body, p)  # u64 in the file; CRCs are 32-bit
            step, name_at = 64, p + 8
        else:
            step, crc = struct.unpack_from("<II", body, p)
            if step < 12 or step % 4 or p + step > size:
                raise ModuleError("corrupt variable-length __versions entry at offset %d" % p)
            name_at = p + 8
        end = body.find(b"\0", name_at, p + step)
        out.append((crc, body[name_at : end if end >= 0 else p + step].decode("latin-1")))
        p += step
    return out


def import_crc(data: bytes, sym: str) -> Optional[int]:
    return next((c for c, n in import_crcs(data) if n == sym), None)


def export_crc(data: bytes, sym: str) -> Optional[int]:
    """The CRC the module exports for sym. From the __crc_<sym> symbol (its value points into
    __kcrctab*, or is the CRC itself as an absolute symbol before kernel 5.19); else from the
    export tables: __kcrctab* is parallel to __ksymtab*, and the relocations of __ksymtab* name
    the exported symbol of each entry."""
    elf = Elf(data)
    for name, value, shndx in elf.symbols():
        if name != "__crc_" + sym:
            continue
        if shndx == SHN_ABS:
            return value & 0xFFFFFFFF
        if shndx >= len(elf.sections):
            return None
        sec = elf.sections[shndx]
        if value + 4 > sec["size"]:
            return None
        return struct.unpack_from("<I", elf.data, sec["offset"] + value)[0]

    syms = elf.symbols()
    for tab in ("__ksymtab", "__ksymtab_gpl"):
        rela, ksym, kcrc = (
            elf.section(".rela" + tab),
            elf.section(tab),
            elf.section(tab.replace("ksymtab", "kcrctab")),
        )
        if not (rela and ksym and kcrc and kcrc["size"] >= 4):
            continue
        esz = ksym["size"] // (kcrc["size"] // 4)
        if esz <= 0:
            continue
        body = elf.contents(rela)
        for off in range(0, len(body) - 23, 24):
            r_offset, r_info, r_addend = struct.unpack_from("<QQq", body, off)
            si = r_info >> 32
            if si < len(syms) and syms[si][0] == sym and r_addend == 0 and r_offset % esz == 0:
                at = kcrc["offset"] + (r_offset // esz) * 4
                return struct.unpack_from("<I", elf.data, at)[0]
    return None


def main(argv: List[str]) -> int:
    usage = "usage: python3 -m gpudirect.kmod imports MODULE | import-crc MODULE SYM | export-crc MODULE SYM"
    if len(argv) < 2 or argv[0] not in ("imports", "import-crc", "export-crc"):
        print(usage, file=sys.stderr)
        return 2
    cmd, path = argv[0], argv[1]
    if cmd != "imports" and len(argv) != 3:
        print(usage, file=sys.stderr)
        return 2
    try:
        data = read_module(path)
        if cmd == "imports":
            crcs = import_crcs(data)
            for crc, name in crcs:
                print("0x%08x %s" % (crc, name))
            return 0
        crc = import_crc(data, argv[2]) if cmd == "import-crc" else export_crc(data, argv[2])
    except ModuleError as e:
        print("%s: %s" % (path, e), file=sys.stderr)
        return 2
    except (struct.error, IndexError, ValueError) as e:  # a truncated or corrupt ELF
        print("%s: corrupt module: %s" % (path, e), file=sys.stderr)
        return 2
    if crc is None:
        return 1
    print("0x%08x" % crc)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
