#!/usr/bin/env bash
#
# gdr-vm-test.sh - GPUDirect RDMA test between two VMs (also works between two
# bare-metal nodes), driven from one of them over ssh.
#
# In a VM the GPU and NIC (PF or SR-IOV VF) are passed through and peer-to-peer
# DMA between them has to cross the host's IOMMU / root complex. That can fail
# silently: RDMA writes into GPU memory get dropped while perftest still reports
# bandwidth. So this script checks the data, not just the speed:
#
#   1. Preflight on both VMs: GPU, RDMA device/port/GID, nvidia_peermem / DMA-BUF,
#      guest vIOMMU, ATS, BAR1 size (VM MMIO window), SR-IOV VF, memlock.
#   2. Data integrity (tools/gdr-verify.c, built on both VMs): RDMA WRITE and
#      READ between host/GPU memory on each side, every byte checked.
#   3. Bandwidth (perftest built with CUDA): host<->host baseline vs GPU<->GPU.
#   4. New kernel messages on both VMs (Xid, mlx5 errors, IOMMU faults).
#   5. Verdict: exit 0 if GPUDirect RDMA works (data intact), 1 otherwise.
#
# Usage (on VM A, as a user with passwordless sudo on both VMs, or as root):
#   tools/gdr-vm-test.sh --peer vm-b [options]
#
# Needs on both VMs: NVIDIA driver, CUDA (cuda.h), libibverbs-dev, gcc, and for
# step 3 perftest with CUDA. ../install-deps.sh installs all of them.
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG

set -o pipefail
export LC_ALL=C

PROG=${0##*/}
SELF=$(readlink -f "$0")
SELF_DIR=$(dirname "$SELF")

PEER="" PEER_ADDR=""
DEV="" PEER_DEV="" GPU=0 PEER_GPU=0 GID="" PEER_GID=""
MODE=auto
VSIZE=64 ITERS=3
BW_SIZE=1048576 BW_DUR=5
PORT=18700
DO_VERIFY=1 DO_BW=1
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
LOGDIR=""

usage() {
    cat <<EOF
Usage: $PROG --peer HOST [options]

GPUDirect RDMA test between this VM and HOST (data integrity + bandwidth).

  --peer HOST          ssh destination of the other VM (user@host ok)
  --peer-addr ADDR     Address of the peer for the test's TCP setup connection
                       (default: HOST without user@)
  -d, --dev DEV        Local RDMA device (default: first ACTIVE port)
      --peer-dev DEV   Peer RDMA device (default: first ACTIVE port)
  -g, --gpu N          Local GPU index (default 0)
      --peer-gpu N     Peer GPU index (default 0)
  -x, --gid N          Local GID index (default: RoCE v2 IPv4 GID, auto)
      --peer-gid N     Peer GID index (default: auto)
  --mode M             GPU memory registration: auto (peermem if loaded, else
                       DMA-BUF; per VM), peermem, dmabuf, both (default auto)
  -s MiB               Data-integrity buffer size (default $VSIZE)
  -n N                 Data-integrity iterations (default $ITERS)
  --bw-size BYTES      perftest message size (default $BW_SIZE)
  -D SEC               perftest duration per test (default $BW_DUR)
  -p PORT              First TCP port used (default $PORT; uses up to ~20)
  --no-verify          Skip the data-integrity tests
  --no-bw              Skip the perftest bandwidth tests
  --ssh-opt OPT        Extra ssh option (repeatable), e.g. --ssh-opt -i --ssh-opt key
  --logdir DIR         Log directory (default ./gdr-vm-<local>-<peer>-<time>)
  -h, --help           This help
EOF
}

# ------------------------------------------------------------ preflight ---
# Runs on each VM (locally, or remotely via ssh as root). Prints human-readable
# lines plus "@KV key=value" lines the orchestrator parses.
preflight() {
    local dev=$1 gpu=$2 gid=$3
    local C=$'\e['
    local ok="${C}32m✔${C}0m" no="${C}31m✘${C}0m" wn="${C}33m!${C}0m" in="${C}2mi${C}0m"
    [[ -t 1 ]] || { ok=✔ no=✘ wn=! in=i; }
    kv() { echo "@KV $1=$2"; }
    p() { echo "  $1 $2"; [[ -n ${3:-} ]] && echo "      -> $3"; return 0; }
    kv ok 1

    local virt; virt=$(systemd-detect-virt 2>/dev/null); virt=${virt:-unknown}   # exits 1 when "none"
    if [[ $virt == none ]]; then p "$in" "Bare metal (not a VM)"; else p "$in" "Virtualised: $virt"; fi

    # --- GPU
    local gbus="" gname=""
    local line=""
    command -v nvidia-smi >/dev/null && line=$(nvidia-smi -i "$gpu" --query-gpu=name,pci.bus_id --format=csv,noheader 2>/dev/null)
    if [[ $line == *,* ]]; then
        gname=${line%,*} gbus=${line##*, }
        gbus=${gbus,,}; gbus=${gbus: -12}
        p "$ok" "GPU$gpu: $gname ($gbus)"
        kv gpu_bdf "$gbus"
    else
        p "$no" "GPU$gpu not visible to nvidia-smi" "Is the GPU passed through and the driver loaded?"
        kv ok 0
    fi
    local open=0
    grep -q 'Open Kernel' /proc/driver/nvidia/version 2>/dev/null && open=1
    if [[ -n $gbus ]]; then
        local bar1
        bar1=$(nvidia-smi -i "$gpu" -q -d MEMORY 2>/dev/null | awk '/BAR1 Memory Usage/{f=1} f&&/Total/{print $3; exit}')
        if [[ -z $bar1 ]]; then
            p "$wn" "Could not read BAR1 size"
        elif ((bar1 < 1024)); then
            p "$wn" "BAR1 is only ${bar1} MiB" "GPUDirect RDMA maps GPU memory through BAR1. Its size comes from the GPU/host: enable Above 4G decoding / Resizable BAR in the host BIOS and check the card is in compute (not display) mode. See docs/vm-gdr.md"
        else
            p "$ok" "BAR1 ${bar1} MiB"
        fi
    fi

    # --- peer-memory mechanisms
    local peermem=0 dmabuf=0
    [[ -d /sys/module/nvidia_peermem ]] && peermem=1
    local kmaj kmin; IFS=. read -r kmaj kmin _ <<<"$(uname -r)"
    [[ $open -eq 1 ]] && (( kmaj > 5 || (kmaj == 5 && kmin >= 12) )) && dmabuf=1
    if [[ $peermem -eq 1 ]]; then p "$ok" "nvidia_peermem loaded"; else p "$in" "nvidia_peermem not loaded (needs DOCA/MLNX-OFED in the guest)"; fi
    if [[ $dmabuf -eq 1 ]]; then p "$ok" "DMA-BUF possible (open GPU modules, kernel $(uname -r))"; else p "$in" "DMA-BUF not available (needs open GPU modules and kernel >= 5.12)"; fi
    if [[ $peermem -eq 0 && $dmabuf -eq 0 ]]; then
        p "$no" "No way to register GPU memory with the NIC" "modprobe nvidia_peermem (with OFED) or use the open GPU kernel modules"
        kv ok 0
    fi
    kv peermem $peermem; kv dmabuf $dmabuf

    # --- RDMA device / port / GID
    local d st
    if [[ -z $dev ]]; then
        for d in /sys/class/infiniband/*; do
            st=$(cat "$d/ports/1/state" 2>/dev/null)
            [[ $st == *ACTIVE* ]] && { dev=${d##*/}; break; }
        done
    fi
    if [[ -z $dev || ! -d /sys/class/infiniband/$dev ]]; then
        p "$no" "No ACTIVE RDMA device${dev:+ ($dev not found)}" "Is the NIC / VF passed through, with DOCA-OFED or rdma-core in the guest?"
        kv ok 0
        return
    fi
    local port=/sys/class/infiniband/$dev/ports/1 ll nbdf
    st=$(cat "$port/state" 2>/dev/null); ll=$(cat "$port/link_layer" 2>/dev/null)
    nbdf=$(basename "$(readlink -f "/sys/class/infiniband/$dev/device")")
    if [[ $st == *ACTIVE* ]]; then p "$ok" "RDMA $dev port 1 ACTIVE, $ll ($nbdf)"; else p "$no" "RDMA $dev port 1 is ${st:-unknown}"; kv ok 0; fi
    kv dev "$dev"; kv nic_bdf "$nbdf"
    if [[ $ll == Ethernet ]]; then
        if [[ -z $gid ]]; then
            local t i g
            for t in "$port"/gid_attrs/types/*; do
                i=${t##*/}
                [[ $(cat "$t" 2>/dev/null) == "RoCE v2" ]] || continue
                g=$(cat "$port/gids/$i" 2>/dev/null)
                [[ $g == 0000:0000:0000:0000:0000:ffff:* ]] && { gid=$i; break; }
            done
        fi
        if [[ -n $gid ]]; then
            p "$ok" "RoCE v2 GID index $gid ($(cat "$port/gids/$gid" 2>/dev/null))"
        else
            p "$no" "RoCE: no RoCE v2 IPv4 GID on $dev" "Give the VF's netdev an IPv4 address on the RDMA network, or pass --gid / --peer-gid"
            kv ok 0
        fi
    fi
    kv gid "$gid"
    if command -v lspci >/dev/null && lspci -s "$nbdf" 2>/dev/null | grep -q 'Virtual Function'; then
        p "$in" "$dev is an SR-IOV Virtual Function"
    fi

    # --- guest IOMMU and ATS for GPU and NIC
    local b label t
    for label in GPU NIC; do
        [[ $label == GPU ]] && b=$gbus || b=$nbdf
        [[ -n $b ]] || continue
        if [[ -e /sys/bus/pci/devices/$b/iommu_group ]]; then
            t=$(cat "/sys/bus/pci/devices/$b/iommu_group/type" 2>/dev/null || echo unknown)
            if [[ $t == DMA* ]]; then
                p "$wn" "Guest vIOMMU translating DMA for the $label ($t)" "Peer-to-peer then needs two levels of translation; remove the vIOMMU from the VM or boot the guest with iommu=pt"
            else
                p "$ok" "Guest IOMMU for the $label: $t"
            fi
        else
            p "$ok" "No guest IOMMU for the $label"
        fi
        if [[ $EUID -eq 0 ]] && command -v lspci >/dev/null; then
            local ats
            ats=$(lspci -vvv -s "$b" 2>/dev/null | grep -m1 'ATSCtl')
            if [[ -z $ats ]]; then
                p "$in" "$label: no ATS capability visible in the guest"
            elif [[ $ats == *Enable+* ]]; then
                p "$ok" "$label: ATS enabled"
            else
                p "$in" "$label: ATS present but disabled"
            fi
        fi
    done
    [[ $EUID -eq 0 ]] || p "$in" "Not root: ATS not checked"

    # --- memlock
    local ml; ml=$(ulimit -l)
    if [[ $ml == unlimited ]]; then
        p "$ok" "memlock: unlimited"
    elif [[ $EUID -eq 0 ]]; then
        p "$in" "memlock is ${ml} KiB (fine for these root tests; set memlock unlimited for non-root RDMA/CUDA apps)"
    else
        p "$wn" "memlock is ${ml} KiB" "Raise it (memlock unlimited) or registration of large buffers fails"
    fi

    # --- tools
    local pt=0 cc=0 cuh=""
    for cuh in "${CUDA_HOME:-/usr/local/cuda}/include/cuda.h" /usr/local/cuda/targets/x86_64-linux/include/cuda.h /usr/include/cuda.h; do
        [[ -f $cuh ]] && break
        cuh=""
    done
    if command -v gcc >/dev/null && [[ -f /usr/include/infiniband/verbs.h && -n $cuh ]]; then cc=1; kv cuda_inc "$(dirname "$cuh")"; fi
    [[ $cc -eq 1 ]] || p "$wn" "Can't build gdr-verify (needs gcc, libibverbs-dev, cuda.h)" "Run install-deps.sh"
    local h=""
    command -v ib_write_bw >/dev/null && h=$(ib_write_bw --help 2>&1)   # perftest exits 1 on --help
    if grep -q -- --use_cuda <<<"$h"; then pt=1; else p "$wn" "perftest with CUDA not found" "Run install-deps.sh (builds it)"; fi
    kv can_build $cc; kv perftest $pt
    kv dmesg_lines "$(dmesg 2>/dev/null | wc -l)"
}

# New kernel messages worth flagging since line N
dmesg_since() {
    dmesg 2>/dev/null | tail -n +"$(($1 + 1))" |
        grep -Ei 'xid|nvrm.*(error|fail)|mlx5.*(err|syndrome|cqe|fatal)|dmar|amd-vi|iommu.*fault|page fault|peermem|nvidia-fs' | tail -20
}

build_verify() {  # build_verify SRC CUDA_INC OUT
    local inc=$2 lib
    for lib in "$inc/../lib64/stubs" "$inc/../lib/stubs"; do [[ -d $lib ]] && break; done
    gcc -O2 -o "$3" "$1" -I"$inc" -L"$lib" -lcuda -libverbs
}

# Internal entry points used over ssh
case ${1:-} in
    --preflight) shift; preflight "$@"; exit 0 ;;
    --dmesg-since) shift; dmesg_since "$1"; exit 0 ;;
    --build) shift; build_verify "$@"; exit $? ;;
esac

# ------------------------------------------------------------ arguments ---
# An option's value: "shift 2" with nothing left would leave $1 as it is and loop forever
need_arg() { [[ $# -ge 2 ]] || { echo "${0##*/}: $1 needs a value" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
    case $1 in
        --peer)      need_arg "$@"; PEER=$2; shift 2 ;;
        --peer-addr) need_arg "$@"; PEER_ADDR=$2; shift 2 ;;
        -d|--dev)    need_arg "$@"; DEV=$2; shift 2 ;;
        --peer-dev)  need_arg "$@"; PEER_DEV=$2; shift 2 ;;
        -g|--gpu)    need_arg "$@"; GPU=$2; shift 2 ;;
        --peer-gpu)  need_arg "$@"; PEER_GPU=$2; shift 2 ;;
        -x|--gid)    need_arg "$@"; GID=$2; shift 2 ;;
        --peer-gid)  need_arg "$@"; PEER_GID=$2; shift 2 ;;
        --mode)      need_arg "$@"; MODE=$2; shift 2 ;;
        -s)          need_arg "$@"; VSIZE=$2; shift 2 ;;
        -n)          need_arg "$@"; ITERS=$2; shift 2 ;;
        --bw-size)   need_arg "$@"; BW_SIZE=$2; shift 2 ;;
        -D)          need_arg "$@"; BW_DUR=$2; shift 2 ;;
        -p)          need_arg "$@"; PORT=$2; shift 2 ;;
        --no-verify) DO_VERIFY=0; shift ;;
        --no-bw)     DO_BW=0; shift ;;
        --ssh-opt)   need_arg "$@"; SSH_OPTS+=("$2"); shift 2 ;;
        --logdir)    need_arg "$@"; LOGDIR=$2; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "$PROG: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[[ -n $PEER ]] || { usage >&2; exit 2; }
[[ $MODE =~ ^(auto|peermem|dmabuf|both)$ ]] || { echo "$PROG: bad --mode $MODE" >&2; exit 2; }
[[ -z $PEER_ADDR ]] && PEER_ADDR=${PEER#*@}
[[ -f $SELF_DIR/gdr-verify.c ]] || { echo "$PROG: $SELF_DIR/gdr-verify.c missing" >&2; exit 2; }

if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
section() { printf '\n%s== %s ==%s\n' "$B" "$1" "$N"; }
pass() { printf '  %s✔%s %s\n' "$G" "$N" "$1"; }
fail() { printf '  %s✘%s %s\n' "$R" "$N" "$1"; FAILS=$((FAILS + 1)); }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$1"; }
die()  { printf '%s✘ %s%s\n' "$R" "$1" "$N" >&2; exit 1; }
FAILS=0

LHOST=$(hostname -s)
[[ -z $LOGDIR ]] && LOGDIR="./gdr-vm-$LHOST-${PEER_ADDR}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGDIR" || die "Cannot create $LOGDIR"
LOGDIR=$(cd "$LOGDIR" && pwd)

# ------------------------------------------------------- local / remote ---
LSUDO=()
if [[ $EUID -ne 0 ]]; then
    sudo -n true 2>/dev/null || die "Run as root, or as a user with passwordless sudo"
    LSUDO=(sudo -n)
fi
# Remote commands are built with q() quoting on purpose
# shellcheck disable=SC2029
rsh() { ssh "${SSH_OPTS[@]}" "$PEER" "$@"; }
rsh true 2>/dev/null || die "Cannot ssh to $PEER non-interactively (set up keys; --ssh-opt for extra options)"
RUSER_ROOT=$(rsh 'id -u')
RSUDO=""
if [[ $RUSER_ROOT != 0 ]]; then
    rsh 'sudo -n true' 2>/dev/null || die "Passwordless sudo is needed on $PEER"
    RSUDO="sudo -n"
fi
RDIR=$(rsh 'mktemp -d /tmp/gdr-vm-test.XXXXXX') || die "Cannot create a temp dir on $PEER"
LDIR=""
# shellcheck disable=SC2329  # called via trap
cleanup() {
    local j; mapfile -t j < <(jobs -p); [[ ${#j[@]} -gt 0 ]] && kill "${j[@]}" 2>/dev/null
    # remote test servers run as root under timeout; stop a gdr-verify still waiting, remove the files
    rsh "$RSUDO pkill -f -- '$RDIR/gdr-verify'; rm -rf $RDIR" >/dev/null 2>&1
    [[ -n $LDIR ]] && rm -rf "$LDIR"
}
trap cleanup EXIT
tar -C "$SELF_DIR" -cf - gdr-vm-test.sh gdr-verify.c | rsh "tar -C $RDIR -xf -" || die "Cannot copy files to $PEER"
LDIR=$(mktemp -d "${TMPDIR:-/tmp}/gdr-vm-test.XXXXXX")

q() { printf '%q ' "$@"; }

# ------------------------------------------------------------ preflight ---
declare -A LK RK
parse_kv() {  # parse_kv ARRAYNAME < output
    # shellcheck disable=SC2034  # nameref, assigned below
    local -n arr=$1
    local line
    while IFS= read -r line; do
        # shellcheck disable=SC2034  # arr is a nameref
        if [[ $line == '@KV '* ]]; then line=${line#@KV }; arr[${line%%=*}]=${line#*=}; else echo "$line"; fi
    done
}
section "Preflight: $LHOST (local)"
parse_kv LK < <("${LSUDO[@]}" bash "$SELF" --preflight "$DEV" "$GPU" "$GID")
section "Preflight: $PEER"
parse_kv RK < <(rsh "$RSUDO bash $RDIR/gdr-vm-test.sh --preflight $(q "$PEER_DEV" "$PEER_GPU" "$PEER_GID")")
[[ ${LK[ok]:-0} == 1 ]] || fail "Local preflight failed"
[[ ${RK[ok]:-0} == 1 ]] || fail "Peer preflight failed"
[[ $FAILS -eq 0 ]] || { echo; echo "${R}Fix the preflight failures above first.${N}"; exit 1; }
DEV=${LK[dev]} PEER_DEV=${RK[dev]} GID=${LK[gid]} PEER_GID=${RK[gid]}

# GPU registration modes to test, per side: "local_mode:peer_mode"
pick() { local -n a=$1; if [[ ${a[peermem]} == 1 ]]; then echo peermem; else echo dmabuf; fi; }
MODES=()
case $MODE in
    auto) MODES=("$(pick LK):$(pick RK)") ;;
    peermem|dmabuf) MODES=("$MODE:$MODE") ;;
    both) MODES=(peermem:peermem dmabuf:dmabuf) ;;
esac
mode_ok() {  # mode_ok ARRAY MODE
    local -n a=$1
    [[ ${a[$2]} == 1 ]]
}

lx=(); [[ -n $GID ]] && lx=(-x "$GID")
rx=(); [[ -n $PEER_GID ]] && rx=(-x "$PEER_GID")
port=$PORT

# ------------------------------------------------- 2. data integrity ---
declare -A VERIFY=()
if [[ $DO_VERIFY -eq 1 ]]; then
    section "Data integrity (RDMA WRITE + READ, every byte checked, ${ITERS} x ${VSIZE} MiB)"
    if [[ ${LK[can_build]} != 1 || ${RK[can_build]} != 1 ]]; then
        fail "gdr-verify can't be built on $([[ ${LK[can_build]} != 1 ]] && echo "$LHOST ")$([[ ${RK[can_build]} != 1 ]] && echo "$PEER")"
    else
        build_verify "$SELF_DIR/gdr-verify.c" "${LK[cuda_inc]}" "$LDIR/gdr-verify" >"$LOGDIR/build-local.log" 2>&1 \
            || die "Local build failed: $LOGDIR/build-local.log"
        rsh "bash $RDIR/gdr-vm-test.sh --build $RDIR/gdr-verify.c $(q "${RK[cuda_inc]}") $RDIR/gdr-verify" >"$LOGDIR/build-peer.log" 2>&1 \
            || die "Peer build failed: $LOGDIR/build-peer.log"

        run_verify() {  # run_verify NAME LMEM LMODE RMEM RMODE
            local name=$1 lmem=$2 lmode=$3 rmem=$4 rmode=$5 la=() ra=() log=$LOGDIR/verify-$1
            [[ $lmem == gpu && $lmode == dmabuf ]] && la=(--dmabuf)
            [[ $rmem == gpu && $rmode == dmabuf ]] && ra=(--dmabuf)
            rsh "cd $RDIR && $RSUDO timeout $((ITERS * 60 + 120)) ./gdr-verify $(q -d "$PEER_DEV" "${rx[@]}" -m "$rmem" -g "$PEER_GPU" "${ra[@]}" -s "$VSIZE" -n "$ITERS" -p "$port")" \
                >"$log.server" 2>&1 &
            local spid=$!
            "${LSUDO[@]}" "$LDIR/gdr-verify" -d "$DEV" "${lx[@]}" -m "$lmem" -g "$GPU" "${la[@]}" -s "$VSIZE" -n "$ITERS" -p "$port" "$PEER_ADDR" \
                >"$log.client" 2>&1
            local crc=$?
            if [[ $crc -ne 0 ]]; then   # server may still be waiting for us: stop it rather than block
                sleep 2; kill "$spid" 2>/dev/null
                rsh "$RSUDO pkill -f -- '$RDIR/gdr-verify'" >/dev/null 2>&1
            fi
            wait "$spid"; local src=$?
            port=$((port + 1))
            local res; res=$(grep -h "^RESULT" "$log.client" | tail -1)
            local label
            label="$LHOST:$lmem$([[ $lmem == gpu ]] && echo "/$lmode") <-> $PEER:$rmem$([[ $rmem == gpu ]] && echo "/$rmode")"
            if [[ $crc -eq 0 && $src -eq 0 && $res == *write=OK*read=OK* ]]; then
                local wb rb; wb=$(grep -oE 'write_GBps=[0-9.]+' <<<"$res" | cut -d= -f2); rb=$(grep -oE 'read_GBps=[0-9.]+' <<<"$res" | cut -d= -f2)
                pass "$(printf '%-44s' "$label") write+read data OK  (~${wb} / ${rb} GB/s)"
                VERIFY[$name]=OK
            else
                fail "$(printf '%-44s' "$label") ${res:-no result}"
                grep -hE 'ERROR|wrong|late' "$log.client" "$log.server" | head -4 | sed 's/^/      /'
                VERIFY[$name]=FAIL
            fi
        }

        run_verify host-host host - host -
        for m in "${MODES[@]}"; do
            lm=${m%%:*} pm=${m##*:}
            if ! mode_ok LK "$lm" || ! mode_ok RK "$pm"; then warn "Skipping $lm/$pm GPU tests: not available on both VMs"; continue; fi
            run_verify "gpu-gpu-$m"  gpu "$lm" gpu "$pm"
            run_verify "host-gpu-$m" host - gpu "$pm"
            run_verify "gpu-host-$m" gpu "$lm" host -
        done
        if [[ ${VERIFY[host-host]} == FAIL ]]; then
            warn "Host-memory RDMA itself fails: fix plain RDMA between the VMs first (GIDs/IPs, fabric, VF trust/ports)"
        fi
    fi
fi

# -------------------------------------------------------- 3. bandwidth ---
declare -A BW=()
if [[ $DO_BW -eq 1 ]]; then
    section "Bandwidth (perftest, ${BW_SIZE}-byte messages, ${BW_DUR}s each)"
    if [[ ${LK[perftest]} != 1 || ${RK[perftest]} != 1 ]]; then
        fail "perftest with CUDA missing on $([[ ${LK[perftest]} != 1 ]] && echo "$LHOST ")$([[ ${RK[perftest]} != 1 ]] && echo "$PEER")"
    else
        run_bw() {  # run_bw NAME BIN LMEM LMODE RMEM RMODE
            local name=$1 bin=$2 la=() ra=() out
            [[ $3 == gpu ]] && { la=(--use_cuda="$GPU"); [[ $4 == dmabuf ]] && la+=(--use_cuda_dmabuf); }
            [[ $5 == gpu ]] && { ra=(--use_cuda="$PEER_GPU"); [[ $6 == dmabuf ]] && ra+=(--use_cuda_dmabuf); }
            local common=(-s "$BW_SIZE" -D "$BW_DUR" --report_gbits -F -p "$port")
            rsh "$RSUDO timeout $((BW_DUR + 90)) env CUDA_DEVICE_ORDER=PCI_BUS_ID $bin $(q -d "$PEER_DEV" "${rx[@]}" "${common[@]}" "${ra[@]}")" >"$LOGDIR/bw-$name.server" 2>&1 &
            local spid=$!
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                sleep 1
                out=$("${LSUDO[@]}" env CUDA_DEVICE_ORDER=PCI_BUS_ID "$bin" -d "$DEV" "${lx[@]}" "${common[@]}" "${la[@]}" "$PEER_ADDR" 2>&1)
                grep -qiE "couldn't connect|unable to open file descriptor" <<<"$out" || break
            done
            echo "$out" >"$LOGDIR/bw-$name.client"
            grep -qE "^ *$BW_SIZE " <<<"$out" || kill "$spid" 2>/dev/null   # client failed: don't wait for the server
            wait "$spid"
            port=$((port + 1))
            local bw; bw=$(awk -v s="$BW_SIZE" '$1==s {print $4}' <<<"$out" | tail -1)
            local label; label=$(printf '%-34s' "$bin $3$([[ $3 == gpu ]] && echo "/$4") -> $5$([[ $5 == gpu ]] && echo "/$6")")
            if [[ -n $bw ]]; then
                pass "$label $(printf '%8s' "$bw") Gb/s"
                BW[$name]=$bw
            else
                fail "$label FAILED (see $LOGDIR/bw-$name.*)"
                tail -2 <<<"$out" | sed 's/^/      /'
            fi
        }
        run_bw write-host ib_write_bw host - host -
        for m in "${MODES[@]}"; do
            lm=${m%%:*} pm=${m##*:}
            if ! mode_ok LK "$lm" || ! mode_ok RK "$pm"; then continue; fi
            run_bw "write-gpu-$m" ib_write_bw gpu "$lm" gpu "$pm"
            run_bw "read-gpu-$m"  ib_read_bw  gpu "$lm" gpu "$pm"
        done
    fi
fi

# --------------------------------------------------- 4. kernel messages ---
section "Kernel messages during the test"
lmsg=$("${LSUDO[@]}" bash "$SELF" --dmesg-since "${LK[dmesg_lines]}")
rmsg=$(rsh "$RSUDO bash $RDIR/gdr-vm-test.sh --dmesg-since $(q "${RK[dmesg_lines]}")")
if [[ -z $lmsg && -z $rmsg ]]; then
    pass "Nothing suspicious in dmesg on either VM (check the hypervisor's dmesg for IOMMU/DMAR faults too)"
else
    [[ -n $lmsg ]] && { warn "$LHOST dmesg:"; printf '      %s\n' "$lmsg"; echo "$lmsg" >"$LOGDIR/dmesg-local.log"; }
    [[ -n $rmsg ]] && { warn "$PEER dmesg:"; printf '      %s\n' "$rmsg"; echo "$rmsg" >"$LOGDIR/dmesg-peer.log"; }
fi

# ------------------------------------------------------------ verdict ---
section "Verdict"
gpu_ok=0 gpu_bad=0
for k in "${!VERIFY[@]}"; do
    [[ $k == host-host ]] && continue
    [[ ${VERIFY[$k]} == OK ]] && gpu_ok=$((gpu_ok + 1)) || gpu_bad=$((gpu_bad + 1))
done
for m in "${MODES[@]}"; do
    h=${BW[write-host]:-} g=${BW[write-gpu-$m]:-}
    if [[ -n $h && -n $g ]]; then
        pct=$(awk -v g="$g" -v h="$h" 'BEGIN{printf "%d", (h > 0 ? 100 * g / h : 0)}')
        if ((pct >= 80)); then
            pass "GPU<->GPU write bandwidth ($m) is ${pct}% of host<->host"
        else
            warn "GPU<->GPU write bandwidth ($m) is only ${pct}% of host<->host: P2P goes through the host root complex/IOMMU (no ATS, ACS redirect, or GPU and NIC on different host sockets). See docs/vm-gdr.md"
        fi
    fi
done
if [[ $DO_VERIFY -eq 0 ]]; then
    warn "Data integrity not tested (--no-verify): bandwidth alone doesn't prove the data arrived"
fi
if [[ $gpu_bad -gt 0 || $FAILS -gt 0 ]]; then
    printf '  %s✘ GPUDirect RDMA between %s and %s: NOT WORKING%s (%d failure(s); logs in %s)\n' "$R" "$LHOST" "$PEER" "$N" "$((FAILS))" "$LOGDIR"
    exit 1
elif [[ $gpu_ok -gt 0 || ( $DO_VERIFY -eq 0 && ${#BW[@]} -gt 1 ) ]]; then
    printf '  %s✔ GPUDirect RDMA between %s and %s: WORKING%s (logs in %s)\n' "$G" "$LHOST" "$PEER" "$N" "$LOGDIR"
    exit 0
else
    printf '  %s! GPUDirect RDMA between %s and %s: NOT TESTED%s (logs in %s)\n' "$Y" "$LHOST" "$PEER" "$N" "$LOGDIR"
    exit 1
fi
