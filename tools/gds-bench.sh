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
PROG=gds-bench.sh   # (for messages: piped into bash, $0 is "bash")
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}")")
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
# An option's value: "shift 2" with nothing left would leave $1 as it is and loop forever
need_arg() { [[ $# -ge 2 ]] || { echo "$PROG: $1 needs a value" >&2; exit 2; }; }
# The usage: this script's header comment (piped into bash, there's no file to read it from)
usage() {
    if [[ -n ${BASH_SOURCE[0]:-} && $0 == *gds-bench* && -r $0 ]]; then sed -n '2,8p' "$0"
    else echo "usage: gds-bench.sh -D /mnt/weka/gds-test [-g 0] [-s 2G] [-t THREADS] [-i SIZES] [--strict]  (see https://github.com/jovial/gpu-direct-tests/blob/master/tools/gds-bench.sh)"; fi
}

# The script's flow: argument parsing, preflight, the work (called from the last line)
main() {

while [[ $# -gt 0 ]]; do
    case $1 in
        -D) need_arg "$@"; DIR=$2; shift 2 ;;
        -g) need_arg "$@"; GPU=$2; shift 2 ;;
        -s) need_arg "$@"; SIZE=$2; shift 2 ;;
        -t) need_arg "$@"; THREADS=$2; shift 2 ;;
        -i) need_arg "$@"; IOS=$2; shift 2 ;;
        --strict) STRICT=1; shift ;;
        *) usage; exit 2 ;;
    esac
done
[[ -d $DIR ]] || { usage; exit 2; }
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
}

# Sourced (as tests/ do): definitions only. Run: main, called from the last line, so that when the
# script is piped into bash the whole of it has been read before anything runs (nothing that reads
# stdin can then swallow the rest of the script)
[[ ${BASH_SOURCE[0]:-$0} == "$0" ]] || return 0
main "$@"
