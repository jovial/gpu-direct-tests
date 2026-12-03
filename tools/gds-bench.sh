#!/usr/bin/env bash
#
# gds-bench.sh - sweep gdsio on a WekaFS directory: GDS (-x 0) vs CPU bounce (-x 2).
#
# Usage: ./gds-bench.sh -D /mnt/weka/gds-test [-g 0] [-s 2G] [-t "1 4 8 16"] [-i "128K 1M 4M"]
#                       [--strict]   (copy cufile.json with allow_compat_mode=false)
# Output: CSV on stdout (also saved to gds-bench-<host>-<time>.csv).
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG
set -o pipefail

DIR="" GPU=0 SIZE=2G THREADS="1 4 8 16" IOS="128K 1M 4M" STRICT=0
CUDA_HOME=${CUDA_HOME:-/usr/local/cuda}
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}")")
# Python helpers (src/gpudirect, stdlib only), run isolated (-I) so nothing from the environment or
# the current directory gets imported (these scripts run as root). From a clone, our src/ goes first
# on sys.path. The installed console scripts set GPUDIRECT_PY to their venv's python, which has the
# package already, and GPUDIRECT_SRC to "". In a single-file build (tools/build-dist.py),
# GPUDIRECT_SRC is zip:<this script>: the package is zipped at its end, after __GPUDIRECT_ZIP__.
GPUDIRECT_SRC=${GPUDIRECT_SRC-$SELF_DIR/../src}
gpy() {
    "${GPUDIRECT_PY:-python3}" -I -c 'import runpy, sys
src = sys.argv.pop(1)
if src.startswith("zip:"):  # a single-file build: the package is zipped at the end of the script
    import atexit, base64, os, tempfile
    try:
        with open(src[4:], "rb") as f:
            blob = base64.b64decode(f.read().split(b"\n__GPUDIRECT_ZIP__\n", 1)[1])
    except (OSError, IndexError, ValueError) as e:
        sys.stderr.write("gpy: no Python helpers in %s (%s)\n" % (src[4:], e))
        sys.exit(2)
    try:
        fd = os.memfd_create("gpudirect")
        src = "/proc/self/fd/%d" % fd
    except (AttributeError, OSError):
        fd, src = tempfile.mkstemp(suffix=".zip")
        atexit.register(os.unlink, src)
    os.write(fd, blob)
if src:
    sys.path.insert(0, src)
runpy.run_module(sys.argv.pop(1), run_name="__main__", alter_sys=True)' "$GPUDIRECT_SRC" "$@"
}
# Without the helpers, checks would give wrong answers rather than errors: stop instead
gpy_check() {
    command -v "${GPUDIRECT_PY:-python3}" >/dev/null || { echo "${0##*/}: needs python3" >&2; exit 2; }
    if [[ $GPUDIRECT_SRC == zip:* ]]; then   # a single-file build: the helpers are in the file itself
        grep -qsx __GPUDIRECT_ZIP__ "${GPUDIRECT_SRC#zip:}" || {
            echo "${0##*/}: can't read its Python helpers from ${GPUDIRECT_SRC#zip:}. Download the" \
                 "script, then run it from the file (bash FILE), rather than piping it into bash" >&2
            exit 2
        }
    elif [[ -n $GPUDIRECT_SRC && ! -f $GPUDIRECT_SRC/gpudirect/__init__.py ]]; then
        echo "${0##*/}: its Python helpers aren't in $GPUDIRECT_SRC/gpudirect. Run it from the" \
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
# An option's value: "shift 2" with nothing left would leave $1 as it is and loop forever
need_arg() { [[ $# -ge 2 ]] || { echo "${0##*/}: $1 needs a value" >&2; exit 2; }; }

# Everything above only defines functions and defaults; everything below runs. Sourcing the script
# (as tests/ do) stops here.
[[ ${BASH_SOURCE[0]:-$0} == "$0" ]] || return 0

while [[ $# -gt 0 ]]; do
    case $1 in
        -D) need_arg "$@"; DIR=$2; shift 2 ;;
        -g) need_arg "$@"; GPU=$2; shift 2 ;;
        -s) need_arg "$@"; SIZE=$2; shift 2 ;;
        -t) need_arg "$@"; THREADS=$2; shift 2 ;;
        -i) need_arg "$@"; IOS=$2; shift 2 ;;
        --strict) STRICT=1; shift ;;
        *) sed -n '2,8p' "$0"; exit 2 ;;
    esac
done
[[ -d $DIR ]] || { sed -n '2,8p' "$0"; exit 2; }
GDSIO=$(command -v gdsio || echo "$CUDA_HOME/gds/tools/gdsio")
[[ -x $GDSIO ]] || { echo "gdsio not found" >&2; exit 1; }

if [[ $STRICT -eq 1 ]]; then
    src=${CUFILE_ENV_PATH_JSON:-/etc/cufile.json}
    tmp=$(mktemp --suffix=.json)
    # comment-aware parse, force allow_compat_mode=false
    gpy_check
    gpy gpudirect.cufile strict "$src" "$tmp" "${TMPDIR:-/tmp}" || exit 1
    export CUFILE_ENV_PATH_JSON=$tmp
fi

work="$DIR/.gds-bench-$$"
mkdir -p "$work" || exit 1
trap 'rm -rf "$work" ${tmp:+"$tmp"}' EXIT
csv="gds-bench-$(hostname -s)-$(date +%Y%m%d-%H%M%S).csv"
echo "op,xfer,threads,io_size,GiB_per_s,avg_lat_us" | tee "$csv"

for t in $THREADS; do
    for io in $IOS; do
        for op in write read; do
            I=1; [[ $op == read ]] && I=0
            for x in 0 2; do
                xf=GDS; [[ $x == 2 ]] && xf=CPU_GPU
                out=$("$GDSIO" -D "$work" -d "$GPU" -w "$t" -s "$SIZE" -i "$io" -x "$x" -I "$I" 2>&1)
                tp=$(grep -oE 'Throughput: [0-9.]+' <<<"$out" | awk '{print $2}')
                lat=$(grep -oE 'Avg_Latency: [0-9.]+' <<<"$out" | awk '{print $2}')
                echo "$op,$xf,$t,$io,${tp:-ERR},${lat:-}" | tee -a "$csv"
            done
        done
    done
done
echo "Saved $csv" >&2
