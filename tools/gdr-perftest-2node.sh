#!/usr/bin/env bash
#
# gdr-perftest-2node.sh - GPUDirect RDMA bandwidth between two nodes with perftest.
#
# Runs ib_write_bw / ib_read_bw two ways so you can compare:
#   host -> host     (baseline: what the wire can do)
#   gpu  -> gpu      (GPUDirect RDMA, peermem or dmabuf)
#
# Usage:
#   node A:  ./gdr-perftest-2node.sh server -d mlx5_0 -g 0
#   node B:  ./gdr-perftest-2node.sh client <nodeA-ip> -d mlx5_0 -g 0
# Start the server first; it serves every test the client runs, in order.
#
# Options: -d DEV (RDMA device), -g GPU (index), -x GID_INDEX (RoCE),
#          --dmabuf (use --use_cuda_dmabuf instead of nvidia_peermem),
#          -s BYTES (message size, default 1048576), -p PORT (TCP base port, default 18600)
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG
set -o pipefail

ROLE=${1:-}; shift || true
SERVER=""
if [[ $ROLE == client ]]; then SERVER=${1:-}; shift || true; fi
DEV=mlx5_0 GPU=0 GID="" DMABUF=0 SIZE=1048576 PORT=18600

# An option's value: "shift 2" with nothing left would leave $1 as it is and loop forever
need_arg() { [[ $# -ge 2 ]] || { echo "${0##*/}: $1 needs a value" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
    case $1 in
        -d) need_arg "$@"; DEV=$2; shift 2 ;;
        -g) need_arg "$@"; GPU=$2; shift 2 ;;
        -x) need_arg "$@"; GID=$2; shift 2 ;;
        -s) need_arg "$@"; SIZE=$2; shift 2 ;;
        -p) need_arg "$@"; PORT=$2; shift 2 ;;
        --dmabuf) DMABUF=1; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
if [[ $ROLE != server && $ROLE != client ]] || [[ $ROLE == client && -z $SERVER ]]; then
    sed -n '2,20p' "$0"; exit 2
fi
command -v ib_write_bw >/dev/null || { echo "perftest not installed" >&2; exit 1; }
help=$(ib_write_bw --help 2>&1)   # perftest exits 1 on --help, so don't pipe it under pipefail
grep -q -- --use_cuda <<<"$help" || { echo "perftest built without CUDA (see docs/blockers.md#perftest)" >&2; exit 1; }
export CUDA_DEVICE_ORDER=PCI_BUS_ID   # -g N = nvidia-smi index

common=(-d "$DEV" -s "$SIZE" -D 10 --report_gbits -F)
[[ -n $GID ]] && common+=(-x "$GID")
cuda=(--use_cuda="$GPU")
[[ $DMABUF -eq 1 ]] && cuda+=(--use_cuda_dmabuf)

# name | binary | extra args
TESTS=(
    "write host->host|ib_write_bw|"
    "write gpu->gpu|ib_write_bw|cuda"
    "read  host->host|ib_read_bw|"
    "read  gpu->gpu|ib_read_bw|cuda"
)

i=0
for t in "${TESTS[@]}"; do
    IFS='|' read -r name bin mem <<<"$t"
    args=("${common[@]}" -p $((PORT + i)))
    [[ $mem == cuda ]] && args+=("${cuda[@]}")
    if [[ $ROLE == server ]]; then
        echo "== [$name] waiting for client on port $((PORT + i))"
        "$bin" "${args[@]}" >/dev/null 2>&1 || echo "   server side failed"
    else
        sleep 2
        out=$("$bin" "${args[@]}" "$SERVER" 2>&1)
        bw=$(awk -v s="$SIZE" '$1==s {print $4}' <<<"$out" | tail -1)
        if [[ -n $bw ]]; then
            printf '  ✔ %-18s %8s Gb/s\n' "$name" "$bw"
        else
            printf '  ✘ %-18s FAILED\n' "$name"
            tail -3 <<<"$out" | sed 's/^/      /'
        fi
    fi
    i=$((i + 1))
done
[[ $ROLE == client ]] && echo "GPU numbers close to host numbers = GPUDirect RDMA running at line rate."
