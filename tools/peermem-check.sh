#!/usr/bin/env bash
# peermem-check.sh: why won't nvidia_peermem load, and will a DKMS rebuild fix it?
#
# Compares the version (CRC) of ib_register_peer_memory_client that:
#   - nvidia_peermem expects (from its build),
#   - the installed OFED ib_core exports (read from the module file),
#   - each OFED Module.symvers holds, in the order NVIDIA's nvidia-peermem build looks for them,
# and checks the loaded ib_core is the installed one. Prints a verdict and the fix.
#
# Read-only unless --fix: then, if the Module.symvers the NVIDIA build uses doesn't match the
# installed OFED but another copy does, it backs up and replaces it, rebuilds the NVIDIA DKMS
# modules for this kernel and loads nvidia_peermem (after asking).
#
# Usage: sudo tools/peermem-check.sh [--fix] [--yes] [-k KERNEL]
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG
set -uo pipefail

SYM=ib_register_peer_memory_client
KVER=$(uname -r) FIX=0 YES=0
while [[ $# -gt 0 ]]; do
    case $1 in
        --fix) FIX=1 ;;
        --yes|-y) YES=1 ;;
        -k) KVER=$2; shift ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
ARCH=$(uname -m)

if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
say()  { printf '  %s\n' "$*"; }
good() { printf '  %s✔%s %s\n' "$G" "$N" "$*"; }
bad()  { printf '  %s✘%s %s\n' "$R" "$N" "$*"; }
note() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }

# The command needed to decompress module $1 ("" if it isn't compressed)
decomp_tool() { case $1 in *.zst) echo zstd ;; *.xz) echo xz ;; *.gz) echo gzip ;; esac; }
# Run "CMD... <file>" on a module, decompressed to a temporary file first if compressed
ko_plain() {
    local ko=$1 tmp rc=0 t
    shift
    t=$(decomp_tool "$ko")
    [[ -z $t ]] || command -v "$t" >/dev/null || return 1
    case $ko in
        *.zst|*.xz|*.gz)
            tmp=$(mktemp) || return 1
            case $ko in
                *.zst) zstd -qdc "$ko" ;;
                *.xz)  xz -dc "$ko" ;;
                *.gz)  gzip -dc "$ko" ;;
            esac >"$tmp" 2>/dev/null && "$@" "$tmp" || rc=1
            rm -f "$tmp"
            return $rc ;;
        *) "$@" "$ko" ;;
    esac
}
# Section "NAME" of ELF file $2: prints "offset size" (decimal), or nothing
_elf_section() {
    readelf -SW "$2" 2>/dev/null | awk -v n="$1" '{sub(/^ *\[ *[0-9]+\] */, "")} $1 == n {print $4, $5; exit}' \
        | { read -r o z && [[ -n $o ]] && echo "$(( 0x$o )) $(( 0x$z ))"; }
}
# Symbol versions (CRCs) module file $1 expects, read from its __versions section, as
# "0x<crc> <symbol>" lines. Handles the classic fixed 64-byte entries (u64 crc, name) and the
# variable-length ones some kernels use (u32 entry length, u32 crc, name, padded to 4 bytes),
# which kmod 31 (Ubuntu 24.04) can't read.
_elf_import_crcs() {
    local o z
    read -r o z < <(_elf_section __versions "$1") || return 1
    [[ -n $z && $z -gt 8 ]] || return 1
    od -An -v -tu1 -j "$o" -N "$z" "$1" | awk -v size="$z" '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        function le32(p) { return b[p] + 256 * (b[p+1] + 256 * (b[p+2] + 256 * b[p+3])) }
        function hex(p) { return sprintf("0x%02x%02x%02x%02x", b[p+3], b[p+2], b[p+1], b[p]) }
        END {
            classic = (size % 64 == 0 && b[4] + b[5] + b[6] + b[7] == 0)
            p = 0
            while (p + 8 < size) {
                if (classic) { c = hex(p); step = 64 }
                else { step = le32(p); c = hex(p + 4); if (step < 12 || step % 4 || p + step > size) exit 1 }
                name = ""
                for (q = p + 8; q < p + step && q < size && b[q] != 0; q++) name = name sprintf("%c", b[q])
                print c, name
                p += step
            }
        }'
}
# CRC module file $2 exports for symbol $1, as 0x%08x. Via the __crc_<sym> symbol (into __kcrctab*,
# or absolute before kernel 5.19); else via the export table: __kcrctab* is parallel to __ksymtab*,
# and __ksymtab*'s relocations name the exported (global) symbol of each entry.
_elf_export_crc() {
    local sym=$1 f=$2 val ndx off sec roff ko kz sz esz
    read -r val ndx < <(readelf -sW "$f" | awk -v s="__crc_$sym" '$8 == s {print $2, $7; exit}')
    if [[ -n ${val:-} && -n ${ndx:-} ]]; then
        if [[ $ndx == ABS ]]; then printf '0x%08x\n' $(( 0x$val & 0xffffffff )); return 0; fi
        off=$(readelf -SW "$f" | awk -v n="$ndx" '{sub(/^ *\[ */, ""); sub(/\]/, "")} $1 == n {print $5; exit}')
        [[ -n $off ]] || return 1
        printf '0x%s\n' "$(od -An -tx4 -j $(( 0x$off + 0x$val )) -N4 "$f" | tr -d ' \n')"
        return 0
    fi
    read -r sec roff < <(readelf -rW "$f" 2>/dev/null | awk -v s="$sym" '
        /^Relocation section/ { sec = $3; gsub(/\047/, "", sec) }
        sec ~ /^\.rela__ksymtab(_gpl)?$/ && $5 == s && $6 == "+" && $7 == "0" { print sec, $1; exit }')
    [[ -n ${sec:-} ]] || return 1
    sec=${sec#.rela}
    read -r _ sz < <(_elf_section "$sec" "$f")
    read -r ko kz < <(_elf_section "${sec/ksymtab/kcrctab}" "$f")
    [[ -n ${sz:-} && -n ${kz:-} && $kz -gt 0 ]] || return 1
    esz=$(( sz / (kz / 4) ))
    [[ $esz -gt 0 && $(( 0x$roff % esz )) -eq 0 ]] || return 1
    printf '0x%s\n' "$(od -An -tx4 -j $(( ko + 0x$roff / esz * 4 )) -N4 "$f" | tr -d ' \n')"
}
# CRC module $1 expects for $SYM (its __versions table; kmod as a fallback)
expects() {
    local c
    c=$(ko_plain "$1" _elf_import_crcs | awk -v s="$SYM" '$2 == s {print $1; exit}')
    [[ -n $c ]] || c=$(modprobe --dump-modversions "$1" 2>/dev/null | awk -v s="$SYM" '$2 == s {print tolower($1); exit}')
    [[ -n $c ]] && echo "$c"
}
# Whether module $1's symbol versions can be read here; records a missing decompressor in
# MISSING_TOOLS (so call it outside $(...))
readable() {
    local t
    t=$(decomp_tool "$1")
    if [[ -n $t ]] && ! command -v "$t" >/dev/null; then MISSING_TOOLS[$t]=1; return 1; fi
    ko_plain "$1" _elf_import_crcs >/dev/null 2>&1 || modprobe --dump-modversions "$1" 2>/dev/null | grep -q .
}
exports() { ko_plain "$1" _elf_export_crc "$SYM"; }
symvers_crc() { awk -v s="$SYM" '$2 == s {print tolower($1); exit}' "$1" 2>/dev/null; }
mtime() { stat -c %y "$1" 2>/dev/null | cut -d. -f1; }

declare -A MISSING_TOOLS=()
for c in modinfo modprobe readelf od; do
    command -v "$c" >/dev/null || { echo "needs $c (binutils/kmod)" >&2; exit 2; }
done
[[ $EUID -eq 0 ]] || note "Not root: some files may be unreadable and dmesg may be hidden"

echo "${B}nvidia_peermem / OFED ib_core check for kernel $KVER${N}"

# ---- nvidia_peermem
if [[ -d /sys/module/nvidia_peermem && $KVER == "$(uname -r)" ]]; then
    good "nvidia_peermem is loaded: nothing to fix"
    exit 0
fi
PK=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1)
if [[ -z $PK ]]; then
    bad "No nvidia_peermem module for $KVER (is the NVIDIA driver installed for this kernel?)"
    exit 1
fi
PCRC=$(expects "$PK") PREAD=1
[[ -z $PCRC ]] && ! readable "$PK" && PREAD=0
say "nvidia_peermem: $PK ($(mtime "$PK"))"
if [[ -n $PCRC ]]; then say "  expects $SYM $PCRC"
elif [[ $PREAD -eq 1 ]]; then say "  expects no $SYM: built without the OFED peer-memory API"
else say "  expects $SYM: COULDN'T READ the module's symbol versions"; fi
while IFS= read -r f; do
    [[ $f == "$PK" ]] && continue
    say "  other copy: $f ($(mtime "$f")), expects $(expects "$f" || true)"
done < <(find /lib/modules/"$KVER" -name 'nvidia-peermem.ko*' 2>/dev/null)

# ---- ib_core, and the module that actually exports $SYM (ib_core in most OFED builds)
IBC=$(modinfo -k "$KVER" -F filename ib_core 2>/dev/null | head -1)
OFED_IB=0
[[ $IBC == */updates/* || $IBC == */extra/* ]] && OFED_IB=1
say "ib_core: ${IBC:-not found}$([[ $OFED_IB -eq 1 ]] && echo " (OFED)" || echo " (inbox)")"
EXPMOD="" EXPWHERE=""
if [[ $KVER == "$(uname -r)" ]]; then     # the kernel's own answer, if the exporter is loaded
    EXPMOD=$(awk -v s="$SYM" '$3 == s && $4 ~ /^\[/ {gsub(/[][]/, "", $4); print $4; exit}' /proc/kallsyms 2>/dev/null)
    [[ -n $EXPMOD ]] && EXPWHERE="per /proc/kallsyms"
fi
if [[ -z $EXPMOD ]]; then                 # else the module OFED's build recorded for it
    for f in /usr/src/ofa_kernel/"$ARCH"/"$KVER"/Module.symvers /usr/src/ofa_kernel/"$KVER"/Module.symvers \
             /usr/src/ofa_kernel/default/Module.symvers; do
        m=$(awk -v s="$SYM" '$2 == s {print $3; exit}' "$f" 2>/dev/null)
        [[ -n $m ]] && { EXPMOD=${m##*/}; EXPWHERE="per $f"; break; }
    done
fi
EXPMOD=${EXPMOD:-ib_core}
[[ -n $EXPWHERE ]] || EXPWHERE="assumed: not loaded, and no OFED Module.symvers names it"
IB=$IBC
if [[ $EXPMOD != ib_core ]]; then
    IB=$(modinfo -k "$KVER" -F filename "$EXPMOD" 2>/dev/null | head -1)
    note "$SYM is exported by $EXPMOD, not ib_core ($EXPWHERE): checking ${IB:-$EXPMOD (not found)}"
else
    say "  $SYM is exported by ib_core ($EXPWHERE)"
fi
ICRC=""
IREAD=1
if [[ -n $IB ]]; then
    ICRC=$(exports "$IB") || ICRC=""
    [[ -z $ICRC ]] && ! readable "$IB" && IREAD=0
fi
if [[ -n $ICRC ]]; then say "  exports $SYM $ICRC"
elif [[ $IREAD -eq 1 ]]; then say "  doesn't export $SYM"
else say "  exports $SYM: COULDN'T READ the module"; fi
LOADED_OK=1
if [[ $KVER == "$(uname -r)" && -r /sys/module/$EXPMOD/srcversion ]]; then
    lsrc=$(cat "/sys/module/$EXPMOD/srcversion") dsrc=$(modinfo -k "$KVER" -F srcversion "$EXPMOD" 2>/dev/null | head -1)
    if [[ $lsrc == "$dsrc" ]]; then
        say "  loaded $EXPMOD is this file (srcversion $lsrc)"
    else
        LOADED_OK=0
        say "  loaded $EXPMOD is NOT this file (srcversion loaded $lsrc, file $dsrc)"
    fi
fi

# ---- the initramfs copy (loads before the root filesystem's, if it's there)
INITRD=/boot/initrd.img-$KVER INITRD_BAD=0
if [[ -r $INITRD ]] && command -v lsinitramfs >/dev/null && command -v unmkinitramfs >/dev/null; then
    EXPPAT=${EXPMOD//_/[-_]}
    ird=$(timeout 120 lsinitramfs "$INITRD" 2>/dev/null | grep -E "/${EXPPAT}\.ko" | head -1)
    if [[ -z $ird ]]; then
        say "initramfs $INITRD: no $EXPMOD (loaded from the root filesystem at boot)"
    else
        tmpd=$(mktemp -d)
        if timeout 300 unmkinitramfs "$INITRD" "$tmpd" >/dev/null 2>&1; then
            ic=$(find "$tmpd" -regextype posix-extended -regex ".*/${EXPPAT}\.ko.*" | head -1)
            isrc=$(modinfo -F srcversion "$ic" 2>/dev/null)
            dsrc=$(modinfo -k "$KVER" -F srcversion "$EXPMOD" 2>/dev/null | head -1)
            say "initramfs $INITRD has ${ird} (srcversion $isrc, exports $SYM $(exports "$ic" || echo '?'))"
            if [[ -n $isrc && $isrc != "$dsrc" ]]; then
                INITRD_BAD=1
                say "  which is NOT the installed $EXPMOD ($dsrc): it loads first at boot"
            else
                say "  same as the installed $EXPMOD"
            fi
        else
            say "initramfs $INITRD lists $ird, but unmkinitramfs failed, so it can't be compared"
        fi
        rm -rf "$tmpd"
    fi
fi

# ---- Module.symvers candidates
USED=""
say "OFED Module.symvers, in the order NVIDIA's build looks (the first directory that exists is used):"
for d in /usr/src/ofa_kernel/"$ARCH"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default /var/lib/dkms/mlnx-ofed-kernel; do
    if [[ ! -e $d ]]; then say "  -          $d (absent)"; continue; fi
    m=" "
    [[ -z $USED ]] && { USED=$d/Module.symvers; m="*"; }
    say "  $m $(printf '%-10s' "$(symvers_crc "$d/Module.symvers" || true)") $d/Module.symvers $( [[ -r $d/Module.symvers ]] && echo "($(mtime "$d/Module.symvers"))" || echo "(missing)")"
done
[[ -L /usr/src/ofa_kernel/default ]] && say "    (/usr/src/ofa_kernel/default -> $(readlink /usr/src/ofa_kernel/default), which resolves to $(readlink -f /usr/src/ofa_kernel/default))"
UCRC=""
[[ -n $USED ]] && UCRC=$(symvers_crc "$USED")
# Every Module.symvers on the system that has $SYM: the one with nvidia_peermem's version is
# what its build actually used; one with the installed exporter's version is what it should use
GOOD_SV="" BUILT_FROM=()
say "Every Module.symvers with $SYM (= marks a match):"
mapfile -t OTHERS < <(find /usr/src /var/lib/dkms /lib/modules -maxdepth 8 -name Module.symvers \
    -exec grep -lw -- "$SYM" {} + 2>/dev/null | sort -u)
for f in "${OTHERS[@]}"; do
    c=$(symvers_crc "$f" || true)
    [[ -n $c ]] || continue
    m=""
    # (for --fix, only this kernel's files count: another kernel's may share the version by chance)
    ours=0; [[ $f == */"$KVER"/* || ( -n $USED && $f -ef $USED ) ]] && ours=1
    if [[ -n $PCRC && $c == "$PCRC" ]]; then m+=" =nvidia_peermem's"; [[ $ours -eq 1 ]] && BUILT_FROM+=("$f"); fi
    if [[ -n $ICRC && $c == "$ICRC" ]]; then
        m+=" =installed $EXPMOD's"
        if [[ $ours -eq 1 ]] && { [[ -z $GOOD_SV ]] || [[ -n $USED && $f -ef $USED ]]; }; then GOOD_SV=$f; fi
    fi
    say "  $(printf '%-10s' "$c") $f ($(mtime "$f"))$m"
done
[[ ${#OTHERS[@]} -eq 0 ]] && say "  (none found)"

NV=$(dkms status nvidia -k "$KVER" 2>/dev/null | grep -E ': installed' | sed -nE 's|^nvidia/([^,:]+)[,:].*|\1|p' | head -1)
# When DKMS compiled the installed nvidia-peermem: the identical copy in the DKMS tree ("dkms
# install" copies from there; the installed file's own date is only that of the last install)
DKB=""
for f in /var/lib/dkms/nvidia/*/"$KVER"/*/module/nvidia-peermem.ko*; do
    [[ -f $f ]] && cmp -s "$f" "$PK" && { DKB=$f; break; }     # the build the installed one is a copy of
done
if [[ -n $DKB ]]; then NV=${DKB#/var/lib/dkms/nvidia/}; NV=${NV%%/*}; fi   # rebuild that version
SV_FOR_TIME=""
for d in /usr/src/ofa_kernel/"$ARCH"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default; do
    if [[ -d $d ]]; then [[ -r $d/Module.symvers ]] && SV_FOR_TIME=$d/Module.symvers; break; fi
done
STALE_BUILD=0
if [[ -n $DKB ]]; then
    say "NVIDIA DKMS last compiled nvidia-peermem on $(mtime "$DKB") ($DKB)"
    if [[ -n $SV_FOR_TIME && $DKB -ot $SV_FOR_TIME ]]; then
        STALE_BUILD=1
        say "  which is BEFORE OFED's $SV_FOR_TIME ($(mtime "$SV_FOR_TIME")): the installed module is a copy of a pre-OFED build"
    fi
fi
# What the NVIDIA DKMS build says it used
for f in /var/lib/dkms/nvidia/"${NV:-*}"/build/make.log /var/lib/dkms/nvidia/"${NV:-*}"/"$KVER"/*/log/make.log; do
    [[ -r $f ]] || continue
    say "NVIDIA DKMS build log $f ($(mtime "$f")), lines about OFED:"
    grep -iE 'ofa_kernel|mlnx|KBUILD_EXTRA_SYMBOLS|Module\.symvers|peer_memory' "$f" | head -8 | sed 's/^/    /'
    grep -qiE 'ofa_kernel|mlnx' "$f" || say "    (none: the build log doesn't mention OFED)"
done

# ---- kernel messages
if km=$(dmesg 2>/dev/null | grep 'nvidia_peermem' | tail -3) && [[ -n $km ]]; then
    say "Last kernel messages from nvidia_peermem:"
    sed 's/^/    /' <<<"$km"
fi

# ---- verdict
echo
echo "${B}Verdict${N}"
# (build, then install: "dkms install --force" alone reinstalls the old build without compiling)
REBUILD="sudo dkms build --force nvidia/${NV:-<version>} -k $KVER && sudo dkms install --force nvidia/${NV:-<version>} -k $KVER && sudo modprobe nvidia_peermem"
ACTION=""
DISAGREE=0
grep -q "disagrees about version of symbol $SYM" <<<"${km:-}" && DISAGREE=1
if [[ ${#MISSING_TOOLS[@]} -gt 0 || $PREAD -eq 0 || ($OFED_IB -eq 1 && $IREAD -eq 0) ]]; then
    bad "Couldn't read the compressed kernel modules, so there's no verdict"
    if [[ ${#MISSING_TOOLS[@]} -gt 0 ]]; then
        say "Missing: ${!MISSING_TOOLS[*]}. Install it (sudo apt install ${!MISSING_TOOLS[*]}) and re-run"
    fi
elif [[ $DISAGREE -eq 1 && ( -z $PCRC || -z $ICRC ) && $LOADED_OK -eq 1 ]]; then
    bad "The kernel says nvidia_peermem 'disagrees about version of symbol $SYM', so both modules have it, but this tool read: expects '${PCRC:-none}', exports '${ICRC:-none}'"
    say "So reading the module files went wrong here: no verdict. Please report the output of: readelf -sW <decompressed $EXPMOD.ko> | grep $SYM"
elif [[ $OFED_IB -eq 0 ]]; then
    bad "The ib_core for $KVER is the inbox one: OFED's kernel modules aren't installed for this kernel"
    say "Fix: install/build OFED's kernel part for $KVER (install-deps.sh does), then reboot"
elif [[ $LOADED_OK -eq 0 || $INITRD_BAD -eq 1 ]]; then
    [[ $LOADED_OK -eq 0 ]] && bad "The loaded $EXPMOD isn't the installed OFED one"
    [[ $INITRD_BAD -eq 1 ]] && bad "The initramfs has a different $EXPMOD from the installed one, so it's the one that loads at boot"
    if [[ $INITRD_BAD -eq 1 || $INITRD -ot $IB ]]; then
        say "Fix: sudo update-initramfs -u -k $KVER, then reboot (the initramfs predates the installed $EXPMOD)"
    else
        say "Fix: reboot"
    fi
elif [[ -z $ICRC ]]; then
    bad "The installed $EXPMOD doesn't export $SYM: this OFED has no peer-memory support. Use DMA-BUF, or an OFED with peer memory"
elif [[ -z $PCRC ]]; then
    bad "nvidia_peermem was built without OFED's peer-memory API (built before OFED was installed)"
    if [[ $UCRC == "$ICRC" ]]; then say "Fix (the build will find OFED's symbols now): $REBUILD"; ACTION=rebuild
    else say "And $USED doesn't match the installed $EXPMOD either: see the Module.symvers list above"; fi
elif [[ $STALE_BUILD -eq 1 && $PCRC != "$ICRC" ]]; then
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    say "DKMS last compiled it before OFED was installed or last updated; every 'dkms install --force' since just reinstalled that old build."
    if [[ -n $UCRC && $UCRC == "$ICRC" ]]; then
        say "$USED has the installed OFED's version ($ICRC), so compiling it again fixes this: $REBUILD"
    else
        note "But $USED has ${UCRC:-no $SYM}, not $ICRC: rebuild anyway, and if it still fails, reinstall mlnx-ofed-kernel-dkms"
        say "  $REBUILD"
    fi
    ACTION=rebuild
elif [[ $PCRC == "$ICRC" ]]; then
    good "nvidia_peermem matches the installed OFED $EXPMOD ($PCRC)"
    say "So $SYM isn't why it fails. Try: sudo modprobe nvidia_peermem; sudo dmesg | tail"
elif [[ -n $UCRC && $UCRC == "$ICRC" && ${DKB:-$PK} -ot $USED ]]; then
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    say "$USED (what a rebuild uses) has $ICRC and changed after nvidia_peermem was built (OFED updated since), so a rebuild should fix it: $REBUILD"
    ACTION=rebuild
else
    # Which Module.symvers the build really reads: one with nvidia_peermem's version, if any
    TARGET=$USED
    if [[ ${#BUILT_FROM[@]} -eq 1 ]]; then TARGET=${BUILT_FROM[0]}
    elif [[ ${#BUILT_FROM[@]} -gt 1 ]]; then TARGET=""; fi
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    if [[ ${#BUILT_FROM[@]} -gt 0 ]]; then
        say "nvidia_peermem's version is the one in: ${BUILT_FROM[*]}"
        [[ -n $USED && $UCRC != "$PCRC" ]] && say "(not $USED, where this tool expected the build to look: see the build log lines above)"
    else
        say "The Module.symvers the NVIDIA build should use (${USED:-none found}) has ${UCRC:-no $SYM}, and no Module.symvers for this kernel has $PCRC (other kernels' are only listed above)"
    fi
    if [[ -n $USED && $UCRC == "$ICRC" ]]; then
        say "$USED does match the installed $EXPMOD, but nvidia_peermem was built after it last changed, so the build doesn't read it."
    fi
    say "So every rebuild reproduces the mismatch: the build reads OFED symbols that aren't from the installed OFED."
    if [[ -n $GOOD_SV && -n $TARGET && $GOOD_SV -ef $TARGET ]]; then
        say "But $TARGET already has the installed OFED's version, so a real rebuild should pick it up (one that compiles, not just 'dkms install'): $REBUILD"
        ACTION=rebuild
    elif [[ -n $GOOD_SV && -n $TARGET ]]; then
        say "$GOOD_SV matches the installed $EXPMOD ($ICRC). Fix:"
        say "  sudo cp -a $TARGET $TARGET.orig"
        say "  sudo cp $GOOD_SV $TARGET"
        say "  $REBUILD"
        say "(or reinstall mlnx-ofed-kernel-dkms, which should regenerate /usr/src/ofa_kernel)"
        ACTION=copy
    elif [[ -n $GOOD_SV ]]; then
        say "$GOOD_SV matches the installed $EXPMOD ($ICRC), but several files have nvidia_peermem's version, so it's unclear which the build reads: see the build log lines above"
    else
        say "No Module.symvers for this kernel matches the installed $EXPMOD (a match listed above for another kernel, or without a kernel in its path, isn't used). Fix: reinstall OFED's kernel part (apt install --reinstall mlnx-ofed-kernel-dkms), then $REBUILD"
    fi
fi

[[ $FIX -eq 1 ]] || { [[ -n $ACTION ]] && echo && say "Re-run with --fix to do this."; exit 1; }
[[ -n $ACTION ]] || { echo; say "--fix: nothing this tool can fix automatically"; exit 1; }
[[ $EUID -eq 0 ]] || { echo "--fix needs root" >&2; exit 2; }
[[ -n $NV ]] || { echo "--fix: no nvidia DKMS module found for $KVER (dkms status)" >&2; exit 1; }
if [[ $YES -eq 0 ]]; then
    echo; read -r -p "Apply this fix? [y/N] " ans
    [[ $ans == [yY]* ]] || exit 1
fi
set -e
if [[ $ACTION == copy ]]; then
    dst=$TARGET
    mkdir -p "$(dirname "$dst")"
    if [[ -e $dst ]]; then
        bk=$dst.orig-$(date +%Y%m%d%H%M%S)
        cp -a "$dst" "$bk"
        say "Backed up $dst to $bk"
    fi
    cp "$GOOD_SV" "$dst"
    say "Copied $GOOD_SV to $dst"
fi
dkms build --force "nvidia/$NV" -k "$KVER"
dkms install --force "nvidia/$NV" -k "$KVER"
if [[ $KVER == "$(uname -r)" ]]; then
    if modprobe nvidia_peermem; then good "nvidia_peermem loaded"; exit 0; fi
    bad "nvidia_peermem still doesn't load: re-run this tool to see why"
    exit 1
fi
