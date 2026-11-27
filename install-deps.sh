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

set -euo pipefail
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
HOLD=1
FORCE_DKMS=0
ASSUME_YES=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage: sudo $PROG [options]

Checks this Ubuntu 24.04 node for the GPUDirect RDMA + GDS dependencies, shows
what it would install or change, and asks for confirmation before doing it.

  -y, --yes             Don't ask for confirmation
  -n, --dry-run         Only show the plan (doesn't need root)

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
  --iommu-pt            Add iommu=pt to the kernel cmdline (/etc/default/grub.d drop-in) + update-grub
  --no-hold             Don't apt-mark hold the driver/OFED/nvidia-fs packages
  --rebuild-dkms        Force a DKMS rebuild of nvidia + nvidia-fs for the running kernel
  -h, --help            This help
EOF
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -y|--yes)           ASSUME_YES=1; shift ;;
        -n|--dry-run)       DRY_RUN=1; shift ;;
        --driver-branch)    DRIVER_BRANCH=$2; shift 2 ;;
        --cuda)             CUDA_VERSION=${2/./-}; shift 2 ;;
        --doca-repo)        DOCA_REPO=$2; shift 2 ;;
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
        --iommu-pt)         DO_IOMMU_PT=1; shift ;;
        --no-hold)          HOLD=0; shift ;;
        --rebuild-dkms)     FORCE_DKMS=1; shift ;;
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

apt_install() { apt-get install -y --no-install-recommends "$@"; }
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

# Plan: parallel arrays of description / function to run
PLAN_DESC=() PLAN_FN=() HAVE=()
plan() { PLAN_DESC+=("$1"); PLAN_FN+=("$2"); }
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

# ================================================================ DETECT ===
# Each section decides whether an action is needed and adds it to the plan.

# ---- 1. base packages
BASE_PKGS=(ca-certificates curl gnupg wget git build-essential dkms "linux-headers-$KVER"
           autoconf automake libtool pkg-config pciutils iproute2 python3 numactl mokutil kmod)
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
    have "OFED: $(pkg_installed doca-ofed && echo "doca-ofed $(pkg_version doca-ofed)" || echo "mlnx-ofed-kernel $(pkg_version mlnx-ofed-kernel-dkms)")"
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
        src="not from a package: probably NVIDIA's .run installer (${DRV_KO:-module file not found for $KVER})"
        fix="Re-run the same .run installer after OFED is installed (with --dkms so kernel updates rebuild it), or uninstall it (nvidia-uninstall) and let this script install the packaged DKMS driver"
    fi
    have "NVIDIA driver ${DRV_VER:-$(sed -n 's/.*Kernel Module *\([0-9.]*\).*/\1/p' /proc/driver/nvidia/version 2>/dev/null)} from $src${DRV_KIND:+, $DRV_KIND modules}"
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

# ---- DKMS rebuild against OFED
if [[ -n $DRV_DKMS && $OFED_PLANNED -eq 1 ]]; then
    FORCE_DKMS=1
    info_rebuild="OFED is being installed after the driver"
elif [[ -r /proc/driver/nvidia-fs/stats && $OFED_PRESENT -eq 1 ]] && grep -qi 'PeerDirect Supported: *False' /proc/driver/nvidia-fs/stats; then
    FORCE_DKMS=1
    info_rebuild="nvidia-fs was built without PeerDirect (built before OFED)"
else
    info_rebuild="requested with --rebuild-dkms"
fi
[[ $FORCE_DKMS -eq 1 ]] && plan "Rebuild nvidia + nvidia-fs DKMS modules for $KVER against OFED ($info_rebuild)" do_dkms_rebuild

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

# ================================================================== PLAN ===
step "Ubuntu $VERSION_ID, kernel $KVER, CUDA $CUDA_DOT, driver branch $DRIVER_BRANCH (if installed)"
if [[ ${#HAVE[@]} -gt 0 ]]; then
    echo "  Already in place (no change):"
    for h in "${HAVE[@]}"; do echo "    ${G}✔${N} $h"; done
fi
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
    echo "  Notes:"
    for w in "${WARNINGS[@]}"; do echo "    ${Y}!${N} $w"; done
fi
WARNINGS=()
if [[ ${#PLAN_DESC[@]} -eq 0 ]]; then
    echo; echo "${G}Nothing to do: all dependencies are in place.${N}"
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
    if ! pkg_installed cuda-keyring; then
        local tmp; tmp=$(mktemp -d)
        curl -fsSL -o "$tmp/cuda-keyring.deb" "$CUDA_REPO/cuda-keyring_1.1-1_all.deb"
        dpkg -i "$tmp/cuda-keyring.deb"
        rm -rf "$tmp"
    fi
    # Prefer NVIDIA's repo over Ubuntu's for driver/CUDA packages (NVIDIA's standard pin file)
    curl -fsSL -o /etc/apt/preferences.d/cuda-repository-pin-600 "$CUDA_REPO/cuda-ubuntu$UBU.pin"
    APT_UPDATED=0
}

do_ofed() {
    curl -fsSI "$DOCA_URL" >/dev/null || die "DOCA repo not found: $DOCA_URL (see --doca-repo)"
    # DOCA >= 3.3 repos are signed with a key shipped in the repo (doca_keyring.gpg);
    # older ones (e.g. latest-3.2-LTS) with the 2014 Mellanox key.
    local kr=/usr/share/keyrings/doca-archive-keyring.gpg tmp
    tmp=$(mktemp)
    if curl -fsSL -o "$tmp" "${DOCA_URL}doca_keyring.gpg"; then
        if grep -q 'BEGIN PGP' "$tmp"; then gpg --dearmor --yes -o "$kr" "$tmp"; else install -m 644 "$tmp" "$kr"; fi
    else
        curl -fsSL https://linux.mellanox.com/public/repo/doca/GPG-KEY-Mellanox.pub | gpg --dearmor --yes -o "$kr"
    fi
    rm -f "$tmp"
    echo "deb [signed-by=/usr/share/keyrings/doca-archive-keyring.gpg] $DOCA_URL ./" > /etc/apt/sources.list.d/doca.list
    # The CUDA repo pin (600) would otherwise make its older copies of shared packages
    # (e.g. mft) beat DOCA's; equal priority lets the higher version win.
    printf 'Package: *\nPin: origin linux.mellanox.com\nPin-Priority: 600\n' > /etc/apt/preferences.d/doca-repository-pin-600
    APT_UPDATED=0; apt_update
    apt_install doca-ofed \
        || die "doca-ofed install failed (see apt output above). A DKMS build error usually means kernel $KVER isn't in this DOCA release's support matrix (logs under /var/lib/dkms/); a 'Hash Sum mismatch' is a repo-side problem: retry later or pick another --doca-repo"
    hold doca-ofed mlnx-ofed-kernel-dkms mlnx-ofed-kernel-utils
    NEED_REBOOT=1
    info "doca-ofed $(pkg_version doca-ofed)"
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
        || die "CUDA/GDS install failed. nvidia-fs-dkms needs the driver's DKMS sources; see /var/lib/dkms/nvidia-fs/*/build/make.log"
    hold nvidia-fs nvidia-fs-dkms
}

do_cuda_profile() {
    cat > /etc/profile.d/cuda.sh <<'EOF'
# Added by gpu-direct-tests/install-deps.sh
export CUDA_HOME=/usr/local/cuda
case ":$PATH:" in *:/usr/local/cuda/bin:*) ;; *) export PATH=/usr/local/cuda/bin:/usr/local/cuda/gds/tools:$PATH ;; esac
EOF
}

do_dkms_rebuild() {
    local mod mv n=0
    for mod in nvidia nvidia-fs; do
        while read -r mv; do
            [[ -z $mv ]] && continue
            info "dkms install --force $mod/$mv -k $KVER"
            dkms install --force "$mod/$mv" -k "$KVER" || warn "DKMS rebuild of $mod/$mv failed"
            n=$((n + 1))
        done < <(dkms status "$mod" 2>/dev/null | sed -nE "s|^$mod/([^,:]+)[,:].*|\1|p" | sort -u)
    done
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
        make install >/dev/null
    ) || die "perftest build failed (see $SRC_DIR/perftest)"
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
    for b in "$SRC_DIR"/nccl-tests/build/*_perf; do ln -sf "$b" /usr/local/bin/; done
}

do_modules_load() { printf '%s\n' "$MODS_CONTENT" > /etc/modules-load.d/gpudirect.conf; }
do_memlock()      { printf '%s\n' "$MEMLOCK_CONTENT" > /etc/security/limits.d/90-memlock.conf; }
do_persistenced() { systemctl enable nvidia-persistenced >/dev/null 2>&1 || warn "Could not enable nvidia-persistenced"; }

do_iommu_pt() {
    # A drop-in: read after /etc/default/grub and the cloud-image drop-ins (e.g. 50-cloudimg-settings.cfg),
    # so it works even where those override GRUB_CMDLINE_LINUX_DEFAULT. Remove the file to undo.
    mkdir -p /etc/default/grub.d
    cat > /etc/default/grub.d/99-gpudirect-iommu.cfg <<'EOF'
# Added by gpu-direct-tests/install-deps.sh: IOMMU passthrough for GPUDirect RDMA / GDS
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT iommu=pt"
EOF
    update-grub
    grep -q 'iommu=pt' /boot/grub/grub.cfg || warn "iommu=pt not found in /boot/grub/grub.cfg after update-grub: check your boot loader setup"
    NEED_REBOOT=1
}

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
        warn "$m did not load now ($(modprobe "$m" 2>&1 | tail -1 || true)); expected until reboot if the driver/OFED was just installed"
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
info "Still to do by hand: Weka client mount in DPDK mode, /etc/cufile.json (examples/cufile.json.weka-snippet)."
info "See docs/weka-gds-setup.md."
if [[ $NEED_REBOOT -eq 1 ]]; then
    echo "    ${B}Reboot now${N} so the new OFED/driver/nvidia-fs modules load in the right order, then run:"
else
    echo "    Next:"
fi
echo "      sudo $SELF_DIR/gdcheck.sh -m /mnt/weka/<dir>"
