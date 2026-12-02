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
# CRC a module expects for $SYM from the modules it uses
_expects() { modprobe --dump-modversions "$1" 2>/dev/null | awk -v s="$SYM" '$2 == s {print tolower($1); exit}'; }
# kmod reads compressed modules itself when built with that compression's support
expects() { local c; c=$(_expects "$1"); [[ -n $c ]] && { echo "$c"; return 0; }; ko_plain "$1" _expects; }
# Whether module $1 can be read here (kmod reads it directly, or it decompresses); records
# a missing decompressor in MISSING_TOOLS (call it outside $(...))
readable() {
    local t
    modprobe --dump-modversions "$1" 2>/dev/null | grep -q . && return 0
    t=$(decomp_tool "$1")
    if [[ -n $t ]] && ! command -v "$t" >/dev/null; then MISSING_TOOLS[$t]=1; return 1; fi
    ko_plain "$1" true
}
# CRC a module exports for $SYM: __crc_SYM points into __kcrctab (kernel >= 5.19) or is an
# absolute symbol whose value is the CRC (older kernels)
_exports() {
    local f=$1 val ndx off
    read -r val ndx < <(readelf -sW "$f" | awk -v s="__crc_$SYM" '$8 == s {print $2, $7; exit}') || return 1
    [[ -n $val && -n $ndx ]] || return 1
    [[ $ndx == ABS ]] && { printf '0x%08x\n' $(( 0x$val & 0xffffffff )); return 0; }
    off=$(readelf -SW "$f" | awk -v n="$ndx" '{sub(/^ *\[ */, ""); sub(/\]/, "")} $1 == n {print $5; exit}')
    [[ -n $off ]] || return 1
    printf '0x%s\n' "$(od -An -tx4 -j $(( 0x$off + 0x$val )) -N4 "$f" | tr -d ' \n')"
}
exports() { ko_plain "$1" _exports; }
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

# ---- ib_core
IB=$(modinfo -k "$KVER" -F filename ib_core 2>/dev/null | head -1)
ICRC="" OFED_IB=0
[[ $IB == */updates/* || $IB == */extra/* ]] && OFED_IB=1
say "ib_core: ${IB:-not found}$([[ $OFED_IB -eq 1 ]] && echo " (OFED)" || echo " (inbox)")"
IREAD=1
if [[ -n $IB ]]; then
    ICRC=$(exports "$IB") || ICRC=""
    [[ -z $ICRC ]] && ! readable "$IB" && IREAD=0
fi
if [[ -n $ICRC ]]; then say "  exports $SYM $ICRC"
elif [[ $IREAD -eq 1 ]]; then say "  doesn't export $SYM"
else say "  exports $SYM: COULDN'T READ the module"; fi
LOADED_OK=1
if [[ $KVER == "$(uname -r)" && -r /sys/module/ib_core/srcversion ]]; then
    lsrc=$(cat /sys/module/ib_core/srcversion) dsrc=$(modinfo -k "$KVER" -F srcversion ib_core 2>/dev/null | head -1)
    if [[ $lsrc == "$dsrc" ]]; then
        say "  loaded ib_core is this file (srcversion $lsrc)"
    else
        LOADED_OK=0
        say "  loaded ib_core is NOT this file (srcversion loaded $lsrc, file $dsrc)"
    fi
fi

# ---- the initramfs copy (loads before the root filesystem's, if it's there)
INITRD=/boot/initrd.img-$KVER INITRD_BAD=0
if [[ -r $INITRD ]] && command -v lsinitramfs >/dev/null && command -v unmkinitramfs >/dev/null; then
    ird=$(timeout 120 lsinitramfs "$INITRD" 2>/dev/null | grep -E '/ib_core\.ko' | head -1)
    if [[ -z $ird ]]; then
        say "initramfs $INITRD: no ib_core (loaded from the root filesystem at boot)"
    else
        tmpd=$(mktemp -d)
        if timeout 300 unmkinitramfs "$INITRD" "$tmpd" >/dev/null 2>&1; then
            ic=$(find "$tmpd" -name 'ib_core.ko*' | head -1)
            isrc=$(modinfo -F srcversion "$ic" 2>/dev/null)
            dsrc=$(modinfo -k "$KVER" -F srcversion ib_core 2>/dev/null | head -1)
            say "initramfs $INITRD has ${ird} (srcversion $isrc, exports $SYM $(exports "$ic" || echo '?'))"
            if [[ -n $isrc && $isrc != "$dsrc" ]]; then
                INITRD_BAD=1
                say "  which is NOT the installed ib_core ($dsrc): it loads first at boot"
            else
                say "  same as the installed ib_core"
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
[[ -L /usr/src/ofa_kernel/default ]] && say "    (/usr/src/ofa_kernel/default -> $(readlink /usr/src/ofa_kernel/default))"
UCRC=""
[[ -n $USED ]] && UCRC=$(symvers_crc "$USED")
# Other copies (e.g. from the OFED DKMS build tree), which may match the installed ib_core
GOOD_SV=""
mapfile -t OTHERS < <(find /var/lib/dkms/mlnx-ofed-kernel /usr/src/ofa_kernel /usr/src -maxdepth 6 -name Module.symvers 2>/dev/null \
    | grep -E 'ofa_kernel|mlnx-ofed-kernel' | sort -u)
for f in "${OTHERS[@]}"; do
    [[ $f -ef $USED ]] && continue
    c=$(symvers_crc "$f" || true)
    [[ -n $c ]] || continue
    say "    other: $(printf '%-10s' "$c") $f ($(mtime "$f"))"
    [[ -z $GOOD_SV && -n $ICRC && $c == "$ICRC" ]] && GOOD_SV=$f
done

# ---- kernel messages
if km=$(dmesg 2>/dev/null | grep 'nvidia_peermem' | tail -3) && [[ -n $km ]]; then
    say "Last kernel messages from nvidia_peermem:"
    sed 's/^/    /' <<<"$km"
fi

# ---- verdict
echo
echo "${B}Verdict${N}"
NV=$(dkms status nvidia -k "$KVER" 2>/dev/null | sed -nE 's|^nvidia/([^,:]+)[,:].*|\1|p' | head -1)
REBUILD="sudo dkms install --force nvidia/${NV:-<version>} -k $KVER && sudo modprobe nvidia_peermem"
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
    say "So reading the module files went wrong here: no verdict. Please report the output of: readelf -sW <decompressed ib_core.ko> | grep $SYM"
elif [[ $OFED_IB -eq 0 ]]; then
    bad "The ib_core for $KVER is the inbox one: OFED's kernel modules aren't installed for this kernel"
    say "Fix: install/build OFED's kernel part for $KVER (install-deps.sh does), then reboot"
elif [[ $LOADED_OK -eq 0 || $INITRD_BAD -eq 1 ]]; then
    [[ $LOADED_OK -eq 0 ]] && bad "The loaded ib_core isn't the installed OFED one"
    [[ $INITRD_BAD -eq 1 ]] && bad "The initramfs has a different ib_core from the installed one, so it's the one that loads at boot"
    if [[ $INITRD_BAD -eq 1 || $INITRD -ot $IB ]]; then
        say "Fix: sudo update-initramfs -u -k $KVER, then reboot (the initramfs predates the installed ib_core)"
    else
        say "Fix: reboot"
    fi
elif [[ -z $ICRC ]]; then
    bad "The installed OFED ib_core doesn't export $SYM: this OFED has no peer-memory support. Use DMA-BUF, or an OFED with peer memory"
elif [[ -z $PCRC ]]; then
    bad "nvidia_peermem was built without OFED's peer-memory API (built before OFED was installed)"
    if [[ $UCRC == "$ICRC" ]]; then say "Fix (the build will find OFED's symbols now): $REBUILD"; ACTION=rebuild
    else say "And $USED doesn't match the installed ib_core either: see below"; fi
elif [[ $PCRC == "$ICRC" ]]; then
    good "nvidia_peermem matches the installed OFED ib_core ($PCRC)"
    say "So $SYM isn't why it fails. Try: sudo modprobe nvidia_peermem; sudo dmesg | tail"
elif [[ -n $UCRC && $UCRC == "$ICRC" ]]; then
    bad "nvidia_peermem expects $PCRC, but the installed OFED ib_core exports $ICRC"
    say "$USED (what a rebuild uses) has $ICRC, so a rebuild should fix it: $REBUILD"
    if [[ $PK -ot $USED ]]; then
        say "(nvidia_peermem was built before that Module.symvers changed: consistent with OFED being updated since)"
    else
        note "But nvidia_peermem was built after $USED last changed, so its last build didn't use it."
        say "  Check the NVIDIA DKMS make.log (/var/lib/dkms/nvidia/${NV:-*}/build/make.log) for the OFED path it used"
    fi
    ACTION=rebuild
else
    bad "nvidia_peermem expects $PCRC and the installed OFED ib_core exports $ICRC, but the Module.symvers the NVIDIA build uses (${USED:-none found}) has ${UCRC:-no $SYM}"
    say "So every rebuild reproduces the mismatch: that Module.symvers isn't from the installed OFED."
    if [[ -n $GOOD_SV ]]; then
        say "$GOOD_SV matches the installed ib_core ($ICRC). Fix:"
        say "  sudo cp -a ${USED:-/usr/src/ofa_kernel/$ARCH/$KVER/Module.symvers} ${USED:-/usr/src/ofa_kernel/$ARCH/$KVER/Module.symvers}.orig"
        say "  sudo cp $GOOD_SV ${USED:-/usr/src/ofa_kernel/$ARCH/$KVER/Module.symvers}"
        say "  $REBUILD"
        say "(or reinstall mlnx-ofed-kernel-dkms, which should regenerate /usr/src/ofa_kernel)"
        ACTION=copy
    else
        say "No Module.symvers on this system matches it. Fix: reinstall OFED's kernel part (apt install --reinstall mlnx-ofed-kernel-dkms), then $REBUILD"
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
    dst=${USED:-/usr/src/ofa_kernel/$ARCH/$KVER/Module.symvers}
    mkdir -p "$(dirname "$dst")"
    if [[ -e $dst ]]; then
        bk=$dst.orig-$(date +%Y%m%d%H%M%S)
        cp -a "$dst" "$bk"
        say "Backed up $dst to $bk"
    fi
    cp "$GOOD_SV" "$dst"
    say "Copied $GOOD_SV to $dst"
fi
dkms install --force "nvidia/$NV" -k "$KVER"
if [[ $KVER == "$(uname -r)" ]]; then
    if modprobe nvidia_peermem; then good "nvidia_peermem loaded"; exit 0; fi
    bad "nvidia_peermem still doesn't load: re-run this tool to see why"
    exit 1
fi
