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
while [[ $# -gt 0 ]]; do
    case $1 in
        -D) DIR=$2; shift 2 ;;
        -g) GPU=$2; shift 2 ;;
        -s) SIZE=$2; shift 2 ;;
        -t) THREADS=$2; shift 2 ;;
        -i) IOS=$2; shift 2 ;;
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
    python3 "$(dirname "$0")/cufile-tool.py" strict "$src" "$tmp" "${TMPDIR:-/tmp}" || exit 1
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
