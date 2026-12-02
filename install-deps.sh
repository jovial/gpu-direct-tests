#!/usr/bin/env bash
#
# install-deps.sh - install / build what gdcheck.sh and tools/ need on an
# Ubuntu 24.04 GPU node. It checks what is already there, prints a plan of only
# the changes that are needed, and asks before applying them.
#
# Install order matters for GPUDirect:
#   1. base tools, kernel headers, DKMS
#   2. DOCA-OFED                (peer-memory API for nvidia_peermem / nvidia-fs PeerDirect)
#   3. NVIDIA driver, open kernel modules, DKMS build   (after OFED)
#   4. CUDA toolkit + GDS       (libcufile, gdsio, gdscheck, nvidia-fs-dkms)  (after driver)
#   5. NCCL (libnccl-dev)
#   6. perftest built with CUDA  -> /usr/local/bin/ib_write_bw (--use_cuda, --use_cuda_dmabuf)
#   7. nccl-tests                -> /usr/local/bin/all_reduce_perf
#   8. host config: modules-load.d, memlock, nvidia-persistenced, optional iommu=pt
#
# The Weka client isn't installed here: mounting from the backends installs it
# (see docs/weka-gds-setup.md section 3).
#
# Every change an apply makes is recorded in /var/lib/gpu-direct-tests/install-state
# (packages added/upgraded/removed, holds, files written with backups of originals,
# services enabled), and --uninstall undoes exactly those, after showing a plan.
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG

set -euo pipefail
shopt -s extglob   # @(a|b) patterns in [[ ]]
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

PROG=${0##*/}
SELF_DIR=$(cd "$(dirname "$0")" && pwd)

# ---------------------------------------------------------------- defaults ---
DRIVER_BRANCH=580               # 580 = production branch (supports up to CUDA 13.0)
CUDA_VERSION=auto               # auto = the installed toolkit if any, else $CUDA_DEFAULT
CUDA_DEFAULT=13-0
DOCA_REPO=3.6.0                 # dir under linux.mellanox.com/public/repo/doca/ (pinned)
# perftest master after v4.5-0.20 (CUDA 13 support: v4.5-0.20 fails with "too few arguments to cuCtxCreate_v4")
PERFTEST_REF=9ced63795a71849b80c134d79d3238ee3e291b60
NCCL_TESTS_REF=v2.22.0
SRC_DIR=/usr/local/src/gpudirect
DO_OFED=1 DO_DRIVER=1 DO_CUDA=1 DO_NCCL=1 DO_PERFTEST=1 DO_NCCL_TESTS=1 DO_HOSTCFG=1
DO_IOMMU_PT=0
DO_CUFILE=1
CUFILE_ADDRS=""
HOLD=1
FORCE_DKMS=0
ASSUME_YES=0
DRY_RUN=0
UNINSTALL=0
DOCA_REPO_SET=0
REPAIR_FIRST=0
KEEP_OTHER_HEADERS=0
OTHER_HDRS=()
OFED_UTILS_VER="" OFED_BUILT_FOR="" FIX_DOCA_URL="" FIX_DOCA_REL="" FIND_REPORT=()
STATE_DIR=/var/lib/gpu-direct-tests
STATE=$STATE_DIR/install-state
BACKUP_DIR=$STATE_DIR/backup

usage() {
    cat <<EOF
Usage: sudo $PROG [options]

Checks this Ubuntu 24.04 node for the GPUDirect RDMA + GDS dependencies, shows
what it would install or change, and asks for confirmation before doing it.

  -y, --yes             Don't ask for confirmation
  -n, --dry-run         Only show the plan (doesn't need root)
  --uninstall           Undo the changes recorded by earlier runs of this script
                        ($STATE): shows the plan and asks first

Versions:
  --driver-branch N     NVIDIA driver branch if a driver must be installed (default: $DRIVER_BRANCH)
  --cuda X-Y            CUDA toolkit / GDS version, e.g. 12-9, 13-0 (default: the installed
                        toolkit, else $CUDA_DEFAULT). Must be supported by the driver branch.
  --doca-repo NAME      DOCA repo dir, e.g. 3.6.0, latest, latest-3.2-LTS (default: $DOCA_REPO)
                        Check your kernel is in that release's support matrix.
  --perftest-ref REF    perftest git tag/branch (default: $PERFTEST_REF)
  --nccl-tests-ref REF  nccl-tests git tag/branch (default: $NCCL_TESTS_REF)
  --src-dir DIR         Where sources are cloned/built (default: $SRC_DIR)

Steps (all considered by default except --iommu-pt):
  --skip-ofed           Don't install DOCA-OFED (DMA-BUF only; nvidia_peermem won't work)
  --skip-driver         Don't install the NVIDIA driver
  --skip-cuda           Don't install CUDA toolkit / GDS
  --skip-nccl           Don't install libnccl (also skips nccl-tests)
  --skip-perftest       Don't build perftest
  --skip-nccl-tests     Don't build nccl-tests
  --skip-host-config    Don't write modules-load.d / memlock / persistenced config
  --skip-cufile         Don't edit cufile.json (\$CUFILE_ENV_PATH_JSON, default /etc/cufile.json).
                        By default its properties.rdma_dev_addr_list is set to this node's RDMA
                        NIC IPs if it is empty or lists IPs that aren't on an ACTIVE RDMA port,
                        and fs.weka.rdma_write_support is set to true. Comments are kept.
  --cufile-addrs A,B    IPs for rdma_dev_addr_list instead of the detected ones (all IPv4
                        addresses on netdevs of ACTIVE RDMA ports)
  --iommu-pt            Add iommu=pt to the kernel cmdline (/etc/default/grub.d drop-in) + update-grub
  --no-hold             Don't apt-mark hold the driver/OFED/nvidia-fs packages
  --rebuild-dkms        Force a DKMS rebuild of nvidia + nvidia-fs for the running kernel
  --keep-other-headers  When adding OFED's DKMS kernel part to an existing OFED, don't remove
                        the headers of other kernels (by default they are removed so DKMS only
                        builds for the running kernel; a failed build for another kernel
                        leaves the package half-configured)
  -h, --help            This help
EOF
}

ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
    case $1 in
        -y|--yes)           ASSUME_YES=1; shift ;;
        -n|--dry-run)       DRY_RUN=1; shift ;;
        --uninstall)        UNINSTALL=1; shift ;;
        --driver-branch)    DRIVER_BRANCH=$2; shift 2 ;;
        --cuda)             CUDA_VERSION=${2/./-}; shift 2 ;;
        --doca-repo)        DOCA_REPO=$2; DOCA_REPO_SET=1; shift 2 ;;
        --perftest-ref)     PERFTEST_REF=$2; shift 2 ;;
        --nccl-tests-ref)   NCCL_TESTS_REF=$2; shift 2 ;;
        --src-dir)          SRC_DIR=$2; shift 2 ;;
        --skip-ofed)        DO_OFED=0; shift ;;
        --skip-driver)      DO_DRIVER=0; shift ;;
        --skip-cuda)        DO_CUDA=0; shift ;;
        --skip-nccl)        DO_NCCL=0; DO_NCCL_TESTS=0; shift ;;
        --skip-perftest)    DO_PERFTEST=0; shift ;;
        --skip-nccl-tests)  DO_NCCL_TESTS=0; shift ;;
        --skip-host-config) DO_HOSTCFG=0; shift ;;
        --skip-cufile)      DO_CUFILE=0; shift ;;
        --cufile-addrs)     CUFILE_ADDRS=$2; shift 2 ;;
        --iommu-pt)         DO_IOMMU_PT=1; shift ;;
        --no-hold)          HOLD=0; shift ;;
        --rebuild-dkms)     FORCE_DKMS=1; shift ;;
        --keep-other-headers) KEEP_OTHER_HEADERS=1; shift ;;
        -h|--help)          usage; exit 0 ;;
        *) echo "$PROG: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ $DRIVER_BRANCH =~ ^[0-9]+$ ]] || { echo "$PROG: bad --driver-branch: $DRIVER_BRANCH" >&2; exit 2; }
[[ $CUDA_VERSION == auto || $CUDA_VERSION =~ ^[0-9]+-[0-9]+$ ]] \
    || { echo "$PROG: bad --cuda: $CUDA_VERSION (want e.g. 13-0)" >&2; exit 2; }

# ---------------------------------------------------------------- helpers ---
if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
step() { echo; echo "${B}==> $*${N}"; }
info() { echo "    $*"; }
ok()   { echo "    ${G}✔${N} $*"; }
PHASE=detect   # while detecting, warnings are only collected and shown with the plan
warn() { [[ $PHASE == detect ]] || echo "    ${Y}!${N} $*"; WARNINGS+=("$*"); }
pwarn() { WARNINGS+=("$*"); PLATFORM_NOTES+=("$*"); }   # platform issues this script doesn't fix
PLATFORM_NOTES=()
die()  { echo "${R}✘ $*${N}" >&2; exit 1; }
WARNINGS=()
NEED_REBOOT=0
DKMS_REBUILT_NOW=0 PEERMEM_TRIAL_OK=0
REBOOT_WHY=""     # found while planning: a reboot is needed even if nothing is installed

apt_install() { apt-get install -y --no-install-recommends "$@"; }
# curl for the NVIDIA/DOCA downloads. If no proxy is set in the environment (sudo drops it by
# default), use apt's Acquire::https/http::Proxy so it works wherever apt-get works.
APT_PROXY=""
if [[ -z ${https_proxy:-}${HTTPS_PROXY:-} ]] && command -v apt-config >/dev/null; then
    eval "$(apt-config shell APT_PROXY Acquire::https::Proxy 2>/dev/null || true)"
    [[ -z $APT_PROXY ]] && eval "$(apt-config shell APT_PROXY Acquire::http::Proxy 2>/dev/null || true)"
    [[ $APT_PROXY == DIRECT ]] && APT_PROXY=""
fi
dl() { if [[ -n $APT_PROXY ]]; then curl --proxy "$APT_PROXY" "$@"; else curl "$@"; fi; }
# db:Status-Status is "installed" whether or not the package is held (Status would say "hold ok installed")
pkg_installed() { [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]; }
pkg_version() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null; }
installed_matching() {  # glob -> installed package names
    { dpkg-query -W -f='${db:Status-Status} ${Package}\n' "$1" 2>/dev/null || true; } | awk '$1 == "installed" {print $2}'
}
missing_pkgs() { local p; for p in "$@"; do pkg_installed "$p" || echo "$p"; done; }
hold() { [[ $HOLD -eq 1 ]] || return 0; apt-mark hold "$@" >/dev/null 2>&1 && info "apt-mark hold: $*"; return 0; }
perftest_help() { "$1" --help 2>&1 || true; }   # perftest exits 1 on --help: never pipe it under pipefail
perftest_has_cuda() { grep -q -- '--use_cuda' <<<"$(perftest_help "$1")"; }

# ------------------------------------------------------------ state record ---
# What apply changes is appended to $STATE so --uninstall can undo exactly that.
#   RUN <date> <args>             start of an apply
#   PKG_NEW <pkg> <ver>           package that wasn't installed before
#   PKG_CHANGED <pkg> <old> <new> package upgraded/downgraded by the run
#   PKG_REMOVED <pkg> <old>       package the run removed (e.g. replaced by DOCA's)
#   HOLD <pkg>                    apt-mark hold added by the run
#   FILE_NEW <path>               file created; FILE_REPLACED <path>: original saved under $BACKUP_DIR
#   FILE_SUM <path> <sum>         what the run left in the file (later edits by hand are kept)
#   SERVICE_ENABLED <unit>  DIR_NEW <dir>  DKMS_REBUILT <kver>  INITRAMFS_UPDATED <kver>
#   (DKMS_REBUILT without a kernel is from an older version of this script, which could have run
#   on any kernel: --uninstall then rebuilds for every installed kernel that has the modules)
record() { mkdir -p "$STATE_DIR"; printf '%s\n' "$*" >>"$STATE"; }
TOUCHED=()
file_sum() {
    if [[ -L $1 ]]; then echo "link:$(readlink "$1")"
    elif [[ -f $1 ]]; then sha256sum "$1" | cut -c1-64
    else echo missing; fi
}
# Call before creating or overwriting a file: records it as new, or saves the original once.
track_file() {
    local f=$1
    TOUCHED+=("$f")
    if [[ -f $STATE ]] && awk -v f="$f" '($1 == "FILE_NEW" || $1 == "FILE_REPLACED") && $2 == f {x = 1} END {exit !x}' "$STATE"; then
        return 0
    fi
    if [[ -e $f || -L $f ]]; then
        mkdir -p "$BACKUP_DIR$(dirname "$f")"
        cp -a "$f" "$BACKUP_DIR$f"
        record "FILE_REPLACED $f"
    else
        record "FILE_NEW $f"
    fi
}
write_file() { track_file "$1"; mkdir -p "$(dirname "$1")"; cat >"$1"; }   # write_file PATH < content
track_dir() {
    [[ -e $1 ]] && return 0
    if ! { [[ -f $STATE ]] && grep -qxF "DIR_NEW $1" "$STATE"; }; then record "DIR_NEW $1"; fi
}
pkg_snapshot() {   # "<pkg> <version>" for every installed package, sorted
    dpkg-query -W -f='${db:Status-Status} ${binary:Package} ${Version}\n' 2>/dev/null | awk '$1 == "installed" {print $2, $3}' | sort -u
}
SNAP_DIR=""
start_recording() {
    SNAP_DIR=$(mktemp -d)
    pkg_snapshot >"$SNAP_DIR/pkgs"
    apt-mark showhold 2>/dev/null | sort -u >"$SNAP_DIR/holds"
    record "RUN $(date -Is) $PROG $*"
}
# Runs on exit (also after a failure), so partial installs can be undone too.
finish_recording() {
    [[ -n $SNAP_DIR && -d $SNAP_DIR ]] || return 0
    local p old new f
    pkg_snapshot >"$SNAP_DIR/pkgs.after"
    while read -r p old new; do
        if [[ $old == NONE ]]; then record "PKG_NEW $p $new"
        elif [[ $new == NONE ]]; then record "PKG_REMOVED $p $old"
        elif [[ $old != "$new" ]]; then record "PKG_CHANGED $p $old $new"; fi
    done < <(join -a1 -a2 -e NONE -o 0,1.2,2.2 "$SNAP_DIR/pkgs" "$SNAP_DIR/pkgs.after")
    while read -r p; do [[ -n $p ]] && record "HOLD $p"; done < <(apt-mark showhold 2>/dev/null | sort -u | comm -13 "$SNAP_DIR/holds" -)
    for f in "${TOUCHED[@]}"; do record "FILE_SUM $f $(file_sum "$f")"; done
    rm -rf "$SNAP_DIR"
    SNAP_DIR=""
}

# ------------------------------------------------- OFED kernel stack state ---
# nvidia_peermem built against OFED needs OFED's ib_core (the only one exporting
# ib_register_peer_memory_client) to be the one loaded. Sets OFED_DIAG to:
#   ok | notloaded (ib_core not loaded yet: fine) | missing (no OFED ib_core on disk for $KVER)
#   initramfs (inbox ib_core loaded early from the initramfs) | stale (inbox ib_core still loaded
#   since before OFED was installed) | nosym (OFED ib_core loaded but no peer-memory API)
# and OFED_DIAG_MSG to a human-readable explanation + fix.
ofed_diagnose() {
    local f on loaded initrd
    f=$(ib_core_file)
    on=$(modinfo -k "$KVER" -F srcversion ib_core 2>/dev/null | head -1 || true)
    loaded=$(cat /sys/module/ib_core/srcversion 2>/dev/null || true)
    OFED_DIAG=ok OFED_DIAG_MSG=""
    if [[ $f != */updates/* && $f != */extra/* ]]; then
        OFED_DIAG=missing
        OFED_DIAG_MSG="OFED's kernel modules aren't installed for kernel $KVER (ib_core on disk is the inbox one: ${f:-not found}), e.g. after a kernel upgrade. $(ofed_kmod_reason)"
    elif [[ -z $loaded ]]; then
        OFED_DIAG=notloaded
    elif [[ $loaded != "$on" ]]; then
        # The loaded ib_core isn't the installed OFED one: the inbox one, or an older OFED build
        local which="the inbox one" ird=""
        grep -qs ' ib_register_peer_memory_client' /proc/kallsyms && which="an older OFED build (not the installed one)"
        initrd=/boot/initrd.img-$KVER
        [[ -r $initrd ]] && command -v lsinitramfs >/dev/null 2>&1 \
            && ird=$(lsinitramfs "$initrd" 2>/dev/null | grep -E '/ib_core\.ko' | head -1 || true)
        # An initramfs built before the installed ib_core can't hold it (an inbox or older OFED
        # copy); a newer one (OFED's postinst regenerated it) only needs the reboot
        if [[ -n $ird && -n $f && $initrd -ot $f ]]; then
            OFED_DIAG=initramfs
            OFED_DIAG_MSG="The loaded ib_core is $which (srcversion $loaded; installed $f has $on), and the initramfs has its own copy ($ird), which loads first at boot. Fix: update-initramfs -u -k $KVER, then reboot"
        else
            OFED_DIAG=stale
            OFED_DIAG_MSG="The loaded ib_core is $which (srcversion $loaded; installed $f has $on), still loaded from before OFED was installed/updated. Fix: reboot. (/etc/init.d/openibd restart also reloads the RDMA stack, but takes every mlx5 interface down: that drops the Weka client and any ssh session over those NICs)"
        fi
    elif ! grep -q ' ib_register_peer_memory_client' /proc/kallsyms 2>/dev/null; then
        OFED_DIAG=nosym
        OFED_DIAG_MSG="OFED's ib_core is loaded but doesn't export ib_register_peer_memory_client: this OFED build has no peer-memory support. Use DMA-BUF (open GPU modules) or a DOCA-OFED/MLNX_OFED build with peer memory"
    fi
}

# Run "CMD... <file>" on a module file, decompressed to a temporary file first if it's a
# .ko.zst/.xz/.gz: kmod may be built without zstd/xz support (the kernel decompresses modules
# at load time), and binutils can't read compressed modules at all.
ko_plain() {
    local ko=$1 tmp rc=0
    shift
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
# The symbol versions (CRCs) a module expects from the modules it uses: "0x<crc>\t<symbol>"
ko_modversions() {
    local out
    # Read the ELF table ourselves first: kmod 31 (Ubuntu 24.04) can't read the variable-length
    # __versions entries of Ubuntu's 6.8 kernels ("could not get modversions: Invalid argument")
    out=$(ko_plain "$1" _elf_import_crcs 2>/dev/null || true)
    [[ -n $out ]] || out=$(modprobe --dump-modversions "$1" 2>/dev/null || true)
    [[ -n $out ]] || out=$(ko_plain "$1" modprobe --dump-modversions 2>/dev/null || true)
    [[ -n $out ]] && printf '%s\n' "$out"
}
# The CRC a module exports for SYMBOL (what the kernel compares an importer's against at load
# time), as 0x%08x, or nothing
ko_export_crc() { ko_plain "$1" _elf_export_crc "$2" 2>/dev/null || true; }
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

# Kernel messages since a point (timestamps, so a full ring buffer doesn't matter)
kmsg_mark() { dmesg 2>/dev/null | tail -1 | sed -nE 's/^\[ *([0-9]+\.[0-9]+)\].*/\1/p' || true; }
kmsg_since() {
    dmesg 2>/dev/null | awk -v m="${1:-0}" 'match($0, /^\[ *[0-9]+\.[0-9]+\]/) {
        if (substr($0, 2, RLENGTH - 2) + 0 > m + 0) print }' || true
}

# Try loading nvidia_peermem (root only). 0 = it loads (left loaded, unless this is a dry run,
# which unloads it again so the plan changes nothing), 1 = it fails, with PEERMEM_LOAD_ERR set
# to modprobe's error and what the kernel logged, 2 = can't tell (not root).
PEERMEM_LOAD_ERR=""
peermem_loads() {
    local mark out
    [[ -d /sys/module/nvidia_peermem ]] && return 0
    [[ $EUID -eq 0 ]] || return 2
    mark=$(kmsg_mark)
    if out=$(modprobe nvidia_peermem 2>&1); then
        PEERMEM_TRIAL_OK=1
        # rmmod, not modprobe -r: that could unload nvidia too
        [[ $DRY_RUN -eq 1 ]] && { rmmod nvidia_peermem 2>/dev/null || true; }
        return 0
    fi
    PEERMEM_LOAD_ERR="$(tail -1 <<<"$out")"
    out=$(kmsg_since "$mark" | grep 'nvidia_peermem:' | sed -E 's/^\[[^]]*\] *//' | head -3 | paste -sd';' || true)
    [[ -n $out ]] && PEERMEM_LOAD_ERR+=" (kernel: $out)"
    return 1
}

# Whether a DKMS rebuild of the driver should fix nvidia_peermem not loading. Tries loading it
# first (the kernel's verdict beats any static check), then peermem_stale. Sets PEERMEM_STALE_WHY.
file_mtime() { stat -c %y "$1" 2>/dev/null | cut -d. -f1 || true; }
# Owner of a module file: its Debian package, or the DKMS module that built it
module_origin() {
    local f=$1 pkg d
    pkg=$(dpkg -S "$f" 2>/dev/null | head -1 | cut -d: -f1 || true)
    if [[ -n $pkg ]]; then echo "package $pkg $(pkg_version "$pkg" || true)"; return; fi
    for d in /var/lib/dkms/*/*/"$KVER"/*/module; do
        [[ -d $d ]] && find "$d" -maxdepth 3 -name "$(basename "${f%%.ko*}").ko*" 2>/dev/null | grep -q . || continue
        d=${d#/var/lib/dkms/}; echo "DKMS ${d%%/"$KVER"/*} (no package owns it)"; return
    done
    echo "no package or DKMS module owns it"
}
# What install-deps knows about why nvidia_peermem doesn't load, for the plan output
PEERMEM_INFO=()
peermem_report() {
    local sym=ib_register_peer_memory_client pk ib m sv="" d c lsrc dsrc
    pk=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1 || true)
    [[ -n $pk ]] || { PEERMEM_INFO+=("no nvidia_peermem module for $KVER"); return 0; }
    c=$(ko_modversions "$pk" | awk -v s="$sym" '$2 == s {print tolower($1); exit}' || true)
    PEERMEM_INFO+=("nvidia_peermem: $pk ($(file_mtime "$pk"))"
                   "  expects $sym ${c:-(none, or unreadable)}; from $(module_origin "$pk")")
    peermem_build_predates_ofed || true
    PEERMEM_INFO+=("  last compiled by DKMS: ${PEERMEM_DKMS_BUILT:-unknown}")
    m=$(peer_exporter)
    ib=$(peer_exporter_file)
    if [[ -n $ib ]]; then
        c=$(ko_export_crc "$ib" "$sym")
        PEERMEM_INFO+=("$m (exports the peer-memory API): $ib ($(file_mtime "$ib"))"
                       "  exports $sym ${c:-(none, or unreadable)}; from $(module_origin "$ib")")
        lsrc=$(cat "/sys/module/$m/srcversion" 2>/dev/null || true)
        dsrc=$(modinfo -F srcversion "$ib" 2>/dev/null || true)
        if [[ -z $lsrc ]]; then PEERMEM_INFO+=("  ($m isn't loaded)")
        elif [[ $lsrc == "$dsrc" ]]; then PEERMEM_INFO+=("  the loaded $m is this file")
        else PEERMEM_INFO+=("  the loaded $m is NOT this file (srcversion $lsrc vs $dsrc)"); fi
    fi
    for d in /usr/src/ofa_kernel/"$(uname -m)"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default \
             /var/lib/dkms/mlnx-ofed-kernel; do
        if [[ -d $d ]]; then sv=$d/Module.symvers; break; fi
    done
    if [[ -n $sv ]]; then
        c=$(awk -v s="$sym" '$2 == s {print tolower($1); exit}' "$sv" 2>/dev/null || true)
        if [[ -n $c ]]; then PEERMEM_INFO+=("OFED Module.symvers a rebuild uses: $sv has $c")
        else PEERMEM_INFO+=("OFED Module.symvers a rebuild uses: $sv (no $sym, or missing)"); fi
    else
        PEERMEM_INFO+=("no OFED Module.symvers for a rebuild to use (/usr/src/ofa_kernel missing)")
    fi
    PEERMEM_INFO+=("(tools/peermem-check.sh shows more, and checks the initramfs copy)")
}
# Fingerprint of an nvidia_peermem build and what it was built against: the module, the OFED
# ib_core and the OFED Module.symvers NVIDIA's build takes symbols from (first that exists)
peermem_build_fp() {
    local pk d sv=""
    pk=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1 || true)
    [[ -n $pk && -r $pk ]] || return 0
    for d in /usr/src/ofa_kernel/"$(uname -m)"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default \
             /var/lib/dkms/mlnx-ofed-kernel; do
        if [[ -d $d ]]; then sv=$d/Module.symvers; break; fi
    done
    # "v2": records written before rebuilds really compiled (dkms install --force alone) never match
    echo "v2 $( { sha256sum "$pk"; sha256sum "$(peer_exporter_file)"; [[ -r $sv ]] && sha256sum "$sv"; } 2>/dev/null \
        | cut -c1-64 | paste -sd' ' || true)"
}
# True (and warns) if the nvidia_peermem that fails is the very build this script's last DKMS
# rebuild for $KVER produced, against the same OFED: another rebuild would do the same
peermem_rebuilt_already() {
    local f=$STATE_DIR/peermem-built-$KVER fp
    [[ $FORCE_DKMS -eq 0 && -r $f ]] || return 1
    fp=$(peermem_build_fp)
    [[ $fp == "v2 "?* && $fp == "$(cat "$f")" ]] || return 1
    warn "nvidia_peermem $PEERMEM_STALE_WHY, although this script already rebuilt the NVIDIA DKMS modules for $KVER, so another rebuild won't help.${PEERMEM_SYMVERS_DETAIL:+ $PEERMEM_SYMVERS_DETAIL.} Check that the loaded OFED modules are the installed ones (reboot after OFED installs/updates) and that /usr/src/ofa_kernel is from the installed OFED (reinstall mlnx-ofed-kernel-dkms). tools/peermem-check.sh shows which copy is wrong (--fix repairs a stale Module.symvers). (--rebuild-dkms forces a rebuild anyway)"
    return 0
}
# When DKMS compiled the installed nvidia-peermem (the DKMS-tree copy identical to it: "dkms
# install" copies from there, so the installed file's own date is just the last install), and
# when OFED's Module.symvers was written. Sets PEERMEM_DKMS_BUILT / PEERMEM_OFED_SV; true if the
# build is older.
PEERMEM_DKMS_BUILT="" PEERMEM_OFED_SV=""
peermem_build_predates_ofed() {
    local b="" d sv="" pk f
    pk=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1 || true)
    if [[ -n $pk && -r $pk ]]; then
        for f in /var/lib/dkms/nvidia/*/"$KVER"/*/module/nvidia-peermem.ko*; do
            [[ -f $f ]] && cmp -s "$f" "$pk" && { b=$f; break; }
        done
    fi
    for d in /usr/src/ofa_kernel/"$(uname -m)"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default; do
        if [[ -d $d ]]; then [[ -r $d/Module.symvers ]] && sv=$d/Module.symvers; break; fi   # (as NVIDIA's Kbuild)
    done
    PEERMEM_DKMS_BUILT=${b:+$(file_mtime "$b")} PEERMEM_OFED_SV=${sv:+$(file_mtime "$sv")}
    PEERMEM_DKMS_BUILT=${PEERMEM_DKMS_BUILT:-unknown (no identical copy in the DKMS tree)}
    [[ -n $b && -n $sv && $b -ot $sv ]]
}
peermem_needs_rebuild() {
    local r=0 ko dk
    peermem_loads || r=$?
    if [[ $r -eq 0 ]]; then
        [[ $DRY_RUN -eq 1 ]] && have "nvidia_peermem loads (trial load, unloaded again: dry run)" \
            || have "nvidia_peermem loads (loaded it now)"
        return 1
    fi
    # A rebuild only replaces the DKMS copy (updates/dkms): is that the one modprobe loads?
    ko=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1 || true)
    dk=$(find "/lib/modules/$KVER/updates/dkms" -name 'nvidia-peermem.ko*' 2>/dev/null | head -1 || true)
    if [[ -n $dk && -n $ko && $ko != /lib/modules/"$KVER"/updates/dkms/* ]]; then
        warn "modprobe loads nvidia_peermem from $ko, not the DKMS-built $dk, so rebuilding won't change what loads. Remove the package that owns it (dpkg -S $ko), then depmod -a $KVER"
        return 1
    fi
    if peermem_stale; then
        # A build from before OFED can't know its symbols, whatever was reinstalled since: rebuild,
        # even if an earlier run recorded a "rebuild" (those only reinstalled it)
        if peermem_build_predates_ofed; then
            PEERMEM_STALE_WHY+=". It was last compiled by DKMS on $PEERMEM_DKMS_BUILT, before OFED's kernel modules ($PEERMEM_OFED_SV): 'dkms install --force' since only reinstalled that build"
            return 0
        fi
        peermem_rebuilt_already && return 1
        return 0
    fi
    [[ $PEERMEM_SYMVERS_BAD -eq 1 ]] && return 1     # warned about after this: a rebuild won't help
    if [[ $r -eq 1 ]]; then
        if grep -qiE 'Invalid argument|Unknown symbol|disagrees|Exec format' <<<"$PEERMEM_LOAD_ERR"; then
            PEERMEM_STALE_WHY="fails to load: $PEERMEM_LOAD_ERR"
            if peermem_build_predates_ofed; then
                PEERMEM_STALE_WHY+=". It was last compiled by DKMS on $PEERMEM_DKMS_BUILT, before OFED's kernel modules ($PEERMEM_OFED_SV)"
                return 0
            fi
            peermem_rebuilt_already && return 1
            return 0
        fi
        warn "nvidia_peermem fails to load: $PEERMEM_LOAD_ERR. That isn't a build mismatch, so a rebuild won't fix it"
    fi
    return 1
}

# Returns 0, with PEERMEM_STALE_WHY set, if rebuilding the nvidia DKMS module would fix
# nvidia_peermem for $KVER: its symbol version (CRC) for ib_register_peer_memory_client differs
# from the one in the OFED Module.symvers a rebuild would use (it was built before OFED, or
# against another OFED version), or it doesn't use the peer-memory API at all.
# Sets PEERMEM_SYMVERS_BAD=1 (returning 1) if it already matches that Module.symvers but the
# kernel still rejects it: then that Module.symvers isn't the loaded OFED's, and a rebuild won't help.
# Call ofed_diagnose first: the kernel's verdict is only used when OFED's ib_core is the loaded one.
peermem_stale() {
    local ko mv crc sv="" svcrc="" icrc="" d disagree=0
    PEERMEM_STALE_WHY="" PEERMEM_SYMVERS_DETAIL=""
    PEERMEM_SYMVERS_BAD=0
    ko=$(modinfo -k "$KVER" -F filename nvidia_peermem 2>/dev/null | head -1 || true)
    [[ -n $ko && -r $ko ]] || return 1
    mv=$(ko_modversions "$ko" || true)
    if [[ -z $mv ]]; then             # can't read its symbol versions: don't guess
        [[ $ko == *.zst ]] && ! command -v zstd >/dev/null \
            && warn "Can't read $ko to check nvidia_peermem against OFED: zstd isn't installed (this run installs it; re-run afterwards)"
        return 1
    fi
    crc=$(awk '$2 == "ib_register_peer_memory_client" {print tolower($1); exit}' <<<"$mv")
    if [[ -z $crc ]]; then
        PEERMEM_STALE_WHY="was built without OFED's peer-memory API (before OFED was installed)"
        return 0
    fi
    # The Module.symvers NVIDIA's nvidia-peermem build takes OFED's symbols from: the first
    # of these directories that exists (OFA_CANDIDATES in its nvidia-peermem.Kbuild)
    for d in /usr/src/ofa_kernel/"$(uname -m)"/"$KVER" /usr/src/ofa_kernel/"$KVER" /usr/src/ofa_kernel/default \
             /var/lib/dkms/mlnx-ofed-kernel; do
        if [[ -d $d ]]; then [[ -r $d/Module.symvers ]] && sv=$d/Module.symvers; break; fi
    done
    [[ -n $sv ]] && svcrc=$(awk '$2 == "ib_register_peer_memory_client" {print tolower($1); exit}' "$sv")
    # Best evidence: the CRC the installed OFED ib_core.ko exports, which is what the kernel checks
    # (when OFED's ib_core is loaded, or not loaded yet: ofed_diagnose says it's the one on disk)
    [[ ${OFED_DIAG:-} == @(ok|notloaded) ]] && icrc=$(ko_export_crc "$(peer_exporter_file)" ib_register_peer_memory_client)
    if [[ -n $icrc ]]; then
        [[ $crc == "$icrc" ]] && return 1          # matches: this symbol isn't why it fails
        if [[ -n $sv && $svcrc == "$icrc" ]]; then
            PEERMEM_STALE_WHY="expects ib_register_peer_memory_client version $crc, but the installed OFED $(peer_exporter) exports $icrc (and $sv, which a rebuild uses, has $icrc)"
            return 0
        fi
        PEERMEM_SYMVERS_BAD=1
        PEERMEM_SYMVERS_DETAIL="the installed OFED $(peer_exporter) exports ib_register_peer_memory_client version $icrc, nvidia_peermem expects $crc, and "
        if [[ -n $sv ]]; then PEERMEM_SYMVERS_DETAIL+="$sv (what a rebuild uses) has ${svcrc:-no such symbol}"
        else PEERMEM_SYMVERS_DETAIL+="there is no OFED Module.symvers for a rebuild to use"; fi
        return 1
    fi
    # Otherwise, the kernel's verdict on the most recent load attempt, if OFED's ib_core is loaded
    if [[ ${OFED_DIAG:-} == ok ]] && dmesg 2>/dev/null | grep 'nvidia_peermem:' | tail -2 \
            | grep -qE 'disagrees about version of symbol ib_(un)?register_peer_memory_client'; then
        disagree=1
    fi
    if [[ -n $sv ]]; then
        if awk -v c="$crc" '$2 == "ib_register_peer_memory_client" && tolower($1) == c {m = 1} END {exit !m}' "$sv"; then
            if [[ $disagree -eq 1 ]]; then
                PEERMEM_SYMVERS_BAD=1
                PEERMEM_SYMVERS_DETAIL="nvidia_peermem matches $sv, but the loaded OFED ib_core rejects it ('disagrees about version of symbol' in dmesg)"
            fi
            return 1
        fi
        PEERMEM_STALE_WHY="was built against a different OFED (its ib_register_peer_memory_client symbol version $crc isn't the one in $sv)"
        return 0
    fi
    if [[ $disagree -eq 1 ]]; then
        PEERMEM_STALE_WHY="was built against a different ib_core than the loaded OFED one (dmesg: 'disagrees about version of symbol ib_register_peer_memory_client')"
        return 0
    fi
    return 1
}

# ib_core module file for $KVER: what modprobe would load, or else an OFED copy on disk
# (OFED installs under /lib/modules/<kver>/updates or extra) if the module index can't resolve it.
# The module that exports ib_register_peer_memory_client: ib_core in most OFED builds, ib_uverbs
# in others. The kernel's answer if it's loaded, else what OFED's Module.symvers records.
peer_exporter() {
    local m="" f
    if [[ $KVER == "$(uname -r)" ]]; then
        m=$(awk '$3 == "ib_register_peer_memory_client" && $4 ~ /^\[/ {gsub(/[][]/, "", $4); print $4; exit}' /proc/kallsyms 2>/dev/null || true)
    fi
    if [[ -z $m ]]; then
        for f in /usr/src/ofa_kernel/"$(uname -m)"/"$KVER"/Module.symvers /usr/src/ofa_kernel/"$KVER"/Module.symvers \
                 /usr/src/ofa_kernel/default/Module.symvers; do
            m=$(awk '$2 == "ib_register_peer_memory_client" {print $3; exit}' "$f" 2>/dev/null || true)
            [[ -n $m ]] && { m=${m##*/}; break; }
        done
    fi
    echo "${m:-ib_core}"
}
# File of the OFED module exporting the peer-memory API (see ib_core_file for the search)
peer_exporter_file() {
    local m f
    m=$(peer_exporter)
    [[ $m == ib_core ]] && { ib_core_file; return; }
    f=$(modinfo -k "$KVER" -F filename "$m" 2>/dev/null | head -1 || true)
    if [[ -z $f || $f != */@(updates|extra)/* ]]; then
        local o
        o=$(find "/lib/modules/$KVER/updates" "/lib/modules/$KVER/extra" -name "${m}.ko*" 2>/dev/null | head -1 || true)
        [[ -n $o ]] && f=$o
    fi
    echo "$f"
}
ib_core_file() {
    local f
    f=$(modinfo -k "$KVER" -F filename ib_core 2>/dev/null | head -1 || true)
    if [[ -z $f || $f != */updates/* ]]; then
        local o
        o=$(find "/lib/modules/$KVER/updates" "/lib/modules/$KVER/extra" -name 'ib_core.ko*' 2>/dev/null | head -1 || true)
        [[ -n $o ]] && f=$o
    fi
    echo "$f"
}

# Newest DKMS build log of a module for $KVER. DKMS < 3.1 keeps it at <mod>/<ver>/build/make.log,
# newer DKMS (DOCA-OFED pulls in >= 3.4) at <mod>/<ver>/<kver>/<arch>/log/make.log.
dkms_log() {
    local l
    # shellcheck disable=SC2012  # fixed-format paths
    l=$(ls -t /var/lib/dkms/"$1"/*/"$KVER"/*/log/make.log /var/lib/dkms/"$1"/*/build/make.log 2>/dev/null | head -1 || true)
    echo "$l"
}
# DOCA repo dir (release) whose Packages has mlnx-ofed-kernel-dkms at exactly VERSION, or "".
# Candidates: --doca-repo, the release doca-ofed came from, OFED 24.10.N -> DOCA 2.9.N (and
# latest-2.9-LTS), then the default.
find_doca_repo_for() {
    local v=$1 c d url pk have cands=() seen=" "
    FIX_DOCA_REL="" FIND_REPORT=()
    [[ $DOCA_REPO_SET -eq 1 ]] && cands+=("$DOCA_REPO")
    if pkg_installed doca-ofed; then d=$(pkg_version doca-ofed); cands+=("${d%%-*}"); fi
    if [[ $v =~ ^24\.10\.OFED\.24\.10\.([0-9]+)\. ]]; then cands+=("2.9.${BASH_REMATCH[1]}" latest-2.9-LTS); fi
    cands+=("$DOCA_REPO")
    for c in "${cands[@]}"; do
        [[ $seen == *" $c "* ]] && continue
        seen+="$c "
        url="https://linux.mellanox.com/public/repo/doca/$c/ubuntu$VERSION_ID/x86_64/Packages"
        if ! pk=$(dl -fsSL --max-time 120 "$url" 2>&1); then
            FIND_REPORT+=("doca/$c: download failed: $(tail -1 <<<"$pk")")
            continue
        fi
        have=$(awk '/^Package: / {p = $2} p == "mlnx-ofed-kernel-dkms" && /^Version: / {print $2}' <<<"$pk" | paste -sd' ')
        if grep -qxF -- "$v" <<<"${have// /$'\n'}"; then
            FIX_DOCA_REL=$c
            return 0
        fi
        FIND_REPORT+=("doca/$c: has mlnx-ofed-kernel-dkms ${have:-(none)}")
    done
}

# Header packages (with a flavour, e.g. linux-headers-6.8.0-151-generic) for kernels other than
# the running one. DKMS builds for every kernel that has these.
other_kernel_headers() {
    installed_matching 'linux-headers-*' | grep -E '^linux-headers-[0-9][^ ]*-[a-z][a-z0-9]*$' \
        | grep -vxF "linux-headers-$KVER" || true
}
# Plan removing header packages (given) and show everything apt would take with them.
plan_header_removal() {   # plan_header_removal REASON PKG...
    local why=$1; shift
    OTHER_HDRS=("$@")
    local sim
    sim=$(apt-get -s purge --allow-change-held-packages "${OTHER_HDRS[@]}" 2>/dev/null \
        | awk '$1 == "Purg" || $1 == "Remv" {print $2}' | sort -u | paste -sd' ' || true)
    plan "Remove the kernel headers of other kernels so DKMS only builds OFED for $KVER ($why): apt purge ${sim:-${OTHER_HDRS[*]}}. Those kernels stay installed but get no OFED/nvidia modules; removing linux-*-generic/-hwe metapackages also stops automatic kernel upgrades. --keep-other-headers skips this; --uninstall reinstalls them" do_purge_other_headers
}

# Why OFED's kernel modules aren't there for $KVER, with what to do about it.
ofed_kmod_reason() {
    local st log other
    st=$(dkms status mlnx-ofed-kernel 2>/dev/null || true)
    log=$(dkms_log mlnx-ofed-kernel)
    if [[ -n $st && -n $log ]] && ! grep -q "$KVER.*installed" <<<"$st"; then
        echo "The DKMS build of mlnx-ofed-kernel for $KVER failed: this OFED release most likely doesn't support kernel $KVER. Log: $log"
    elif [[ -z $st ]]; then
        # shellcheck disable=SC2012  # fixed-format paths
        other=$(ls -d /lib/modules/*/updates/dkms/ib_core.ko* 2>/dev/null | cut -d/ -f4 | sort -u | paste -sd' ' || true)
        local pre utils built
        pre=$(installed_matching 'mlnx-ofed-kernel-modules*' | paste -sd' ' || true)
        utils=$(pkg_version mlnx-ofed-kernel-utils || true)
        if [[ $utils == *.kver.* ]]; then
            built=${utils##*.kver.}
            echo -n "Your OFED was built for kernel $built only (kernel-specific packages, version $utils), and this machine runs $KVER, so only the inbox ib_core is available. "
            if [[ -d /lib/modules/$built ]]; then
                echo -n "Either boot $built again (still installed; its OFED modules are there), or "
            else
                echo -n "Kernel $built isn't installed any more, so: "
            fi
            echo "add OFED's DKMS kernel package at the same OFED version so it is built for every kernel: apt install mlnx-ofed-kernel-dkms=${utils%%.kver.*} (this script plans that). If that build fails, OFED ${utils%%.OFED*} doesn't support $KVER"
        elif pkg_installed mlnx-ofed-kernel-dkms; then
            echo "mlnx-ofed-kernel-dkms is installed but not registered with DKMS${other:+ (OFED modules exist only for: $other)}. Reinstall it: apt install --reinstall mlnx-ofed-kernel-dkms"
        elif [[ -n $pre ]]; then
            echo "OFED's kernel modules come from a prebuilt package ($pre) built for one kernel${other:+ ($other)}, not DKMS, so nothing rebuilds them for $KVER. Rebuild that package for $KVER (mlnxofedinstall --add-kernel-support / DOCA's doca-kernel-support), or switch to DKMS: apt install mlnx-ofed-kernel-dkms${utils:+=$utils} from the DOCA repo"
        else
            echo "OFED's kernel part isn't installed (no mlnx-ofed-kernel-dkms; no DKMS entry for it)${other:+, OFED modules exist only for: $other}. Install it from the DOCA repo, matching your OFED userspace${utils:+ ($utils)}: apt install mlnx-ofed-kernel-dkms${utils:+=$utils}, then rebuild nvidia (dkms build --force nvidia/<ver> -k $KVER, then dkms install --force the same), update-initramfs -u, reboot"
        fi
    elif [[ ! -e /lib/modules/$KVER/build ]]; then
        echo "No kernel headers for $KVER (/lib/modules/$KVER/build is missing), so DKMS can't build OFED for it. Install linux-headers-$KVER and re-run"
    elif log=$(dkms_log mlnx-ofed-kernel); [[ -n $log ]]; then
        echo "The DKMS build of mlnx-ofed-kernel for $KVER failed; usually $KVER isn't in DOCA $DOCA_REPO's support matrix. Log: $log"
    else
        echo "dkms status: $(paste -sd';' <<<"$st"). No build log for $KVER: run 'dkms install mlnx-ofed-kernel/<version> -k $KVER' to see the error"
    fi
}

# Plan: parallel arrays of description / function to run
PLAN_DESC=() PLAN_FN=() HAVE=()
plan() { PLAN_DESC+=("$1"); PLAN_FN+=("$2"); }
# Move the plan steps with the given functions to the front (in their current order): repairs of a
# half-configured dpkg state must run before anything else uses apt.
plan_to_front() {
    local i f front_d=() front_f=() rest_d=() rest_f=()
    for i in "${!PLAN_FN[@]}"; do
        f=${PLAN_FN[$i]}
        if [[ " $* " == *" $f "* ]]; then front_d+=("${PLAN_DESC[$i]}"); front_f+=("$f")
        else rest_d+=("${PLAN_DESC[$i]}"); rest_f+=("$f"); fi
    done
    PLAN_DESC=("${front_d[@]}" "${rest_d[@]}"); PLAN_FN=("${front_f[@]}" "${rest_f[@]}")
}
have() { HAVE+=("$*"); }

# --------------------------------------------------------------- preflight ---
# shellcheck source=/dev/null
. /etc/os-release
[[ ${ID:-} == ubuntu ]] || die "This script targets Ubuntu (found ${ID:-unknown})"
[[ ${VERSION_ID:-} == 24.04 ]] || warn "Targeted at Ubuntu 24.04, found $VERSION_ID; repo paths may be wrong"
[[ $(uname -m) == x86_64 ]] || die "Only x86_64 is handled (found $(uname -m))"
[[ $DRY_RUN -eq 1 || $EUID -eq 0 ]] || die "Run as root (sudo $PROG), or use --dry-run to only see the plan"
UBU=${VERSION_ID/./}                  # 2404
KVER=$(uname -r)
CUDA_REPO=https://developer.download.nvidia.com/compute/cuda/repos/ubuntu$UBU/x86_64
DOCA_URL=https://linux.mellanox.com/public/repo/doca/$DOCA_REPO/ubuntu$VERSION_ID/x86_64/

if [[ -d /sys/firmware/efi ]] && command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; then
    warn "Secure Boot is enabled: DKMS modules (OFED, nvidia, nvidia-fs) must be signed with an enrolled MOK, or they won't load"
fi

# ============================================================= UNINSTALL ===
list_block() { [[ $# -gt 0 ]] && printf '%s\n' "$@" | sort | paste -sd' ' | fold -s -w 96 | sed 's/^/          /'; return 0; }
# Packages apt would remove for these install args (simulation only)
apt_sim_removals() {
    apt-get -s install --purge --allow-downgrades --allow-change-held-packages "$@" 2>/dev/null \
        | awk '$1 == "Remv" || $1 == "Purg" {print $2}' | native_names
}
# dpkg's ${binary:Package} says "libx11-6:amd64" for Multi-Arch: same packages, apt's output says
# "libx11-6": compare names with the native architecture suffix stripped.
native_names() { sed "s/:$(dpkg --print-architecture)\$//" | sort -u; }
repo_has_version() { apt-cache madison "$1" 2>/dev/null | awk -F'|' -v v="$2" '{gsub(/ /, "", $2)} $2 == v {x = 1} END {exit !x}'; }

do_uninstall() {
    if [[ ! -f $STATE ]]; then
        echo "Nothing recorded in $STATE: no changes from this script to undo."
        echo "(Changes made by runs from before $PROG recorded them can't be undone automatically.)"
        exit 0
    fi
    local t a b c p f cur rec d
    # The first record for a package/file is its state before any run of this script.
    declare -A ORIG=() FKIND=() FSUM=() HELD=() SVC=() DIRS=()
    # Kernels whose DKMS modules / initramfs a run changed: runs may have been on different kernels
    declare -A DKMS_K=() INITRD_K=()
    local forder=() k
    while read -r t a b c; do
        case $t in
            PKG_NEW)                 [[ -v "ORIG[$a]" ]] || ORIG[$a]=NONE ;;
            PKG_CHANGED|PKG_REMOVED) [[ -v "ORIG[$a]" ]] || ORIG[$a]=$b ;;
            HOLD)                    HELD[$a]=1 ;;
            FILE_NEW|FILE_REPLACED)  [[ -v "FKIND[$a]" ]] || { FKIND[$a]=$t; forder+=("$a"); } ;;
            FILE_SUM)                FSUM[$a]=$b ;;
            SERVICE_ENABLED)         SVC[$a]=1 ;;
            DIR_NEW)                 DIRS[$a]=1 ;;
            DKMS_REBUILT)
                if [[ -n $a ]]; then DKMS_K[$a]=1
                else   # older record without the kernel: every kernel nvidia is DKMS-built for
                    while read -r k; do [[ -n $k ]] && DKMS_K[$k]=1; done < <(dkms status nvidia 2>/dev/null \
                        | sed -nE 's|^nvidia/[^,]+, ([^,]+), [^:]+: installed.*|\1|p' | sort -u)
                    DKMS_K[$KVER]=1
                fi ;;
            INITRAMFS_UPDATED)       INITRD_K[${a:-$KVER}]=1 ;;
        esac
    done <"$STATE"
    : "$c"

    local remove=() restore=() unhold=() rmfiles=() restorefiles=() keepfiles=() svcs=() dirs=() grub=0
    for p in "${!ORIG[@]}"; do
        cur=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$p" 2>/dev/null | awk '$1 == "installed" {print $2}' || true)
        if [[ ${ORIG[$p]} == NONE ]]; then
            [[ -n $cur ]] && remove+=("$p")
        elif [[ $cur != "${ORIG[$p]}" ]]; then
            restore+=("$p=${ORIG[$p]}")
        fi
    done
    for p in "${!HELD[@]}"; do apt-mark showhold 2>/dev/null | grep -qxF "$p" && unhold+=("$p"); done
    for f in "${forder[@]}"; do
        cur=$(file_sum "$f"); rec=${FSUM[$f]:-}
        [[ ${FKIND[$f]} == FILE_NEW && $cur == missing ]] && continue
        # Already the original again (an earlier --uninstall restored it, then stopped): nothing to do
        [[ ${FKIND[$f]} == FILE_REPLACED && $cur == "$(file_sum "$BACKUP_DIR$f")" ]] && continue
        if [[ -n $rec && $cur != missing && $cur != "$rec" ]]; then
            keepfiles+=("$f")         # changed by hand since: leave it
            continue
        fi
        if [[ ${FKIND[$f]} == FILE_NEW ]]; then rmfiles+=("$f"); else restorefiles+=("$f"); fi
        [[ $f == /etc/default/grub* ]] && grub=1
    done
    for p in "${!SVC[@]}"; do systemctl is-enabled "$p" >/dev/null 2>&1 && svcs+=("$p"); done
    for d in "${!DIRS[@]}"; do [[ -e $d ]] && dirs+=("$d"); done
    # Only kernels that are still installed; DKMS needs their headers to build
    local dkms_k=() initrd_k=() gone_k=()
    for k in "${!DKMS_K[@]}"; do
        if [[ -d /lib/modules/$k/build ]]; then dkms_k+=("$k")
        elif [[ -d /lib/modules/$k ]]; then warn "DKMS modules for kernel $k were rebuilt against OFED, but its headers are gone: install linux-headers-$k and run dkms autoinstall -k $k after this"
        else gone_k+=("$k"); fi
    done
    for k in "${!INITRD_K[@]}"; do
        if [[ -e /boot/initrd.img-$k ]]; then initrd_k+=("$k"); else gone_k+=("$k"); fi
    done

    step "Undo the changes recorded in $STATE"
    local n=0
    [[ ${#svcs[@]} -gt 0 ]]         && { n=$((n + 1)); echo "    $n. Disable services it enabled:"; list_block "${svcs[@]}"; }
    [[ ${#unhold[@]} -gt 0 ]]       && { n=$((n + 1)); echo "    $n. Remove apt holds it added:"; list_block "${unhold[@]}"; }
    [[ ${#rmfiles[@]} -gt 0 ]]      && { n=$((n + 1)); echo "    $n. Delete files it created (incl. CUDA/DOCA repo, keys and pins):"; list_block "${rmfiles[@]}"; }
    [[ ${#restorefiles[@]} -gt 0 ]] && { n=$((n + 1)); echo "    $n. Put back the original of files it overwrote (from $BACKUP_DIR):"; list_block "${restorefiles[@]}"; }
    [[ ${#remove[@]} -gt 0 ]]       && { n=$((n + 1)); echo "    $n. Purge ${#remove[@]} package(s) it installed (incl. dependencies it pulled in):"; list_block "${remove[@]}"; }
    [[ ${#restore[@]} -gt 0 ]]      && { n=$((n + 1)); echo "    $n. Return ${#restore[@]} package(s) it upgraded/removed to their previous version:"; list_block "${restore[@]}"; }
    [[ ${#dkms_k[@]} -gt 0 ]]       && { n=$((n + 1)); echo "    $n. Rebuild the remaining nvidia / nvidia-fs DKMS modules (they were rebuilt against OFED) for kernel(s):"; list_block "${dkms_k[@]}"; }
    [[ $grub -eq 1 ]]               && { n=$((n + 1)); echo "    $n. update-grub (kernel cmdline change removed)"; }
    [[ ${#initrd_k[@]} -gt 0 ]]     && { n=$((n + 1)); echo "    $n. update-initramfs -u for kernel(s) below (so their initramfs no longer has OFED's modules):"; list_block "${initrd_k[@]}"; }
    [[ ${#gone_k[@]} -gt 0 ]]       && echo "  (Kernel(s) no longer installed, nothing to redo for them: $(printf '%s\n' "${gone_k[@]}" | sort -u | paste -sd' '))"
    [[ ${#dirs[@]} -gt 0 ]]         && { n=$((n + 1)); echo "    $n. Delete the source/build directory it created:"; list_block "${dirs[@]}"; }
    if [[ ${#keepfiles[@]} -gt 0 ]]; then
        echo "  ${Y}Kept${N} (changed by hand after this script wrote them; remove or restore yourself):"
        list_block "${keepfiles[@]}"
        [[ -n $(for f in "${keepfiles[@]}"; do [[ ${FKIND[$f]} == FILE_REPLACED ]] && echo x; done) ]] \
            && echo "          originals are in $BACKUP_DIR"
    fi
    if [[ $n -eq 0 ]]; then
        echo; echo "${G}Nothing left to undo.${N}"
        [[ $DRY_RUN -eq 0 ]] && mv "$STATE" "$STATE.undone-$(date +%Y%m%d%H%M%S)"
        exit 0
    fi

    # Never take anything else with it: if apt would remove a package this script didn't
    # install (e.g. something installed later that depends on one of them), stop here.
    local args=() avail_restore=() unexpected=()
    for p in "${restore[@]}"; do repo_has_version "${p%%=*}" "${p#*=}" && avail_restore+=("$p"); done
    args=("${avail_restore[@]}")
    for p in "${remove[@]}"; do args+=("$p-"); done
    if [[ ${#args[@]} -gt 0 ]]; then
        mapfile -t unexpected < <(apt_sim_removals "${args[@]}" | grep -vxF -f <(printf '%s\n' "${remove[@]}" "" | native_names) || true)
        if [[ ${#unexpected[@]} -gt 0 ]]; then
            echo
            echo "${R}✘ apt would also remove package(s) this script did not install:${N}"
            list_block "${unexpected[@]}"
            die "Not uninstalling. Remove or keep those yourself first (they depend on packages this script installed), then re-run."
        fi
    fi
    [[ $DRY_RUN -eq 1 ]] && { echo; echo "Dry run: nothing changed."; exit 0; }
    if [[ $ASSUME_YES -eq 0 ]]; then
        [[ -t 0 ]] || die "No terminal to confirm on: re-run with --yes to apply, or --dry-run"
        echo
        read -r -p "Undo these changes? [y/N] " ans
        [[ $ans =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Aborted: nothing changed."; exit 1; }
    fi

    PHASE=apply
    set -E
    trap 'echo "${R}✘ Failed (exit $?) at line $LINENO: $BASH_COMMAND${N}" >&2' ERR
    for p in "${svcs[@]}"; do systemctl disable "$p" >/dev/null 2>&1 || warn "Could not disable $p"; done
    [[ ${#unhold[@]} -gt 0 ]] && apt-mark unhold "${unhold[@]}" >/dev/null
    # cuda-keyring owns the CUDA repo list: drop it with the other repo files, before apt-get update
    local keep=()
    for p in "${remove[@]}"; do
        if [[ $p == cuda-keyring ]]; then dpkg --purge cuda-keyring >/dev/null; else keep+=("$p"); fi
    done
    remove=("${keep[@]}")
    for f in "${rmfiles[@]}"; do rm -f -- "$f"; done
    for f in "${restorefiles[@]}"; do
        if [[ -e $BACKUP_DIR$f || -L $BACKUP_DIR$f ]]; then cp -a -- "$BACKUP_DIR$f" "$f"; else warn "No backup of $f found"; fi
    done
    ok "services, holds and files undone"
    apt-get update -qq || warn "apt-get update reported errors"

    # With the CUDA/DOCA repos gone, previous versions come from Ubuntu's archive. If the exact
    # old version is no longer published, use the newest one that is.
    args=()
    for p in "${restore[@]}"; do
        local name=${p%%=*} ver=${p#*=} alt
        if repo_has_version "$name" "$ver"; then
            args+=("$p")
        else
            alt=$(apt-cache madison "$name" 2>/dev/null | awk -F'|' 'NR == 1 {gsub(/ /, "", $2); print $2}')
            if [[ -n $alt ]]; then
                args+=("$name=$alt"); warn "$name $ver is no longer in any repo: installing $alt instead"
            else
                warn "$name: no version available from the remaining repos; left as is"
            fi
        fi
    done
    for p in "${remove[@]}"; do args+=("$p-"); done
    if [[ ${#args[@]} -gt 0 ]]; then
        mapfile -t unexpected < <(apt_sim_removals "${args[@]}" | grep -vxF -f <(printf '%s\n' "${remove[@]}" "" | native_names) || true)
        [[ ${#unexpected[@]} -eq 0 ]] || { list_block "${unexpected[@]}"; die "apt would also remove the package(s) above, which this script did not install: stopping. Files and repos are already undone; packages are unchanged"; }
        apt-get install -y --purge --allow-downgrades --allow-change-held-packages "${args[@]}"
        ok "packages removed / restored"
    fi
    local mod mv
    for k in "${dkms_k[@]}"; do
        for mod in nvidia nvidia-fs; do
            while read -r mv; do
                [[ -n $mv ]] || continue
                info "dkms build --force + install --force $mod/$mv -k $k"
                dkms_rebuild "$mod/$mv" "$k" || warn "DKMS rebuild of $mod/$mv for $k failed"
            done < <(dkms_versions "$mod" "$k")
        done
    done
    [[ $grub -eq 1 ]] && update-grub
    if command -v update-initramfs >/dev/null; then
        for k in "${initrd_k[@]}"; do update-initramfs -u -k "$k" || warn "update-initramfs for $k failed"; done
    elif [[ ${#initrd_k[@]} -gt 0 ]]; then
        warn "update-initramfs not found: regenerate the initramfs for ${initrd_k[*]} yourself"
    fi
    for d in "${dirs[@]}"; do rm -rf -- "$d"; done
    trap - ERR

    local ts; ts=$(date +%Y%m%d%H%M%S)
    mv "$STATE" "$STATE.undone-$ts"
    rm -f "$STATE_DIR"/peermem-built-*
    [[ -d $BACKUP_DIR ]] && mv "$BACKUP_DIR" "$BACKUP_DIR.undone-$ts"
    step "Done"
    for w in "${WARNINGS[@]}"; do echo "    ${Y}!${N} $w"; done
    info "Record kept as $STATE.undone-$ts"
    echo "    ${B}Reboot${N} so the kernel modules match what is installed now."
}

if [[ $UNINSTALL -eq 1 ]]; then
    PHASE=uninstall
    do_uninstall
    exit 0
fi

# ================================================================ DETECT ===
# Each section decides whether an action is needed and adds it to the plan.

# ---- 1. base packages
BASE_PKGS=(ca-certificates curl gnupg wget git build-essential dkms "linux-headers-$KVER"
           autoconf automake libtool pkg-config pciutils iproute2 python3 numactl mokutil kmod
           zstd xz-utils binutils)   # (the last three: reading compressed kernel modules' symbol versions)
mapfile -t BASE_MISSING < <(missing_pkgs "${BASE_PKGS[@]}")
if [[ ${#BASE_MISSING[@]} -gt 0 ]]; then
    plan "apt install ${BASE_MISSING[*]}" do_base
else
    have "Base tools and linux-headers-$KVER"
fi

# ---- CUDA toolkit version to use
# Highest CUDA the loaded driver supports ("CUDA Version: 12.4" in nvidia-smi), if a driver is loaded
DRV_CUDA=$(nvidia-smi 2>/dev/null | grep -oE 'CUDA Version: [0-9]+\.[0-9]+' | awk '{print $3}' | head -1 || true)
if [[ $CUDA_VERSION == auto ]]; then
    CUDA_VERSION=$(installed_matching 'cuda-toolkit-*' | grep -E '^cuda-toolkit-[0-9]+-[0-9]+$' | sed 's/^cuda-toolkit-//' | sort -V | tail -1 || true)
    if [[ -z $CUDA_VERSION ]]; then
        CUDA_VERSION=$CUDA_DEFAULT
        # Only the major version matters: CUDA minor version compatibility lets e.g. a 13.1
        # toolkit run on a driver that reports 13.0. A newer *major* version doesn't run.
        if [[ -n $DRV_CUDA ]] && (( ${DRV_CUDA%%.*} < ${CUDA_DEFAULT%%-*} )); then
            if [[ ${DRV_CUDA%%.*} == 12 ]]; then
                CUDA_VERSION=12-9   # last 12.x release; runs on any 12.x driver
                warn "Installed driver only supports CUDA 12.x ($DRV_CUDA): using CUDA 12.9 instead of ${CUDA_DEFAULT/-/.}"
            else
                warn "Installed driver only supports CUDA $DRV_CUDA, too old for this script's CUDA packages: upgrade the driver (--driver-branch) or pass --cuda"
            fi
        fi
    fi
fi
if [[ -n $DRV_CUDA ]] && (( ${CUDA_VERSION%%-*} > ${DRV_CUDA%%.*} )); then
    warn "CUDA ${CUDA_VERSION/-/.} needs a driver for CUDA ${CUDA_VERSION%%-*}.x; the installed one supports up to $DRV_CUDA, so tools will fail with 'driver version is insufficient'. Upgrade the driver or pick --cuda ${DRV_CUDA/./-}"
fi
CUDA_DOT=${CUDA_VERSION/-/.}
CUDA_HOME=/usr/local/cuda-$CUDA_DOT

# ---- 2. OFED
OFED_PRESENT=0 OFED_PLANNED=0
# DOCA >= 3.x may not ship ofed_info, so also look at the packages / OFED kernel sources
if command -v ofed_info >/dev/null 2>&1; then
    OFED_PRESENT=1
    have "OFED: $(ofed_info -s 2>/dev/null | tr -d ':')"
elif pkg_installed doca-ofed || pkg_installed mlnx-ofed-kernel-dkms || [[ -d /usr/src/ofa_kernel ]]; then
    OFED_PRESENT=1
    if pkg_installed doca-ofed; then have "OFED: doca-ofed $(pkg_version doca-ofed)"
    elif pkg_installed mlnx-ofed-kernel-utils; then have "OFED: mlnx-ofed-kernel-utils $(pkg_version mlnx-ofed-kernel-utils)"
    else have "OFED: kernel sources in /usr/src/ofa_kernel"; fi
elif [[ $DO_OFED -eq 1 ]]; then
    OFED_PLANNED=1
    plan "Add DOCA apt repo ($DOCA_URL, pinned like the CUDA repo) and apt install doca-ofed (DKMS-builds mlx5/ib_core for $KVER; replaces inbox rdma-core)" do_ofed
    warn "DOCA-OFED is built for kernel $KVER: a later kernel upgrade outside DOCA $DOCA_REPO's support matrix leaves the NIC without a driver after reboot. Consider 'apt-mark hold' on the kernel metapackage (e.g. linux-generic) and upgrade kernel + DOCA together"
    command -v weka >/dev/null 2>&1 && warn "Weka client present: check this DOCA/OFED version is in Weka's supported OFED list before applying; it replaces the mlx5 stack Weka uses"
fi

# ---- RDMA userspace + headers (needed by perftest / gdr-verify builds)
RDMA_PKGS=(rdma-core ibverbs-utils infiniband-diags libibverbs-dev librdmacm-dev libibumad-dev libpci-dev)
mapfile -t RDMA_MISSING < <(missing_pkgs "${RDMA_PKGS[@]}")
if [[ ${#RDMA_MISSING[@]} -gt 0 ]]; then
    plan "apt install ${RDMA_MISSING[*]}$([[ $OFED_PLANNED -eq 1 || -f /etc/apt/sources.list.d/doca.list ]] && echo ' (from the DOCA repo)')" do_rdma
else
    have "rdma-core, verbs utils and dev headers"
fi

# ---- 3. NVIDIA driver
DRIVER_PLANNED=0
# How the nvidia kernel module for this kernel was built decides whether nvidia_peermem can use
# OFED's peer-memory API: DKMS builds can be rebuilt against OFED; Ubuntu's prebuilt
# linux-modules-nvidia-* and .run installs without --dkms can't be rebuilt by this script.
DRV_KO=$(modinfo -k "$KVER" -F filename nvidia 2>/dev/null | head -1 || true)
DRV_KO_PKG=""
[[ -n $DRV_KO ]] && DRV_KO_PKG=$(dpkg -S "$DRV_KO" 2>/dev/null | head -1 | cut -d: -f1 || true)
DRV_VER=$(modinfo -k "$KVER" -F version nvidia 2>/dev/null | head -1 || true)
[[ -z $DRV_VER ]] && DRV_VER=$(dkms status nvidia 2>/dev/null | sed -nE 's|^nvidia/([0-9.]+).*|\1|p' | head -1 || true)
DRV_LIC=$(modinfo -k "$KVER" -F license nvidia 2>/dev/null | head -1 || true)
DRV_KIND=""   # "open" or "proprietary"
[[ -n $DRV_LIC ]] && { [[ $DRV_LIC == *MIT* ]] && DRV_KIND=open || DRV_KIND=proprietary; }
DRV_DKMS=""
if dkms status nvidia 2>/dev/null | grep -q "$KVER" || [[ $DRV_KO == */updates/dkms/* ]]; then
    DRV_DKMS=$(installed_matching 'nvidia-dkms-*' | head -1 || true)
    DRV_DKMS=${DRV_DKMS:-nvidia DKMS module}
fi
mapfile -t PREBUILT < <(installed_matching 'linux-modules-nvidia-*')
PEERMEM_OK=0
PEERMEM_SYMVERS_BAD=0 PEERMEM_STALE_WHY="" PEERMEM_SYMVERS_DETAIL=""
[[ -d /sys/module/nvidia_peermem ]] && PEERMEM_OK=1
OFED_ANY=$(( OFED_PRESENT || OFED_PLANNED ))

if [[ -n $DRV_DKMS ]]; then
    have "NVIDIA driver ${DRV_VER:-?} ($DRV_DKMS, DKMS-built${DRV_KIND:+, $DRV_KIND modules})"
    [[ $DRV_KIND == proprietary ]] && warn "Proprietary NVIDIA kernel modules: DMA-BUF needs the open ones (nvidia_peermem still works). Not changed by this script"
elif [[ -n $DRV_KO || -r /proc/driver/nvidia/version ]] || command -v nvidia-smi >/dev/null 2>&1; then
    if [[ $DRV_KO_PKG == linux-modules-nvidia-* || ${#PREBUILT[@]} -gt 0 ]]; then
        src="Ubuntu prebuilt modules (${DRV_KO_PKG:-${PREBUILT[*]}})"
        fix="Switch to the DKMS build of the same branch first (apt install nvidia-dkms-<branch>-server-open), then remove the linux-modules-nvidia-* package; purging first can remove the driver metapackage"
    elif [[ -n $DRV_KO_PKG ]]; then
        src="package $DRV_KO_PKG, not DKMS"
        fix="Reinstall that package after OFED so its modules are rebuilt against OFED"
    else
        src="no package owns ${DRV_KO:-the module}: probably NVIDIA's .run installer"
        fix="Re-run the same .run installer after OFED is installed (with --dkms so kernel updates rebuild it), or uninstall it (nvidia-uninstall) and let this script install the packaged DKMS driver"
    fi
    have "NVIDIA driver ${DRV_VER:-$(sed -n 's/.*Kernel Module *\([0-9.]*\).*/\1/p' /proc/driver/nvidia/version 2>/dev/null)} ($src${DRV_KIND:+, $DRV_KIND modules})"
    if [[ $OFED_ANY -eq 0 ]]; then
        :   # no OFED: nvidia_peermem isn't usable anyway, DMA-BUF doesn't care how the driver was built
    elif [[ $PEERMEM_OK -eq 1 && $OFED_PLANNED -eq 0 ]]; then
        have "nvidia_peermem loaded (works with this driver build)"
    elif [[ $OFED_PLANNED -eq 1 ]]; then
        warn "The driver ($src) is not DKMS-built, so this script can't rebuild it against the OFED it is about to install, and nvidia_peermem will fail with 'Invalid argument'. $fix"
    else
        warn "nvidia_peermem isn't loaded and the driver ($src) is not DKMS-built. If 'modprobe nvidia_peermem' fails with 'Invalid argument', it was built before/without OFED. $fix"
    fi
elif [[ $DO_DRIVER -eq 1 ]]; then
    DRIVER_PLANNED=1
    if (( DRIVER_BRANCH >= 590 )); then
        plan "apt install nvidia-driver-pinning-$DRIVER_BRANCH nvidia-open (driver $DRIVER_BRANCH, open modules, DKMS) and hold it" do_driver
    else
        plan "apt install nvidia-open-$DRIVER_BRANCH (driver $DRIVER_BRANCH, open modules, DKMS) and hold it" do_driver
    fi
fi

# ---- 4. CUDA + GDS
CUDA_PKGS=()
if [[ $DO_CUDA -eq 1 ]]; then
    pkg_installed "cuda-toolkit-$CUDA_VERSION" && have "cuda-toolkit-$CUDA_VERSION" || CUDA_PKGS+=("cuda-toolkit-$CUDA_VERSION")
    pkg_installed "nvidia-gds-$CUDA_VERSION" && have "nvidia-gds-$CUDA_VERSION (libcufile, gdsio, gdscheck, nvidia-fs)" \
        || CUDA_PKGS+=("nvidia-gds-$CUDA_VERSION")
    [[ ${#CUDA_PKGS[@]} -gt 0 ]] && plan "apt install ${CUDA_PKGS[*]} (pulls in nvidia-fs-dkms) and hold nvidia-fs" do_cuda
    if [[ ! -f /etc/profile.d/cuda.sh ]]; then
        plan "Write /etc/profile.d/cuda.sh (CUDA_HOME, PATH += cuda/bin, gds/tools)" do_cuda_profile
    fi
fi
[[ -d $CUDA_HOME ]] || [[ ${#CUDA_PKGS[@]} -gt 0 ]] || CUDA_HOME=/usr/local/cuda

# ---- NVIDIA CUDA apt repo: only if something comes from it
NEED_CUDA_REPO=0
[[ $DRIVER_PLANNED -eq 1 || ${#CUDA_PKGS[@]} -gt 0 ]] && NEED_CUDA_REPO=1
[[ $DO_NCCL -eq 1 ]] && ! pkg_installed libnccl-dev && NEED_CUDA_REPO=1
if [[ $NEED_CUDA_REPO -eq 1 ]]; then
    if pkg_installed cuda-keyring && [[ -f /etc/apt/preferences.d/cuda-repository-pin-600 ]]; then
        have "NVIDIA CUDA apt repo"
    else
        # right after the base packages (needs curl), before anything installed from it
        at=0
        [[ ${PLAN_FN[0]:-} == do_base ]] && at=1
        PLAN_DESC=("${PLAN_DESC[@]:0:at}" "Add NVIDIA CUDA apt repo (cuda-keyring) + pin file /etc/apt/preferences.d/cuda-repository-pin-600" "${PLAN_DESC[@]:at}")
        PLAN_FN=("${PLAN_FN[@]:0:at}" do_cuda_repo "${PLAN_FN[@]:at}")
    fi
fi

# ---- Broken half-configured state from a failed OFED DKMS build: either mlnx-ofed-kernel-dkms itself,
# or (more usually) a kernel headers/image package whose DKMS hook failed to build OFED for that
# newer kernel during an upgrade. apt keeps reporting errors until it's resolved.
OFED_DKMS_STATE=$(dpkg-query -W -f='${db:Status-Status}' mlnx-ofed-kernel-dkms 2>/dev/null || true)
mapfile -t BROKEN_K < <({ dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'linux-headers-*' 'linux-image-*' 2>/dev/null || true; } \
    | awk '$1 == "half-configured" || $1 == "unpacked" || $1 == "triggers-awaited" {print $2}')
if [[ ${#BROKEN_K[@]} -gt 0 || ( -n $OFED_DKMS_STATE && $OFED_DKMS_STATE =~ ^(half-configured|unpacked|half-installed)$ ) ]]; then
    # kernels whose OFED DKMS build isn't installed (other than the running one)
    mapfile -t failk < <(dkms status mlnx-ofed-kernel 2>/dev/null | grep -v ': installed' | sed -nE 's|^[^,]+, ([^,]+),.*|\1|p' | grep -vxF "$KVER" | sort -u || true)
    for p in "${BROKEN_K[@]}"; do
        k=${p#linux-headers-}; k=${k#linux-image-unsigned-}; k=${k#linux-image-}
        [[ $k =~ ^[0-9] && $k != "$KVER" && " ${failk[*]} " != *" $k "* ]] && failk+=("$k")
    done
    warn "Packages left half-configured (${BROKEN_K[*]:-mlnx-ofed-kernel-dkms ($OFED_DKMS_STATE)}): OFED's DKMS build failed for kernel(s) ${failk[*]:-(see dkms status)}, so apt keeps reporting errors"
    if [[ ${#failk[@]} -gt 0 && $KEEP_OTHER_HEADERS -eq 0 ]]; then
        hk=()
        for k in "${failk[@]}"; do
            [[ -n $(dpkg-query -W -f='${db:Status-Status}' "linux-headers-$k" 2>/dev/null || true) ]] && hk+=("linux-headers-$k")
        done
        [[ ${#hk[@]} -gt 0 ]] && plan_header_removal "OFED's build failed for them" "${hk[@]}"
    fi
    plan "dpkg --configure -a (finish configuring the packages left half-configured)" do_dpkg_configure
    REPAIR_FIRST=1
fi

# ---- OFED installed but nvidia_peermem not loaded: is the loaded RDMA stack OFED's?
if [[ $OFED_PRESENT -eq 1 && ! -d /sys/module/nvidia_peermem ]]; then
    ofed_diagnose
    case $OFED_DIAG in
        missing)
            warn "$OFED_DIAG_MSG"
            if dkms status mlnx-ofed-kernel 2>/dev/null | grep -q .; then
                plan "Build OFED's kernel modules for $KVER (dkms autoinstall), rebuild nvidia + nvidia-fs against them, update the initramfs (reboot afterwards)" do_ofed_kmods
            else
                OFED_UTILS_VER=$(pkg_version mlnx-ofed-kernel-utils || true)
                # Kernel-specific builds (mlnxofedinstall --add-kernel-support / doca-kernel-support) carry
                # ".kver.<kernel>": the repo's DKMS package has the plain version, and its dependency on
                # mlnx-ofed-kernel-utils is unversioned, so the installed userspace stays as it is.
                OFED_BUILT_FOR=""
                if [[ $OFED_UTILS_VER == *.kver.* ]]; then OFED_BUILT_FOR=${OFED_UTILS_VER##*.kver.}; OFED_UTILS_VER=${OFED_UTILS_VER%%.kver.*}; fi
                FIX_DOCA_REL="" FIX_DOCA_URL=""
                if [[ -n $OFED_UTILS_VER ]] && repo_has_version mlnx-ofed-kernel-dkms "$OFED_UTILS_VER"; then
                    repo_desc="from the already configured repo"
                else
                    find_doca_repo_for "${OFED_UTILS_VER:-none}"
                    if [[ -z $FIX_DOCA_REL && -z $OFED_UTILS_VER ]]; then FIX_DOCA_REL=$DOCA_REPO; fi
                    FIX_DOCA_URL=https://linux.mellanox.com/public/repo/doca/$FIX_DOCA_REL/ubuntu$VERSION_ID/x86_64/
                    repo_desc="adding the DOCA $FIX_DOCA_REL apt repo ($FIX_DOCA_URL)"
                fi
                if [[ -n $OFED_UTILS_VER && -z $FIX_DOCA_REL && $repo_desc != *configured* ]]; then
                    warn "No NVIDIA DOCA repo found with mlnx-ofed-kernel-dkms $OFED_UTILS_VER (your installed mlnx-ofed-kernel-utils version), so the kernel part can't be added at the same version. Tried: $(printf '%s; ' "${FIND_REPORT[@]}")${APT_PROXY:+(via apt proxy $APT_PROXY) }Pass --doca-repo <release> if you know which DOCA release your OFED came from"
                else
                    d="Install OFED's kernel part as DKMS, $repo_desc: apt install mlnx-ofed-kernel-dkms${OFED_UTILS_VER:+=$OFED_UTILS_VER (same version as your OFED userspace)}"
                    [[ -n $OFED_BUILT_FOR ]] && d+=" (your OFED is a build for kernel $OFED_BUILT_FOR only; the userspace packages stay as they are)"
                    pre=$(installed_matching 'mlnx-ofed-kernel-modules*' | paste -sd' ' || true)
                    [[ -n $pre ]] && d+=" replacing the prebuilt $pre"
                    pkg_installed mlnx-ofed-kernel-dkms && d+=" (reinstall)"
                    d+=", build it for $KVER, rebuild nvidia + nvidia-fs against it, update the initramfs (reboot afterwards)"
                    if [[ $KEEP_OTHER_HEADERS -eq 0 ]]; then
                        mapfile -t oh < <(other_kernel_headers)
                        [[ ${#oh[@]} -gt 0 ]] && plan_header_removal "an older OFED often doesn't build for newer kernels" "${oh[@]}"
                    fi
                    plan "$d" do_ofed_kmod_pkg
                fi
            fi ;;
        initramfs)
            warn "$OFED_DIAG_MSG"
            plan "update-initramfs -u -k $KVER so OFED's ib_core/mlx5 load at boot instead of the inbox ones (reboot afterwards)" do_initramfs ;;
        stale)
            warn "nvidia_peermem can't load yet: $OFED_DIAG_MSG"
            REBOOT_WHY="the loaded ib_core isn't the installed OFED one" ;;
        nosym)
            warn "nvidia_peermem can't load yet: $OFED_DIAG_MSG" ;;
        notloaded|ok) ;;
    esac
fi

# ---- DKMS rebuild against OFED
if [[ -n $DRV_DKMS && $OFED_PLANNED -eq 1 ]]; then
    FORCE_DKMS=1
    info_rebuild="OFED is being installed after the driver"
elif [[ -r /proc/driver/nvidia-fs/stats && $OFED_PRESENT -eq 1 ]] && grep -qi 'PeerDirect Supported: *False' /proc/driver/nvidia-fs/stats; then
    FORCE_DKMS=1
    info_rebuild="nvidia-fs was built without PeerDirect (built before OFED)"
elif [[ -n $DRV_DKMS && $OFED_PRESENT -eq 1 && ! -d /sys/module/nvidia_peermem && ${OFED_DIAG:-} == @(ok|notloaded) ]] && peermem_needs_rebuild; then
    # (missing: do_ofed_kmods already rebuilds the driver; stale/initramfs: the fix is a reboot/initramfs)
    FORCE_DKMS=1
    warn "nvidia_peermem $PEERMEM_STALE_WHY: the NVIDIA DKMS modules need rebuilding against OFED"
    info_rebuild="nvidia_peermem doesn't match OFED's ib_core"
else
    info_rebuild="requested with --rebuild-dkms"
fi
if [[ $FORCE_DKMS -eq 0 && ${PEERMEM_SYMVERS_BAD:-0} -eq 1 ]]; then
    warn "nvidia_peermem won't load and a rebuild won't fix it: $PEERMEM_SYMVERS_DETAIL. The OFED Module.symvers the NVIDIA build uses isn't from the installed OFED. Reinstall mlnx-ofed-kernel-dkms (it rewrites /usr/src/ofa_kernel), then re-run with --rebuild-dkms"
fi
[[ $FORCE_DKMS -eq 1 ]] && plan "Rebuild nvidia + nvidia-fs DKMS modules for $KVER against OFED ($info_rebuild)" do_dkms_rebuild
if [[ $OFED_PRESENT -eq 1 && ! -d /sys/module/nvidia_peermem && $PEERMEM_TRIAL_OK -eq 0 ]]; then
    peermem_report
fi

# ---- 5. NCCL
if [[ $DO_NCCL -eq 1 ]]; then
    if pkg_installed libnccl-dev; then
        have "NCCL $(pkg_version libnccl-dev)"
    else
        plan "apt install libnccl2 libnccl-dev (build matching CUDA $CUDA_DOT) and hold them" do_nccl
    fi
fi

# ---- 6. perftest with CUDA
if [[ $DO_PERFTEST -eq 1 ]]; then
    PT=""
    while read -r b; do perftest_has_cuda "$b" && { PT=$b; break; }; done < <(type -ap ib_write_bw 2>/dev/null)
    if [[ -n $PT ]]; then
        have "perftest with CUDA ($PT)"
        [[ $(command -v ib_write_bw) == "$PT" ]] || warn "First ib_write_bw on PATH is $(command -v ib_write_bw), which lacks --use_cuda; $PT has it"
    else
        plan "Build perftest $PERFTEST_REF with CUDA in $SRC_DIR/perftest, install to /usr/local/bin" do_perftest
    fi
fi

# ---- 7. nccl-tests
if [[ $DO_NCCL_TESTS -eq 1 ]]; then
    if command -v all_reduce_perf >/dev/null 2>&1; then
        have "nccl-tests ($(command -v all_reduce_perf))"
    else
        plan "Build nccl-tests $NCCL_TESTS_REF in $SRC_DIR/nccl-tests, symlink *_perf into /usr/local/bin" do_nccl_tests
    fi
fi

# ---- 8. host config
# cuFile (WekaFS GDS uses its userspace RDMA): rdma_dev_addr_list must list this node's RDMA NIC IPs
CUFILE_JSON=${CUFILE_ENV_PATH_JSON:-/etc/cufile.json}
CUFILE_PY=$SELF_DIR/tools/cufile-tool.py
# "<ip> <netdev> <rdma dev/port> <prefix len>" for each IPv4 address on the netdev of an ACTIVE RDMA
# port, or on a device stacked on it (VLAN, IPoIB child, bond: RoCE GIDs include those addresses)
rdma_ipv4s() {
    local dev ifc n u ip
    command -v rdma >/dev/null 2>&1 || return 0
    while read -r dev ifc; do
        n=("$ifc")
        for u in /sys/class/net/"$ifc"/upper_*; do [[ -e $u ]] && n+=("${u##*/upper_}"); done
        for ifc in "${n[@]}"; do
            while read -r ip; do [[ -n $ip ]] && echo "${ip%/*} $ifc $dev ${ip#*/}"; done \
                < <(ip -o -4 addr show dev "$ifc" scope global 2>/dev/null | awk '{print $4}')
        done
    done < <(rdma link show 2>/dev/null | awk '{s = ""; n = ""; for (i = 1; i < NF; i++) {if ($i == "state") s = $(i+1); if ($i == "netdev") n = $(i+1)} if (s == "ACTIVE" && n != "") print $2, n}')
}
# The Weka client's dataplane NICs, from "weka local resources" (local, no login needed), as
# "<netdev> <ip> <prefix len>" lines. In DPDK mode these IPs live in Weka, not on the OS netdev.
weka_nets() {
    local c
    command -v weka >/dev/null 2>&1 || return 0
    for c in $(timeout 30 weka local ps 2>/dev/null | awk 'NR > 1 && $2 == "Running" {print $1}'); do
        # Row tokens ending at or after the IPS header column are the IPs (the gateway column,
        # also IPv4, ends before it), then the netmask
        timeout 30 weka local resources -C "$c" 2>/dev/null | awk '
            /^NET DEVICE/ { col = index($0, " IPS ") + 1; next }
            col && NF == 0 { col = 0 }
            col { line = $0; pos = 0; ips = ""; mask = 32
                  while (match(line, /[^ ]+/)) {
                      t = substr(line, RSTART, RLENGTH); e = pos + RSTART + RLENGTH - 1
                      if (e >= col) {
                          if (ips == "" && t ~ /^[0-9]+(\.[0-9]+){3}(,[0-9]+(\.[0-9]+){3})*$/) ips = t
                          else if (ips != "" && t ~ /^[0-9]+$/) { mask = t; break }
                      }
                      pos += RSTART + RLENGTH - 1; line = substr(line, RSTART + RLENGTH)
                  }
                  n = split(ips, a, ","); for (i = 1; i <= n; i++) print $1, a[i], mask }' || true
    done | sort -u
    return 0
}
# Weka backend IPv4 addresses from the wekafs mount sources (what df shows, e.g. "10.0.1.5,10.0.1.6/fs"),
# resolving host names
weka_backends() {
    local src h
    while read -r src; do
        [[ $src == */* ]] || continue   # a bare filesystem name (local client mount) names no backend
        src=${src%%/*}
        for h in ${src//[,+]/ }; do
            if [[ $h =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then echo "$h"
            else getent ahostsv4 "$h" 2>/dev/null | awk '{print $1; exit}' || true; fi
        done
    done < <(awk '$3 == "wekafs" {print $1}' /proc/mounts 2>/dev/null) | sort -u
    return 0
}
# same_net IP1 IP2 PREFIXLEN
same_net() {
    awk -v a="$1" -v b="$2" -v p="$3" 'function n(x,  o) { split(x, o, "."); return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
        BEGIN { m = 2 ^ (32 - p); exit !(int(n(a) / m) == int(n(b) / m)) }'
}
# Detected IPs for rdma_dev_addr_list: OS IPs on ACTIVE RDMA ports, preferring those on a Weka
# dataplane NIC, on the same network as a Weka dataplane IP, or on a Weka backend's network. Sets CUFILE_DETECTED (comma list)
# and CUFILE_DETECT_NOTE.
cufile_detect() {
    local ip ifc dev pfx wif wip wpfx pick=()
    CUFILE_DETECTED="" CUFILE_DETECT_NOTE=""
    if [[ -n $WEKA_NETS$WEKA_BACKENDS ]]; then
        while read -r ip ifc dev pfx; do
            [[ -n $ip ]] || continue
            while read -r wif wip wpfx; do
                [[ -n $wif ]] || continue
                if [[ $wif == "$ifc" ]] || same_net "$ip" "$wip" "$wpfx"; then pick+=("$ip"); continue 2; fi
            done <<<"$WEKA_NETS"
            while read -r wip; do
                [[ -n $wip ]] && same_net "$ip" "$wip" "$pfx" && { pick+=("$ip"); continue 2; }
            done <<<"$WEKA_BACKENDS"
        done <<<"$RDMA_IPS"
        [[ ${#pick[@]} -gt 0 ]] && CUFILE_DETECT_NOTE="on Weka's networks"
    fi
    if [[ ${#pick[@]} -eq 0 ]]; then
        mapfile -t pick < <(awk 'NF {print $1}' <<<"$RDMA_IPS")
        [[ ${#pick[@]} -gt 0 && -n $WEKA_NETS$WEKA_BACKENDS ]] && CUFILE_DETECT_NOTE="none on Weka's networks, so all RDMA NIC IPs"
    fi
    CUFILE_DETECTED=$(printf '%s\n' "${pick[@]}" | awk 'NF && !s[$0]++' | paste -sd,)
}
# Why nothing was detected, naming the Weka NICs that have no OS address
cufile_none_why() {
    local wif wip wpfx out=()
    while read -r wif wip wpfx; do
        [[ -n $wif ]] || continue
        awk -v i="$wif" '$2 == i {x = 1} END {exit !x}' <<<"$RDMA_IPS" || out+=("$wif (Weka: $wip/$wpfx)")
    done <<<"$WEKA_NETS"
    if [[ ${#out[@]} -gt 0 ]]; then
        echo "no IPv4 address in the OS on Weka's dataplane NICs ${out[*]}: in DPDK mode those IPs exist only inside Weka, and cuFile finds its RDMA NICs by OS address. Give each NIC an OS address on Weka's data network (netplan), then re-run, or pass --cufile-addrs A,B"
    else
        echo "no IPv4 address on an ACTIVE RDMA port found${WEKA_BACKENDS:+ (Weka backends: $(paste -sd' ' <<<"$WEKA_BACKENDS"))}. Configure the NIC IPs, or pass --cufile-addrs A,B"
    fi
}
# "ip (netdev rdma-dev/port), ..." for comma-separated IPs
cufile_describe() {
    local ip l out=()
    for ip in ${1//,/ }; do
        l=$(awk -v ip="$ip" '$1 == ip {print $2, $3; exit}' <<<"$RDMA_IPS")
        out+=("$ip${l:+ ($l)}")
    done
    local IFS=,; echo "${out[*]}" | sed 's/,/, /g'
}
# What cufile.json needs: sets CUFILE_SET (args for cufile-tool.py set) and CUFILE_WHY
cufile_wanted() {
    local cfg cur ip bad=() want
    CUFILE_SET=() CUFILE_WHY=() CUFILE_DETECT_NOTE=""
    cfg=$(python3 "$CUFILE_PY" show "$CUFILE_JSON" 2>&1) || { CUFILE_WHY=("can't parse $CUFILE_JSON: ${cfg#ERROR=}"); return 1; }
    cur=$(sed -n 's/^rdma_dev_addr_list=//p' <<<"$cfg")
    for ip in ${cur//,/ }; do
        awk -v ip="$ip" '$1 == ip {x = 1} END {exit !x}' <<<"$RDMA_IPS" || bad+=("$ip")
    done
    if [[ -n $CUFILE_ADDRS ]]; then
        want=$CUFILE_ADDRS
    elif [[ -n $cur && ${#bad[@]} -gt 0 && $(wc -w <<<"${cur//,/ }") -gt ${#bad[@]} ]]; then
        # keep a hand-picked list (e.g. per-GPU NICs): only drop the entries that aren't usable
        want=$(for ip in ${cur//,/ }; do [[ " ${bad[*]} " == *" $ip "* ]] || echo "$ip"; done | paste -sd,)
    elif [[ -z $cur || ${#bad[@]} -gt 0 ]]; then
        cufile_detect
        want=$CUFILE_DETECTED
    else
        want=$cur
    fi
    if [[ $want != "$cur" && -n $want ]]; then
        CUFILE_SET+=("addrs=$want")
        CUFILE_WHY+=("rdma_dev_addr_list=[$(cufile_describe "$want")]${CUFILE_DETECT_NOTE:+ ($CUFILE_DETECT_NOTE)} (was [${cur//,/, }]${bad:+; not on an ACTIVE RDMA port: ${bad[*]}})")
    fi
    if [[ $(sed -n 's/^weka_rdma_write_support=//p' <<<"$cfg") != true ]]; then
        CUFILE_SET+=(weka_write=true)
        CUFILE_WHY+=("fs.weka.rdma_write_support=true (GPU-direct writes to WekaFS)")
    fi
    CUFILE_CUR=$cur CUFILE_WANT=$want
}
MODS=()
[[ $DO_OFED -eq 1 || $OFED_PRESENT -eq 1 ]] && MODS+=(nvidia_peermem)
MODS+=(nvidia-fs)
MODS_CONTENT=$(printf '%s\n' "${MODS[@]}")
MEMLOCK_CONTENT=$'# Added by gpu-direct-tests/install-deps.sh: RDMA/cuFile memory registration\n*   -   memlock   unlimited\nroot   -   memlock   unlimited'
if [[ $DO_HOSTCFG -eq 1 ]]; then
    if [[ -f /etc/modules-load.d/gpudirect.conf && $(cat /etc/modules-load.d/gpudirect.conf) == "$MODS_CONTENT" ]]; then
        have "/etc/modules-load.d/gpudirect.conf"
    else
        plan "Write /etc/modules-load.d/gpudirect.conf: load ${MODS[*]} at boot" do_modules_load
    fi
    if grep -rqsE '^\s*\*\s+(-|hard)\s+memlock\s+unlimited' /etc/security/limits.conf /etc/security/limits.d/; then
        have "memlock unlimited in /etc/security/limits*"
    else
        plan "Write /etc/security/limits.d/90-memlock.conf: memlock unlimited (new logins)" do_memlock
    fi
    if systemctl is-enabled nvidia-persistenced >/dev/null 2>&1; then
        have "nvidia-persistenced enabled"
    elif [[ $DRIVER_PLANNED -eq 1 || -n $DRV_DKMS ]] || systemctl list-unit-files nvidia-persistenced.service 2>/dev/null | grep -q nvidia-persistenced; then
        plan "Enable nvidia-persistenced at boot" do_persistenced
    fi
fi
if [[ $DO_CUFILE -eq 1 ]]; then
    RDMA_IPS=$(rdma_ipv4s) WEKA_NETS=$(weka_nets) WEKA_BACKENDS=$(weka_backends)
    if [[ ! -f $CUFILE_JSON ]]; then
        # installed by libcufile (nvidia-gds): configure it after that install
        if [[ " ${CUDA_PKGS[*]} " == *" nvidia-gds-"* ]]; then
            plan "Set rdma_dev_addr_list and fs.weka.rdma_write_support in $CUFILE_JSON (after GDS install)" do_cufile
        else
            warn "$CUFILE_JSON not found (installed by nvidia-gds; set CUFILE_ENV_PATH_JSON if it lives elsewhere)"
        fi
    elif ! cufile_wanted; then
        warn "${CUFILE_WHY[*]}"
    else
        if [[ -z $CUFILE_WANT ]]; then
            warn "cufile.json rdma_dev_addr_list${CUFILE_CUR:+ (has ${CUFILE_CUR//,/ }, not on an ACTIVE RDMA port)}: $(cufile_none_why)"
        fi
        if [[ ${#CUFILE_SET[@]} -gt 0 ]]; then
            plan "Edit $CUFILE_JSON: $(printf '%s; ' "${CUFILE_WHY[@]}" | sed 's/; $//')" do_cufile
        else
            have "$CUFILE_JSON: rdma_dev_addr_list=[${CUFILE_CUR//,/, }], fs.weka.rdma_write_support=true"
        fi
    fi
fi
if [[ $DO_IOMMU_PT -eq 1 ]]; then
    if grep -qsE '^GRUB_CMDLINE_LINUX_DEFAULT=.*iommu=pt' /etc/default/grub /etc/default/grub.d/*.cfg; then
        have "iommu=pt in the GRUB config"
    else
        plan "Write /etc/default/grub.d/99-gpudirect-iommu.cfg (appends iommu=pt to the kernel cmdline) and run update-grub" do_iommu_pt
    fi
fi

# ---- Platform: IOMMU mode and ACS for GPUs / RDMA NICs (checked, not changed)
# Found by PCI vendor/class so this works before the driver is installed:
# NVIDIA (0x10de) display/3D controllers, Mellanox (0x15b3) network/IB controllers incl. VFs.
PCI_DEVS=()
for d in /sys/bus/pci/devices/*; do
    ven=$(<"$d/vendor") cls=$(<"$d/class")
    if [[ $ven == 0x10de && $cls == 0x03* ]]; then PCI_DEVS+=("GPU@${d##*/}")
    elif [[ $ven == 0x15b3 && $cls == 0x02* ]]; then PCI_DEVS+=("NIC@${d##*/}"); fi
done
IS_VM=0
[[ $(systemd-detect-virt --vm 2>/dev/null || true) =~ ^(none|)$ ]] || IS_VM=1
IOMMU_BAD=()
if [[ ${#PCI_DEVS[@]} -eq 0 ]]; then
    pwarn "No NVIDIA GPU or Mellanox NIC found on the PCI bus: IOMMU/ACS checks skipped"
else
    modes=()
    for item in "${PCI_DEVS[@]}"; do
        bdf=${item#*@}
        if [[ -e /sys/bus/pci/devices/$bdf/iommu_group ]]; then
            t=$(cat "/sys/bus/pci/devices/$bdf/iommu_group/type" 2>/dev/null || echo unknown)
        else
            t=off
        fi
        modes+=("$t")
        [[ $t == DMA* ]] && IOMMU_BAD+=("$item")
    done
    if [[ ${#IOMMU_BAD[@]} -eq 0 ]]; then
        have "IOMMU off or passthrough for GPUs/NICs ($(printf '%s\n' "${modes[@]}" | sort -u | xargs))"
    elif grep -qw 'iommu=pt' /proc/cmdline; then
        pwarn "IOMMU translating DMA for ${IOMMU_BAD[*]} despite iommu=pt on the cmdline: check BIOS / driver options"
    elif [[ $DO_IOMMU_PT -eq 1 ]] || grep -qsE '^GRUB_CMDLINE_LINUX_DEFAULT=.*iommu=pt' /etc/default/grub /etc/default/grub.d/*.cfg; then
        pwarn "IOMMU translating DMA for ${IOMMU_BAD[*]}: iommu=pt is (or will be) in /etc/default/grub and takes effect after reboot"
    else
        pwarn "IOMMU translating DMA for ${IOMMU_BAD[*]}: GDS/GDR need it off or in passthrough. Re-run with --iommu-pt to add iommu=pt to the kernel cmdline"
    fi

    if [[ $IS_VM -eq 1 ]]; then
        pwarn "Running in a VM: ACS has to be checked on the hypervisor (see docs/blockers.md#virtual-machines)"
    elif [[ $EUID -ne 0 ]]; then
        pwarn "ACS check needs root (lspci capabilities): run without --dry-run or with sudo"
    elif ! command -v lspci >/dev/null; then
        pwarn "ACS not checked: lspci not installed yet (pciutils is in the plan); re-run after installing"
    else
        bridges=() acs_on=()
        for item in "${PCI_DEVS[@]}"; do
            mapfile -t -O "${#bridges[@]}" bridges < <(readlink -f "/sys/bus/pci/devices/${item#*@}" |
                grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]' | head -n -1)
        done
        for br in $(printf '%s\n' "${bridges[@]}" | sort -u); do
            out=$(lspci -vvv -s "$br" 2>/dev/null)
            grep -q 'Downstream Port' <<<"$out" || continue
            grep -q 'ACSCtl:.*SrcValid+' <<<"$out" && acs_on+=("$br")
        done
        if [[ ${#acs_on[@]} -gt 0 ]]; then
            pwarn "ACS enabled on PCIe switch port(s) above GPUs/NICs: ${acs_on[*]}. Disable it in BIOS, or with setpci at each boot (docs/blockers.md#acs). Not changed by this script"
        else
            have "ACS not redirecting P2P on PCIe switch ports above GPUs/NICs"
        fi
    fi
fi

# Repairs of a half-configured dpkg state first: apt refuses to install anything until then
if [[ ${REPAIR_FIRST:-0} -eq 1 ]]; then plan_to_front do_purge_other_headers do_dpkg_configure; fi

# ================================================================== PLAN ===
step "Ubuntu $VERSION_ID, kernel $KVER, CUDA $CUDA_DOT, driver branch $DRIVER_BRANCH (if installed)"
if [[ ${#HAVE[@]} -gt 0 ]]; then
    echo "  Already in place (no change):"
    for h in "${HAVE[@]}"; do echo "    ${G}✔${N} $h"; done
fi
if [[ ${#PEERMEM_INFO[@]} -gt 0 ]]; then
    echo "  nvidia_peermem doesn't load:"
    for h in "${PEERMEM_INFO[@]}"; do echo "    $h"; done
fi
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
    echo "  Notes:"
    for w in "${WARNINGS[@]}"; do echo "    ${Y}!${N} $w"; done
fi
WARNINGS=()
if [[ ${#PLAN_DESC[@]} -eq 0 ]]; then
    echo
    if [[ -n $REBOOT_WHY ]]; then
        echo "${Y}Nothing to install, but reboot: $REBOOT_WHY (see the notes above).${N} Then re-run this script."
    elif [[ $OFED_PRESENT -eq 1 && -n ${DRV_VER:-} && ! -d /sys/module/nvidia_peermem && $PEERMEM_TRIAL_OK -eq 0 ]]; then
        echo "${Y}Nothing this script can change, but nvidia_peermem doesn't load: see the notes above.${N}"
    else
        echo "${G}Nothing to do: all dependencies are in place.${N}"
    fi
    exit 0
fi
echo; echo "  ${B}Planned changes:${N}"
for i in "${!PLAN_DESC[@]}"; do printf '    %2d. %s\n' $((i + 1)) "${PLAN_DESC[$i]}"; done
[[ $DRY_RUN -eq 1 ]] && { echo; echo "Dry run: nothing changed."; exit 0; }

if [[ $ASSUME_YES -eq 0 ]]; then
    [[ -t 0 ]] || die "No terminal to confirm on: re-run with --yes to apply, or --dry-run"
    echo
    read -r -p "Apply these changes? [y/N] " ans
    [[ $ans =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Aborted: nothing changed."; exit 1; }
fi

# ================================================================= APPLY ===
PHASE=apply
# set -e stops on any failing command; say where, instead of exiting silently (-E: also in functions)
set -E
trap 'echo "${R}✘ Failed (exit $?) at line $LINENO: $BASH_COMMAND${N}" >&2' ERR
APT_UPDATED=0
apt_update() { [[ $APT_UPDATED -eq 1 ]] || { apt-get update; APT_UPDATED=1; }; }

do_base() {
    apt_update
    apt_install "${BASE_MISSING[@]}" \
        || die "Base package install failed (is linux-headers-$KVER available? HWE/custom kernels need matching headers)"
}

do_cuda_repo() {
    # Record the pin before cuda-keyring is installed: the package may create the same file,
    # and its copy must not be taken for an original to restore on --uninstall.
    track_file /etc/apt/preferences.d/cuda-repository-pin-600
    if ! pkg_installed cuda-keyring; then
        local tmp; tmp=$(mktemp -d)
        dl -fsSL -o "$tmp/cuda-keyring.deb" "$CUDA_REPO/cuda-keyring_1.1-1_all.deb"
        dpkg -i "$tmp/cuda-keyring.deb"
        rm -rf "$tmp"
    fi
    # Prefer NVIDIA's repo over Ubuntu's for driver/CUDA packages (NVIDIA's standard pin file)
    dl -fsSL "$CUDA_REPO/cuda-ubuntu$UBU.pin" | write_file /etc/apt/preferences.d/cuda-repository-pin-600
    APT_UPDATED=0
}

add_doca_repo() {  # add_doca_repo URL [LIST_FILE] [KEYRING]
    local url=$1 list=${2:-/etc/apt/sources.list.d/doca.list}
    dl -fsSI "$url" >/dev/null || die "DOCA repo not found: $url (see --doca-repo)"
    # DOCA >= 3.3 repos are signed with a key shipped in the repo (doca_keyring.gpg);
    # older ones (e.g. latest-3.2-LTS) with the 2014 Mellanox key.
    local kr=${3:-/usr/share/keyrings/doca-archive-keyring.gpg} tmp
    tmp=$(mktemp)
    track_file "$kr"
    if dl -fsSL -o "$tmp" "${url}doca_keyring.gpg"; then
        if grep -q 'BEGIN PGP' "$tmp"; then gpg --dearmor --yes -o "$kr" "$tmp"; else install -m 644 "$tmp" "$kr"; fi
    else
        dl -fsSL https://linux.mellanox.com/public/repo/doca/GPG-KEY-Mellanox.pub | gpg --dearmor --yes -o "$kr"
    fi
    rm -f "$tmp"
    echo "deb [signed-by=$kr] $url ./" | write_file "$list"
    # The CUDA repo pin (600) would otherwise make its older copies of shared packages
    # (e.g. mft) beat DOCA's; equal priority lets the higher version win.
    printf 'Package: *\nPin: origin linux.mellanox.com\nPin-Priority: 600\n' | write_file /etc/apt/preferences.d/doca-repository-pin-600
    APT_UPDATED=0; apt_update
}

do_ofed() {
    add_doca_repo "$DOCA_URL"
    apt_install doca-ofed \
        || die "doca-ofed install failed (see apt output above). A DKMS build error usually means kernel $KVER isn't in this DOCA release's support matrix (logs under /var/lib/dkms/); a 'Hash Sum mismatch' is a repo-side problem: retry later or pick another --doca-repo"
    hold doca-ofed mlnx-ofed-kernel-dkms mlnx-ofed-kernel-utils
    NEED_REBOOT=1
    info "doca-ofed $(pkg_version doca-ofed)"
    # So the first boot loads OFED's ib_core/mlx5 rather than inbox copies from the old initramfs
    do_initramfs
}

do_purge_other_headers() {
    apt-get purge -y --allow-change-held-packages "${OTHER_HDRS[@]}"
}

do_dpkg_configure() {
    dpkg --configure -a || warn "dpkg --configure -a still fails: see dkms status and the build logs under /var/lib/dkms/mlnx-ofed-kernel/"
}

do_initramfs() {
    command -v update-initramfs >/dev/null || { warn "update-initramfs not found: regenerate the initramfs for $KVER yourself"; return 0; }
    update-initramfs -u -k "$KVER"
    record "INITRAMFS_UPDATED $KVER"
    NEED_REBOOT=1
}

# OFED's kernel part missing / not DKMS: install mlnx-ofed-kernel-dkms at the version of the
# installed OFED userspace (never mix versions), from a DOCA repo (added if none configured).
do_ofed_kmod_pkg() {
    if [[ -n $FIX_DOCA_URL ]]; then
        # Own list/keyring names: don't touch a DOCA repo that is already configured
        add_doca_repo "$FIX_DOCA_URL" "/etc/apt/sources.list.d/doca-$FIX_DOCA_REL.list" "/usr/share/keyrings/doca-$FIX_DOCA_REL-archive-keyring.gpg"
    else
        apt_update
    fi
    local v=$OFED_UTILS_VER
    if [[ -n $v ]]; then
        repo_has_version mlnx-ofed-kernel-dkms "$v" \
            || die "mlnx-ofed-kernel-dkms $v (matching your installed OFED userspace) isn't available from the configured repos. Not installing a different version: pass --doca-repo <release> for the DOCA release your OFED came from"
        apt_install --allow-downgrades --reinstall "mlnx-ofed-kernel-dkms=$v" || true   # a failed build is reported below
    else
        apt_install --reinstall mlnx-ofed-kernel-dkms || true
    fi
    hold mlnx-ofed-kernel-dkms
    [[ $(ib_core_file) == */@(updates|extra)/* ]] || dkms autoinstall -k "$KVER" || true
    if [[ $(ib_core_file) != */@(updates|extra)/* ]]; then
        local log; log=$(dkms_log mlnx-ofed-kernel)
        [[ -n $log ]] && { echo "      --- $log:"; tail -15 "$log" | sed 's/^/      /'; }
        die "OFED's ib_core still isn't built for $KVER. $(ofed_kmod_reason) The half-configured mlnx-ofed-kernel-dkms package is recorded: 'install-deps.sh --uninstall' removes it again. Alternatives: boot a kernel this OFED supports${OFED_BUILT_FOR:+ (e.g. $OFED_BUILT_FOR, which it was built for)}, or move to a newer DOCA-OFED"
    fi
    # The DKMS postinst builds for every kernel with headers installed. If one of them fails (an older
    # OFED vs. a newer kernel), dpkg leaves the package half-configured and apt keeps erroring.
    if ! pkg_installed mlnx-ofed-kernel-dkms; then
        local bad
        bad=$(dkms status mlnx-ofed-kernel 2>/dev/null | grep -v ': installed' | sed -nE 's|^[^,]+, ([^,]+),.*|\1|p' | paste -sd' ' || true)
        warn "OFED's modules were built for $KVER, but the build failed for other installed kernel(s): ${bad:-see dkms status}. dpkg marks mlnx-ofed-kernel-dkms half-configured, so apt reports errors until that's fixed: if you don't boot those kernels, remove their headers (apt purge linux-headers-<kernel>) and run 'dpkg --configure -a'; otherwise move to a DOCA-OFED that supports them"
    fi
    warn "OFED ${OFED_UTILS_VER%%.OFED*} is now built for $KVER only as far as newer kernels allow: a kernel update it doesn't support (e.g. OFED 24.10 doesn't build for Ubuntu 6.8.0-151) leaves the NIC on inbox drivers after reboot. Hold the kernel (apt-mark hold linux-generic linux-image-generic linux-headers-generic, or the -hwe-24.04 variants) until you've moved to a DOCA-OFED that supports the newer kernel"
    do_dkms_rebuild
    do_initramfs
}

do_ofed_kmods() {
    local out=/var/log/gpu-direct-tests-dkms-$KVER.log
    dkms autoinstall -k "$KVER" >"$out" 2>&1 || warn "dkms autoinstall reported errors (output: $out)"
    if [[ $(ib_core_file) != */@(updates|extra)/* ]]; then
        local log; log=$(dkms_log mlnx-ofed-kernel)
        tail -15 "$out" | sed 's/^/      /'
        [[ -n $log ]] && { echo "      --- $log:"; tail -15 "$log" | sed 's/^/      /'; }
        die "OFED's ib_core still isn't installed for $KVER. $(ofed_kmod_reason)"
    fi
    do_dkms_rebuild
    do_initramfs
}

do_rdma() {
    apt_update
    apt_install "${RDMA_MISSING[@]}"
}

do_driver() {
    apt_update
    if (( DRIVER_BRANCH >= 590 )); then
        # Newer branches: a pinning package selects the branch for the 'nvidia-open' metapackage
        apt_install "nvidia-driver-pinning-$DRIVER_BRANCH"
        APT_UPDATED=0; apt_update
        apt_install nvidia-open
    else
        apt_install "nvidia-open-$DRIVER_BRANCH"
    fi
    local drv; drv=$(installed_matching 'nvidia-dkms-*' | head -1)
    [[ -n $drv ]] && hold "$drv"
    NEED_REBOOT=1
}

do_cuda() {
    apt_update
    apt-cache show "cuda-toolkit-$CUDA_VERSION" >/dev/null 2>&1 || die "cuda-toolkit-$CUDA_VERSION not in the CUDA repo (see --cuda)"
    apt_install "${CUDA_PKGS[@]}" \
        || die "CUDA/GDS install failed. nvidia-fs-dkms needs the driver's DKMS sources; see /var/lib/dkms/nvidia-fs/*/build/make.log or /var/lib/dkms/nvidia-fs/*/$KVER/*/log/make.log"
    hold nvidia-fs nvidia-fs-dkms
}

do_cuda_profile() {
    write_file /etc/profile.d/cuda.sh <<'EOF'
# Added by gpu-direct-tests/install-deps.sh
export CUDA_HOME=/usr/local/cuda
case ":$PATH:" in *:/usr/local/cuda/bin:*) ;; *) export PATH=/usr/local/cuda/bin:/usr/local/cuda/gds/tools:$PATH ;; esac
EOF
}

# Recompile a DKMS module for a kernel and install it. "dkms install --force" alone only
# reinstalls the module DKMS built before (e.g. before OFED was installed): it doesn't compile.
# Versions of DKMS module $1 to rebuild for kernel $2: those installed for it, else every
# registered one (e.g. a new kernel it isn't built for yet)
dkms_versions() {
    local v
    v=$(dkms status "$1" -k "$2" 2>/dev/null | grep -E ': installed' | sed -nE "s|^$1/([^,:]+)[,:].*|\1|p" | sort -u || true)
    [[ -n $v ]] || v=$(dkms status "$1" 2>/dev/null | sed -nE "s|^$1/([^,:]+)[,:].*|\1|p" | sort -u || true)
    [[ -n $v ]] && printf '%s\n' "$v"
    return 0
}
dkms_rebuild() { dkms build --force "$1" -k "$2" && dkms install --force "$1" -k "$2"; }
do_dkms_rebuild() {
    local mod mv n=0 built=0
    for mod in nvidia nvidia-fs; do
        while read -r mv; do
            [[ -z $mv ]] && continue
            info "dkms build --force + install --force $mod/$mv -k $KVER"
            if dkms_rebuild "$mod/$mv" "$KVER"; then
                [[ $mod == nvidia ]] && built=1
            else
                warn "DKMS rebuild of $mod/$mv failed"
            fi
            n=$((n + 1))
        done < <(dkms_versions "$mod" "$KVER")
    done
    [[ $n -gt 0 ]] && record "DKMS_REBUILT $KVER"
    # Which nvidia-peermem build this produced, so a later run can tell that this exact build
    # still fails to load (another rebuild won't help) from a new one (driver upgraded since)
    # (only if the nvidia build succeeded: otherwise the module on disk is the old one)
    if [[ $built -eq 1 ]]; then
        mkdir -p "$STATE_DIR"; peermem_build_fp >"$STATE_DIR/peermem-built-$KVER" 2>/dev/null || true
    else
        rm -f "$STATE_DIR/peermem-built-$KVER"
    fi
    DKMS_REBUILT_NOW=$built
    [[ $n -gt 0 ]] || warn "No nvidia / nvidia-fs DKMS modules found to rebuild (dkms status): if the driver isn't DKMS-built, reinstall it after OFED"
    NEED_REBOOT=1
}

do_nccl() {
    apt_update
    local major=${CUDA_DOT%%.*} v
    v=$(apt-cache madison libnccl-dev | awk -v c="+cuda$CUDA_DOT" '{gsub(/ /,"",$3)} substr($3, length($3)-length(c)+1) == c {print $3; exit}')
    [[ -z $v ]] && v=$(apt-cache madison libnccl-dev | awk -v c="+cuda$major." 'index($3, c) {print $3; exit}')
    [[ -n $v ]] || die "No libnccl-dev for CUDA $major.x in the CUDA repo"
    apt_install "libnccl2=$v" "libnccl-dev=$v"
    hold libnccl2 libnccl-dev
    info "NCCL $v"
}

git_checkout() {  # url dir ref
    track_dir "$SRC_DIR"
    if [[ -d $2/.git ]]; then
        git -C "$2" fetch --tags --quiet origin
    else
        mkdir -p "$(dirname "$2")"
        git clone --quiet "$1" "$2"
    fi
    git -C "$2" checkout --quiet "$3"
    git -C "$2" clean -fdxq
}

do_perftest() {
    [[ -f $CUDA_HOME/include/cuda.h ]] || die "$CUDA_HOME/include/cuda.h missing: install CUDA first"
    git_checkout https://github.com/linux-rdma/perftest "$SRC_DIR/perftest" "$PERFTEST_REF"
    (
        cd "$SRC_DIR/perftest"
        ./autogen.sh >/dev/null 2>&1
        ./configure --prefix=/usr/local CUDA_H_PATH="$CUDA_HOME/include/cuda.h" >configure.out 2>&1 \
            || { tail -30 configure.out; exit 1; }
        make -j"$(nproc)" >make.out 2>&1 || { tail -30 make.out; exit 1; }
        rm -rf stage
        make install DESTDIR="$PWD/stage" >/dev/null
    ) || die "perftest build failed (see $SRC_DIR/perftest)"
    # Install from the staging dir file by file, so each file is recorded (and backed up if it existed)
    local rel f
    mapfile -t rel < <(cd "$SRC_DIR/perftest/stage" && find . -type f -o -type l)
    for f in "${rel[@]}"; do
        f=${f#.}
        track_file "$f"
        mkdir -p "$(dirname "$f")"
        cp -a "$SRC_DIR/perftest/stage$f" "$f"
    done
    perftest_has_cuda /usr/local/bin/ib_write_bw \
        || die "perftest built without CUDA support: check $SRC_DIR/perftest/configure.out"
    if grep -q -- '--use_cuda_dmabuf' <<<"$(perftest_help /usr/local/bin/ib_write_bw)"; then
        info "/usr/local/bin/ib_write_bw has --use_cuda and --use_cuda_dmabuf"
    else
        warn "perftest built without --use_cuda_dmabuf (rdma-core lacks ibv_reg_dmabuf_mr?)"
    fi
    [[ $(command -v ib_write_bw) == /usr/local/bin/ib_write_bw ]] \
        || warn "'ib_write_bw' on PATH is $(command -v ib_write_bw), not the CUDA build in /usr/local/bin"
}

do_nccl_tests() {
    git_checkout https://github.com/NVIDIA/nccl-tests "$SRC_DIR/nccl-tests" "$NCCL_TESTS_REF"
    make -C "$SRC_DIR/nccl-tests" -j"$(nproc)" CUDA_HOME="$CUDA_HOME" NCCL_HOME=/usr >"$SRC_DIR/nccl-tests.make.out" 2>&1 \
        || { tail -30 "$SRC_DIR/nccl-tests.make.out"; die "nccl-tests build failed (see $SRC_DIR/nccl-tests.make.out)"; }
    local b
    for b in "$SRC_DIR"/nccl-tests/build/*_perf; do
        track_file "/usr/local/bin/${b##*/}"
        ln -sf "$b" /usr/local/bin/
    done
}

do_modules_load() { printf '%s\n' "$MODS_CONTENT" | write_file /etc/modules-load.d/gpudirect.conf; }
do_cufile() {
    local new
    if [[ ! -f $CUFILE_JSON ]]; then warn "$CUFILE_JSON not found after the GDS install: not configured"; return 0; fi
    RDMA_IPS=$(rdma_ipv4s) WEKA_NETS=$(weka_nets) WEKA_BACKENDS=$(weka_backends)
    cufile_wanted || { warn "${CUFILE_WHY[*]}"; return 0; }
    [[ ${#CUFILE_SET[@]} -gt 0 ]] || return 0
    new=$(python3 "$CUFILE_PY" set "$CUFILE_JSON" "${CUFILE_SET[@]}") || { warn "Could not edit $CUFILE_JSON"; return 0; }
    printf '%s\n' "$new" | write_file "$CUFILE_JSON"
    info "$CUFILE_JSON: $(printf '%s; ' "${CUFILE_WHY[@]}" | sed 's/; $//')"
    [[ -z $CUFILE_WANT ]] && warn "cufile.json rdma_dev_addr_list not set: $(cufile_none_why)"
    return 0
}
do_memlock()      { printf '%s\n' "$MEMLOCK_CONTENT" | write_file /etc/security/limits.d/90-memlock.conf; }
do_persistenced() {
    if systemctl enable nvidia-persistenced >/dev/null 2>&1; then
        record "SERVICE_ENABLED nvidia-persistenced"
    else
        warn "Could not enable nvidia-persistenced"
    fi
}

do_iommu_pt() {
    # A drop-in: read after /etc/default/grub and the cloud-image drop-ins (e.g. 50-cloudimg-settings.cfg),
    # so it works even where those override GRUB_CMDLINE_LINUX_DEFAULT. Remove the file to undo.
    write_file /etc/default/grub.d/99-gpudirect-iommu.cfg <<'EOF'
# Added by gpu-direct-tests/install-deps.sh: IOMMU passthrough for GPUDirect RDMA / GDS
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT iommu=pt"
EOF
    update-grub
    grep -q 'iommu=pt' /boot/grub/grub.cfg || warn "iommu=pt not found in /boot/grub/grub.cfg after update-grub: check your boot loader setup"
    NEED_REBOOT=1
}

start_recording "${ORIG_ARGS[@]}"
trap finish_recording EXIT
for i in "${!PLAN_FN[@]}"; do
    step "$((i + 1))/${#PLAN_FN[@]}. ${PLAN_DESC[$i]}"
    "${PLAN_FN[$i]}"
    ok "done"
done

# ---------------------------------------------------- try loading modules ---
step "Kernel modules"
for m in nvidia "${MODS[@]}"; do
    if modprobe "$m" 2>/dev/null; then
        ok "$m loaded"
    else
        msg=$(modprobe "$m" 2>&1 | tail -1 || true)
        [[ $m == nvidia_peermem ]] && ofed_diagnose
        if [[ $m == nvidia_peermem && -n $OFED_DIAG_MSG ]]; then
            # The loaded RDMA stack isn't (the installed) OFED's: e.g. OFED installed/upgraded
            # since boot. A reboot (or initramfs update) fixes that, not a rebuild.
            warn "nvidia_peermem did not load ($msg): $OFED_DIAG_MSG"
        elif [[ $m == nvidia_peermem ]] && peermem_stale; then
            if [[ $DKMS_REBUILT_NOW -eq 1 ]]; then
                warn "nvidia_peermem did not load ($msg) even after rebuilding it just now: it $PEERMEM_STALE_WHY. So the NVIDIA build isn't taking OFED's symbols from where expected, and another rebuild won't help. Run tools/peermem-check.sh to see which Module.symvers it used and fix it"
            else
                warn "nvidia_peermem did not load ($msg): it $PEERMEM_STALE_WHY. Re-run with --rebuild-dkms"
            fi
        elif [[ $m == nvidia_peermem && $PEERMEM_SYMVERS_BAD -eq 1 ]]; then
            # A DKMS rebuild doesn't need a reboot for nvidia_peermem (the loaded nvidia module is the
            # same version), so failing like this means the build used the wrong OFED symbols.
            warn "nvidia_peermem did not load ($msg): $PEERMEM_SYMVERS_DETAIL. The OFED Module.symvers the NVIDIA build uses isn't from the installed OFED. Reinstall mlnx-ofed-kernel-dkms (it rewrites /usr/src/ofa_kernel), then re-run with --rebuild-dkms"
        elif [[ $m == nvidia_peermem && $NEED_REBOOT -eq 0 ]]; then
            warn "nvidia_peermem did not load ($msg)"
        else
            warn "$m did not load now ($msg); expected until reboot if the driver/OFED was just installed"
        fi
    fi
done
if [[ -r /proc/driver/nvidia-fs/stats ]]; then grep -i 'peerdirect' /proc/driver/nvidia-fs/stats | sed 's/^/    /' || true; fi
trap - ERR
if command -v weka >/dev/null 2>&1; then
    warn "Weka client present: restart it after nvidia-fs is loaded (umount; weka local restart; mount) so GDS registers"
fi

# ------------------------------------------------------------------ done ---
step "Summary"
for w in "${WARNINGS[@]}"; do echo "    ${Y}!${N} $w"; done
[[ ${#WARNINGS[@]} -eq 0 ]] && ok "No warnings"
for w in "${PLATFORM_NOTES[@]}"; do echo "    ${Y}!${N} Platform: $w"; done
info "Still to do by hand: Weka client mount in DPDK mode; check $CUFILE_JSON against examples/cufile.json.weka-snippet."
info "See docs/weka-gds-setup.md."
if [[ -n $REBOOT_WHY && $NEED_REBOOT -eq 0 ]]; then
    echo "    ${B}Reboot now${N}: $REBOOT_WHY. Then run:"
elif [[ $NEED_REBOOT -eq 1 ]]; then
    echo "    ${B}Reboot now${N} so the new OFED/driver/nvidia-fs modules load in the right order, then run:"
else
    echo "    Next:"
fi
echo "      sudo $SELF_DIR/gdcheck.sh -m /mnt/weka/<dir>"
