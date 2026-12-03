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
ARCH=$(uname -m)
OFA_ROOT=""   # (tests point it elsewhere)
PROG=peermem-check.sh   # (for messages: piped into bash, $0 is "bash")
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}")")   # (resolving symlinks)

# Python helpers (src/gpudirect, stdlib only), run isolated (-I) so nothing from the environment or
# the current directory gets imported (these scripts run as root). From a clone, our src/ goes first
# on sys.path. The installed console scripts set GPUDIRECT_PY to their venv's python, which has the
# package already, and GPUDIRECT_SRC to "". In a single-file build (tools/build-dist.py),
# GPUDIRECT_SRC is "zip:": the package is in GPUDIRECT_ZIP (zipped, base64, defined near the end of
# the script), passed to python on fd 9 and imported from memory (nothing is written to disk).
GPUDIRECT_SRC=${GPUDIRECT_SRC-$SELF_DIR/../src}
gpy() {
    "${GPUDIRECT_PY:-python3}" -I -c 'import runpy, sys
src = sys.argv.pop(1)
if src == "zip:":  # a single-file build: bash passes the package (zipped, base64) on fd 9
    import base64, importlib.abc, importlib.util, io, zipfile
    try:
        with open(9, "rb") as f:
            z = zipfile.ZipFile(io.BytesIO(base64.b64decode(f.read())))
    except (OSError, ValueError, zipfile.BadZipFile) as e:
        sys.stderr.write("gpy: no Python helpers on fd 9 (%s)\n" % e)
        sys.exit(2)

    class InMemory(importlib.abc.MetaPathFinder, importlib.abc.InspectLoader):
        """Imports the package from the zip in memory: nothing is written to disk."""

        def path(self, name):
            p = name.replace(".", "/")
            return next((f for f in (p + "/__init__.py", p + ".py") if f in z.NameToInfo), None)

        def find_spec(self, name, path=None, target=None):
            f = self.path(name)
            return f and importlib.util.spec_from_loader(name, self, is_package=self.is_package(name))

        def is_package(self, name):
            return self.path(name).endswith("/__init__.py")

        def get_source(self, name):
            return z.read(self.path(name)).decode()

        def get_code(self, name):
            return compile(z.read(self.path(name)), "single-file-build/" + self.path(name), "exec")

    sys.meta_path.insert(0, InMemory())
    src = ""
if src:
    sys.path.insert(0, src)
runpy.run_module(sys.argv.pop(1), run_name="__main__", alter_sys=True)' "$GPUDIRECT_SRC" "$@" 9< <(printf %s "${GPUDIRECT_ZIP:-}")
}
# Without the helpers, checks would give wrong answers rather than errors: stop instead
gpy_check() {
    command -v "${GPUDIRECT_PY:-python3}" >/dev/null || { echo "$PROG: needs python3" >&2; exit 2; }
    if [[ $GPUDIRECT_SRC == zip: ]]; then   # a single-file build: the helpers are in GPUDIRECT_ZIP
        [[ -n ${GPUDIRECT_ZIP:-} ]] || {
            echo "$PROG: this single-file copy has lost its Python helpers (GPUDIRECT_ZIP is empty):" \
                 "download it again" >&2
            exit 2
        }
    elif [[ -n $GPUDIRECT_SRC && ! -f $GPUDIRECT_SRC/gpudirect/__init__.py ]]; then
        echo "$PROG: its Python helpers aren't in $GPUDIRECT_SRC/gpudirect. Run it from the" \
             "gpu-direct-tests clone (it needs src/ there), or install it with uv (see README.md)" >&2
        exit 2
    fi
}
# A helper's KEY=value output (stdin) into variables PREFIX_KEY, for the keys named: KEY for a
# value (last one wins; "" if absent), KEY@ for a list (an array of every KEY= line; may be empty).
# Other lines are ignored. E.g. gpy_kv CUFILE CUR WANT SET@ <<<"$out" sets CUFILE_CUR, CUFILE_SET...
# shellcheck disable=SC2178  # (_gkv_r points at an array or a value)
gpy_kv() {
    local _gkv_p=$1 _gkv_k _gkv_line
    shift
    local -A _gkv_list=() _gkv_one=()
    for _gkv_k; do
        local -n _gkv_r=${_gkv_p}_${_gkv_k%@}
        if [[ $_gkv_k == *@ ]]; then _gkv_list[${_gkv_k%@}]=1; _gkv_r=(); else _gkv_one[$_gkv_k]=1; _gkv_r=""; fi
        unset -n _gkv_r
    done
    while IFS= read -r _gkv_line; do
        [[ $_gkv_line =~ ^[A-Z_][A-Z0-9_]*= ]] || continue   # (not stray stderr, nor "=x")
        _gkv_k=${_gkv_line%%=*}
        if [[ -n ${_gkv_list[$_gkv_k]:-} ]]; then
            local -n _gkv_r=${_gkv_p}_$_gkv_k; _gkv_r+=("${_gkv_line#*=}"); unset -n _gkv_r
        elif [[ -n ${_gkv_one[$_gkv_k]:-} ]]; then
            local -n _gkv_r=${_gkv_p}_$_gkv_k; _gkv_r=${_gkv_line#*=}; unset -n _gkv_r
        fi
    done
    return 0
}
# ---- end of the gpy block (the same in every script that has one: tests/bats/contract.bats checks)

if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
say()  { printf '  %s\n' "$*"; }
good() { printf '  %s✔%s %s\n' "$G" "$N" "$*"; }
bad()  { printf '  %s✘%s %s\n' "$R" "$N" "$*"; }
note() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }

# The tool needed to read module $1 ("" if none: .xz/.gz are read with Python's stdlib)
decomp_tool() { case $1 in *.zst) echo zstd ;; esac; }
# CRC module $1 expects for $SYM (its __versions table; kmod as a fallback)
expects() {
    local c
    c=$(gpy gpudirect.kmod import-crc "$1" "$SYM" 2>/dev/null)
    [[ -n $c ]] || c=$(modprobe --dump-modversions "$1" 2>/dev/null | awk -v s="$SYM" '$2 == s {print tolower($1); exit}')
    [[ -n $c ]] && echo "$c"
}
# Whether module $1's symbol versions can be read here; records a missing decompressor in
# MISSING_TOOLS (so call it outside $(...))
readable() {
    local t
    t=$(decomp_tool "$1")
    if [[ -n $t ]] && ! command -v "$t" >/dev/null; then MISSING_TOOLS[$t]=1; return 1; fi
    gpy gpudirect.kmod imports "$1" >/dev/null 2>&1 || modprobe --dump-modversions "$1" 2>/dev/null | grep -q .
}
exports() { gpy gpudirect.kmod export-crc "$1" "$SYM" 2>/dev/null; }
symvers_crc() { awk -v s="$SYM" '$2 == s {print tolower($1); exit}' "$1" 2>/dev/null; }
mtime() { stat -c %y "$1" 2>/dev/null | cut -d. -f1; }

declare -A MISSING_TOOLS=()
# An option's value: "shift 2" with nothing left would leave $1 as it is and loop forever
need_arg() { [[ $# -ge 2 ]] || { echo "$PROG: $1 needs a value" >&2; exit 2; }; }
# Piped into bash (curl ... | sudo bash -s): the script itself is on stdin, so prompts can't use it
SCRIPT_ON_STDIN=0
[[ -n ${BASH_SOURCE[0]:-} ]] || SCRIPT_ON_STDIN=1
# A y/N answer to PROMPT: from stdin, or /dev/tty when the script is on stdin (no terminal: no)
confirm() {
    local ans="" tty=0
    if [[ $SCRIPT_ON_STDIN -eq 1 ]]; then { exec {tty}</dev/tty; } 2>/dev/null || return 1; fi
    read -r -p "$1" ans <&"$tty" || true
    [[ $tty -eq 0 ]] || exec {tty}<&-
    [[ $ans == [yY]* ]]
}

# The usage: this script's header comment (piped into bash, there's no file to read it from)
usage() {
    if [[ $SCRIPT_ON_STDIN -eq 0 && -r $0 ]]; then sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    else echo "usage: peermem-check.sh [--fix] [--yes] [-k KERNEL]  (see https://github.com/jovial/gpu-direct-tests/blob/master/tools/peermem-check.sh)"; fi
}

# The script's flow: argument parsing, preflight, the work (called from the last line)
main() {

while [[ $# -gt 0 ]]; do
    case $1 in
        --fix) FIX=1 ;;
        --yes|-y) YES=1 ;;
        -k) need_arg "$@"; KVER=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
gpy_check

for c in modinfo modprobe python3; do
    command -v "$c" >/dev/null || { echo "needs $c (kmod, python3)" >&2; exit 2; }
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

# What NVIDIA's nvidia-peermem build takes from OFED (the first of its OFA_CANDIDATES that exists)
if ! out=$(gpy gpudirect.peermem ofa arch="$ARCH" kver="$KVER" root="$OFA_ROOT" 2>&1); then
    bad "Couldn't read OFED's Module.symvers (gpudirect.peermem ofa): $out"
    exit 2
fi
gpy_kv OFA USED SYMVERS SYMVERS_CRC EXPORTER EXPORTER_FROM CANDIDATE@ <<<"$out"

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
if [[ -z $EXPMOD && -n $OFA_EXPORTER_FROM ]]; then   # else the module OFED's build recorded for it
    EXPMOD=$OFA_EXPORTER EXPWHERE="per $OFA_EXPORTER_FROM"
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
for d in "${OFA_CANDIDATE[@]}"; do
    if [[ ! -e $d ]]; then say "  -          $d (absent)"; continue; fi
    m=" "
    [[ $d == "$OFA_USED" ]] && { USED=$d/Module.symvers; m="*"; }
    say "  $m $(printf '%-10s' "$(symvers_crc "$d/Module.symvers" || true)") $d/Module.symvers $( [[ -r $d/Module.symvers ]] && echo "($(mtime "$d/Module.symvers"))" || echo "(missing)")"
done
d=${OFA_CANDIDATE[2]:-}   # .../ofa_kernel/default
[[ -L $d ]] && say "    ($d -> $(readlink "$d"), which resolves to $(readlink -f "$d"))"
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
SV_FOR_TIME=$OFA_SYMVERS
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
# The decision is gpudirect.peermem's: it gets the facts gathered above
args=(kver="$KVER" pcrc="$PCRC" pread="$PREAD" pk="$PK" dkb="$DKB" stale_build="$STALE_BUILD"
      ofed_ib="$OFED_IB" expmod="$EXPMOD" ib="$IB" icrc="$ICRC" iread="$IREAD" loaded_ok="$LOADED_OK"
      initrd="$INITRD" initrd_bad="$INITRD_BAD" used="$USED" ucrc="$UCRC" good_sv="$GOOD_SV"
      dmesg="${km:-}" nv="$NV")
for f in "${BUILT_FROM[@]}"; do args+=(built_from="$f"); done
for t in "${!MISSING_TOOLS[@]}"; do args+=(missing="$t"); done
if ! out=$(gpy gpudirect.peermem verdict "${args[@]}" 2>&1); then
    bad "No verdict: gpudirect.peermem failed: $out"
    exit 2
fi
while IFS= read -r line; do
    case ${line%%=*} in
        BAD) bad "${line#*=}" ;; GOOD) good "${line#*=}" ;; NOTE) note "${line#*=}" ;; SAY) say "${line#*=}" ;;
    esac
done <<<"$out"
gpy_kv V ACTION TARGET <<<"$out"
ACTION=$V_ACTION TARGET=$V_TARGET

[[ $FIX -eq 1 ]] || { [[ -n $ACTION ]] && echo && say "Re-run with --fix to do this."; exit 1; }
[[ -n $ACTION ]] || { echo; say "--fix: nothing this tool can fix automatically"; exit 1; }
[[ $EUID -eq 0 ]] || { echo "--fix needs root" >&2; exit 2; }
[[ -n $NV ]] || { echo "--fix: no nvidia DKMS module found for $KVER (dkms status)" >&2; exit 1; }
if [[ $YES -eq 0 ]]; then
    echo
    confirm "Apply this fix? [y/N] " || exit 1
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
}

# Sourced (as tests/ do): definitions only. Run: main, called from the last line, so that when the
# script is piped into bash the whole of it has been read before anything runs (nothing that reads
# stdin can then swallow the rest of the script)
[[ ${BASH_SOURCE[0]:-$0} == "$0" ]] || return 0
main "$@"
