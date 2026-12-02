#!/bin/sh
#
# esxi-gdcheck.sh - host-side GPUDirect checks for a VMware ESXi host running GPU VMs.
#
# gdcheck.sh runs inside the VM and can't see the hypervisor. This runs in the ESXi shell
# (ssh root@esxi) and reports what decides whether GPUDirect RDMA / GDS can work in a VM:
#   * ESXi version, NVIDIA vGPU Manager (host driver) version and VIBs, NIC driver VIBs
#   * host graphics mode (Shared Direct for vGPU), GPU virtualization mode
#   * for each VM with a vGPU or passthrough device (or just --vm NAME): the vGPU profile,
#     passed-through devices / SR-IOV NICs, and the P2P-related .vmx settings
#     (pciPassthru.allowP2P, pciPassthru.RelaxACSforP2P), memory reservation
#   * ATS (kernel atsSupport, and ATS in the NIC firmware if NVIDIA MFT is installed)
#   * PCIe placement of GPUs vs Mellanox NICs (do they share a parent bridge?)
#
# The P2P settings checked are those NVIDIA's vSphere GPUDirect RDMA guidance asks for; the
# NVIDIA vGPU release notes for your branch say whether GPUDirect is supported at all for
# your vGPU profile (see docs/blockers.md#nvidia-vgpu).
#
# It only reads: it changes nothing on the host.
#
# Usage: copy this script and ../src/gpudirect/redact.py (the redactor) to the host, then
#   sh esxi-gdcheck.sh [--vm NAME] [--no-redact] [--logdir DIR]
#
# Writes logs to ./esxi-gdcheck-<host>-<time>/ and a .tgz next to it to send for support.
# The .tgz is redacted by default with gdcheck's redactor, redact.py (next to this script, in
# ../src/gpudirect/ when run from a clone, or --redactor PATH; it runs with the host's python3);
# if it can't redact, it makes no bundle and exits 3.
#
# Exit status: 0 = no failures, 1 = at least one FAIL, 2 = usage error, 3 = no bundle.

LC_ALL=C
export LC_ALL

PROG=${0##*/}
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
VM=""
REDACT=1
LOGDIR=""
REDACTOR=""

usage() {
    cat <<EOF
Usage: sh $PROG [options]          (in the ESXi shell, as root)

  --vm NAME        Only check this VM (default: every VM with a vGPU or passthrough device)
  --logdir DIR     Where to write logs (default: ./esxi-gdcheck-<host>-<time>)
  --no-redact      Don't redact the support bundle (.tgz)
  --redactor PATH  redact.py to redact with (default: next to this script, then
                   ../src/gpudirect/redact.py)
  -h, --help       This help
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --vm)        [ $# -ge 2 ] || { usage >&2; exit 2; }; VM=$2; shift 2 ;;
        --logdir)    [ $# -ge 2 ] || { usage >&2; exit 2; }; LOGDIR=$2; shift 2 ;;
        --no-redact) REDACT=0; shift ;;
        --redactor)  [ $# -ge 2 ] || { usage >&2; exit 2; }; REDACTOR=$2; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if ! command -v esxcli >/dev/null 2>&1; then
    echo "$PROG: esxcli not found: run this in the ESXi shell (ssh root@<esxi-host>)" >&2
    exit 2
fi

HOST=$(hostname -s 2>/dev/null || hostname)
[ -n "$LOGDIR" ] || LOGDIR="./esxi-gdcheck-$HOST-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGDIR" || { echo "Cannot create $LOGDIR" >&2; exit 2; }
LOGDIR=$(cd "$LOGDIR" && pwd)
REPORT=$LOGDIR/esxi-gdcheck-report.txt
: >"$REPORT"

# Temporary files (outside the log dir: they hold VM names) and the bundle's staging dir,
# removed however the script ends. INT/TERM go through exit so the EXIT trap runs.
STAGE="" VMS_RAW="" NAMES=""
cleanup() {
    [ -n "$STAGE" ] && rm -rf "$STAGE"
    [ -n "$VMS_RAW" ] && rm -f "$VMS_RAW"
    [ -n "$NAMES" ] && rm -f "$NAMES"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

N_PASS=0 N_FAIL=0 N_WARN=0
out() { printf '%s\n' "$*"; printf '%s\n' "$*" >>"$REPORT"; }
record() { # record STATUS MSG [HINT]
    out "  [$1] $2"
    [ -n "${3:-}" ] && out "      -> $3"
    case $1 in
        PASS) N_PASS=$((N_PASS + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        WARN) N_WARN=$((N_WARN + 1)) ;;
    esac
}
pass() { record PASS "$@"; }
fail() { record FAIL "$@"; }
warn() { record WARN "$@"; }
info() { record INFO "$@"; }
detail() { out "      $*"; }
section() { out ""; out "== $1 =="; }
# run NAME CMD... : save the output to $LOGDIR/NAME.log and print it on stdout
run() {
    _n=$1; shift
    { echo "\$ $*"; "$@" 2>&1; } >"$LOGDIR/$_n.log"
    sed 1d "$LOGDIR/$_n.log"
}
# true for TRUE/true/yes/1 (vmx booleans)
is_true() { case $(echo "$1" | tr 'A-Z' 'a-z') in true|yes|1) return 0 ;; *) return 1 ;; esac; }

out "esxi-gdcheck - host-side GPUDirect checks  ($(date -u +%Y-%m-%dT%H:%M:%SZ))"

# ---------------------------------------------------------------- host ---
section "Host"
ver=$(run vmware-version vmware -vl | head -1)
info "$HOST: ${ver:-unknown ESXi version}"
case $ver in
    *"ESXi 6."*|*"ESXi 7."*) warn "ESXi older than 8.0" "NVIDIA's GPUDirect RDMA support on vSphere is documented for ESXi 8.x; check your vGPU release's supported hypervisors" ;;
esac

run vibs esxcli software vib list >/dev/null
# By VIB name (column 1): the vendor column says NVIDIA for NIC/MFT VIBs too
nv_vibs=$(awk 'NR > 2 && tolower($1) ~ /nvd|nvidia/ && tolower($1) !~ /nmlx|mlnx|mft|mst/ {print $1 " " $2}' "$LOGDIR/vibs.log")
if [ -n "$nv_vibs" ]; then
    pass "NVIDIA host VIB(s) installed"
    echo "$nv_vibs" | while read -r l; do detail "$l"; done
else
    fail "No NVIDIA vGPU Manager VIB installed" "vGPU needs the NVIDIA AI Enterprise / vGPU host driver VIB matching the guest driver's vGPU release"
fi
mlx_vibs=$(awk 'NR > 2 && tolower($1) ~ /nmlx|mlnx|mft|mst/ {print $1 " " $2}' "$LOGDIR/vibs.log")
if [ -n "$mlx_vibs" ]; then
    info "Mellanox/NVIDIA NIC VIB(s)"
    echo "$mlx_vibs" | while read -r l; do detail "$l"; done
fi

# ------------------------------------------------------------------ GPU ---
section "GPU (host)"
if command -v nvidia-smi >/dev/null 2>&1; then
    run nvidia-smi-q nvidia-smi -q >/dev/null
    drv=$(awk -F' *: *' '/^Driver Version/ {print $2; exit}' "$LOGDIR/nvidia-smi-q.log")
    if [ -n "$drv" ]; then
        pass "nvidia-smi works, host driver $drv" "The guest driver must come from the same vGPU release (e.g. host 580.x vGPU Manager with a 580.x guest driver)"
    else
        fail "nvidia-smi failed: $(sed -n 2p "$LOGDIR/nvidia-smi-q.log" | cut -c1-120)" "Is the vGPU Manager loaded? (vmkload_mod -l | grep nvidia; /etc/init.d/nvdGpuMgmtDaemon status)"
    fi
    awk -F' *: *' '/^GPU [0-9A-Fa-f:.]+$/ {gpu=$0} /^ *Product Name/ && !p[gpu]++ {name[gpu]=$2}
                   /^ *Host VGPU Mode/ {print gpu " " name[gpu] ": host vGPU mode " $2}' \
        "$LOGDIR/nvidia-smi-q.log" | while read -r l; do detail "$l"; done
    run nvidia-smi-vgpu-q nvidia-smi vgpu -q >/dev/null
    nvg=$(grep -cE '^ *vGPU ID' "$LOGDIR/nvidia-smi-vgpu-q.log" 2>/dev/null)
    info "${nvg:-0} vGPU(s) running" "Details: $LOGDIR/nvidia-smi-vgpu-q.log"
    awk -F' *: *' '/^ *VM Name/ {vm=$2} /^ *vGPU Name/ {print vm ": " $2}' "$LOGDIR/nvidia-smi-vgpu-q.log" \
        | while read -r l; do detail "$l"; done
else
    fail "nvidia-smi not found on the host" "The NVIDIA vGPU Manager VIB provides it; without it the host can't run vGPUs"
fi

run graphics-host esxcli graphics host get >/dev/null
gtype=$(awk -F': *' '/Default Graphics Type/ {print $2}' "$LOGDIR/graphics-host.log")
case $gtype in
    SharedPassthru) pass "Default graphics type: Shared Direct (SharedPassthru)" ;;
    "") info "Couldn't read the default graphics type (esxcli graphics host get)" ;;
    *)  run graphics-devices esxcli graphics device list >/dev/null
        if grep -q 'SharedPassthru' "$LOGDIR/graphics-devices.log"; then
            pass "Default graphics type is $gtype, but GPU(s) are set to Shared Direct individually (esxcli graphics device list)"
        else
            warn "Default graphics type is $gtype" "vGPU needs Shared Direct: esxcli graphics host set --default-type SharedPassthru (or per GPU: esxcli graphics device set), then restart xorg/the host"
        fi ;;
esac
[ -f "$LOGDIR/graphics-devices.log" ] || run graphics-devices esxcli graphics device list >/dev/null

# ---------------------------------------------------------------- PCIe ---
section "PCIe placement"
run pci-list esxcli hardware pci list >/dev/null
# One line per NVIDIA GPU / Mellanox device: address|vendor|device|parent|SR-IOV VF?
awk '
    /^[0-9a-fA-F]+:[0-9a-fA-F]+:[0-9a-fA-F]+\.[0-9a-fA-F]+$/ { if (a) emit(); a=$1; v=""; d=""; p=""; vf=0; next }
    /^ *Vendor Name:/ { sub(/^ *Vendor Name: */, ""); v=$0 }
    /^ *Device Name:/ { sub(/^ *Device Name: */, ""); d=$0 }
    /^ *Parent Device:/ { sub(/^ *Parent Device: */, ""); p=$0 }
    /^ *Physical Slot:/ { }
    /Virtual Function/ { vf=1 }
    function emit() { if (v ~ /NVIDIA|Mellanox/ && d !~ /Audio/) print a "|" v "|" d "|" p "|" vf }
    END { if (a) emit() }
' "$LOGDIR/pci-list.log" >"$LOGDIR/pci-gpu-nic.txt"
if [ -s "$LOGDIR/pci-gpu-nic.txt" ]; then
    awk -F'|' '$5 == 0' "$LOGDIR/pci-gpu-nic.txt" | head -20 | while IFS='|' read -r a _ d p _; do
        detail "$a  $d  (parent ${p:-?})"
    done
    nvf=$(awk -F'|' '$5 == 1' "$LOGDIR/pci-gpu-nic.txt" | wc -l)
    [ "$nvf" -gt 0 ] && detail "plus $nvf virtual function(s); see $LOGDIR/pci-list.log"
    # Physical GPUs and NIC PFs sharing a parent bridge (a PCIe switch) = best P2P path
    shared=$(awk -F'|' '$5==0 && $2 ~ /NVIDIA/ {g[$4]=1} $5==0 && $2 ~ /Mellanox/ {n[$4]=1}
                        END {for (x in g) if (x in n && x != "") print x}' "$LOGDIR/pci-gpu-nic.txt")
    # Only direct parents are compared: a GPU and NIC under one switch usually hang off different
    # downstream ports, so 'no shared parent' doesn't prove they're apart. Hence info, not a warning.
    if [ -n "$shared" ]; then
        pass "A GPU and a Mellanox NIC share a parent bridge ($shared): P2P can stay under one PCIe switch"
    else
        info "No GPU shares a direct parent bridge with a Mellanox NIC" "They may still be under one PCIe switch (different downstream ports); if they're on different root ports, P2P crosses the root complex (PHB/SYS in the guest) and ACS on the path must allow it"
    fi
else
    info "No NVIDIA or Mellanox devices found in esxcli hardware pci list"
fi
run sriov-nics esxcli network sriovnic list >/dev/null
if grep -qE '^vmnic' "$LOGDIR/sriov-nics.log"; then
    info "SR-IOV NICs: $(awk '/^vmnic/ {printf "%s ", $1}' "$LOGDIR/sriov-nics.log")"
fi
run nmlx5-params esxcli system module parameters list -m nmlx5_core >/dev/null

# ------------------------------------------------------------------ ATS ---
section "ATS (Address Translation Services)"
run kernel-ats esxcli system settings kernel list -o atsSupport >/dev/null
# Columns: Name Type Configured Runtime Default Description
ats=$(awk '$1 == "atsSupport" {print $4 " (configured " $3 ")"}' "$LOGDIR/kernel-ats.log")
case $ats in
    TRUE*|true*) pass "ESXi kernel atsSupport: $ats" ;;
    "") info "ESXi kernel setting atsSupport not present on this ESXi version" ;;
    *) warn "ESXi kernel atsSupport: $ats" "NVIDIA's vSphere GPUDirect RDMA guidance enables it: esxcli system settings kernel set -s atsSupport -v TRUE, then reboot the host" ;;
esac
MFT=/opt/mellanox/bin
if [ -x $MFT/mlxconfig ]; then
    for dev in $($MFT/mst status 2>/dev/null | awk '/pciconf/ {print $1}'); do
        run "mlxconfig-$dev" $MFT/mlxconfig -d "$dev" q >/dev/null
        a=$(awk '$1 == "ATS_ENABLED" {print $2}' "$LOGDIR/mlxconfig-$dev.log")
        case $a in
            True*|true*) pass "$dev firmware: ATS_ENABLED=$a" ;;
            "") info "$dev firmware: no ATS_ENABLED setting" ;;
            *) warn "$dev firmware: ATS_ENABLED=$a" "$MFT/mlxconfig -d $dev set ATS_ENABLED=true, then reboot the host" ;;
        esac
    done
else
    info "NVIDIA MFT (mlxconfig) not installed: NIC firmware ATS not checked" "Install the MFT VIB to check ATS_ENABLED on the NICs"
fi

# ------------------------------------------------------------------ VMs ---
section "VMs"
# getallvms: Vmid  Name  [datastore] dir/file.vmx  GuestOS  Version  Annotation. Names and
# paths may contain spaces and the Annotation is free text, so the raw listing isn't kept
# (it's identifying): only "vmid|vmx path" goes in the logs. VM, datastore and folder names
# are collected (outside the log dir) for the redactor.
VMS_RAW=$(mktemp 2>/dev/null || echo "/tmp/esxi-gdcheck-vms.$$")
NAMES=$(mktemp 2>/dev/null || echo "/tmp/esxi-gdcheck-names.$$")
vim-cmd vmsvc/getallvms >"$VMS_RAW" 2>&1
# vmid|name|datastore|path.vmx: name = up to the first " [", path = up to the first ".vmx"
awk 'NR > 1 && $1 ~ /^[0-9]+$/ {
        line = $0; id = $1
        rest = substr(line, index(line, id) + length(id)); sub(/^ +/, "", rest)
        b = index(rest, " ["); if (!b) next
        name = substr(rest, 1, b - 1); sub(/ +$/, "", name)
        rest = substr(rest, b + 2); e = index(rest, "] "); if (!e) next
        ds = substr(rest, 1, e - 1); rest = substr(rest, e + 2)
        v = index(rest, ".vmx"); if (!v) next
        print id "|" name "|" ds "|" substr(rest, 1, v + 3)
    }' "$VMS_RAW" >"$VMS_RAW.parsed"
mv "$VMS_RAW.parsed" "$VMS_RAW"
awk -F'|' '{print $1 "|[" $3 "] " $4}' "$VMS_RAW" >"$LOGDIR/vms.txt"
# Words for the redactor: VM names, datastores, the vmx folder and file names
awk -F'|' '{n = split($4, p, "/"); f = p[n]; sub(/\.vmx$/, "", f)
            print $2; print $3; if (n > 1) print p[n - 1]; print f}' "$VMS_RAW" >>"$NAMES"

while IFS='|' read -r vmid name ds rel; do
    [ -n "$VM" ] && [ "$name" != "$VM" ] && continue
    vmx="/vmfs/volumes/$ds/$rel"
    [ -r "$vmx" ] || { [ -n "$VM" ] && warn "$name: can't read $vmx"; continue; }
    # Lower-cased key = value pairs, quotes stripped
    kv=$(sed -nE 's/^[[:space:]]*([^=[:space:]]+)[[:space:]]*=[[:space:]]*"?([^"]*)"?.*$/\1=\2/p' "$vmx" \
         | awk '{i = index($0, "="); print tolower(substr($0, 1, i - 1)) substr($0, i)}')
    get() { echo "$kv" | awk -F= -v k="$(echo "$1" | tr 'A-Z' 'a-z')" '$1 == k {print substr($0, length(k) + 2); exit}'; }
    dn=$(get displayName); [ -n "$dn" ] && echo "$dn" >>"$NAMES"
    vgpus=$(echo "$kv" | awk -F= '$1 ~ /^pcipassthru[0-9]+\.vgpu$/ {print $2}')
    # Passthrough devices other than vGPUs (a GPU or a NIC: the .vmx doesn't say which)
    npt=$(echo "$kv" | awk -F= '$1 ~ /^pcipassthru[0-9]+\.present$/ && tolower($2) == "true" {sub(/\.present$/, "", $1); print $1}' \
          | while read -r d; do echo "$kv" | grep -q "^$d\.vgpu=" || echo "$d"; done)
    sriov=$(echo "$kv" | awk -F= '$1 ~ /^ethernet[0-9]+\.virtualdev$/ && tolower($2) == "sriov" {sub(/\.virtualdev$/, "", $1); print $1}')
    [ -z "$VM" ] && [ -z "$vgpus$npt$sriov" ] && continue
    echo x >>"$LOGDIR/.vms-found"
    n_npt=$(echo "$npt" | grep -c .)
    # GPU: a vGPU or any passthrough device; NIC: SR-IOV, or a passthrough device next to a
    # vGPU, or a second passthrough device next to a passthrough GPU
    has_gpu=0; has_nic=0
    { [ -n "$vgpus" ] || [ "$n_npt" -gt 0 ]; } && has_gpu=1
    { [ -n "$sriov" ] || { [ -n "$vgpus" ] && [ "$n_npt" -gt 0 ]; } || [ "$n_npt" -gt 1 ]; } && has_nic=1
    # Only the settings this checks: the rest of a .vmx (uuid.bios, MACs, paths) is identifying
    grep -iE '^[[:space:]]*(pciPassthru|ethernet[0-9]+\.(virtualDev|pfId)|memSize|sched\.mem\.|numvcpus|firmware|guestOS|virtualHW)' "$vmx" \
        | grep -viE 'address|uuid|displayName' >"$LOGDIR/vmx-$vmid.txt" 2>/dev/null
    out ""
    out "  VM $name (id $vmid, $vmx)"
    if [ -n "$vgpus" ]; then
        for p in $vgpus; do
            case $p in
                *[cC]) pass "$name: vGPU profile $p (C-series, compute)" ;;
                *) warn "$name: vGPU profile $p (not a C-series compute profile)" "Check the vGPU release notes for whether GPUDirect RDMA/GDS are supported with this profile; NVIDIA documents them mainly for C-series (NVIDIA AI Enterprise) profiles" ;;
            esac
        done
    else
        info "$name: no vGPU (passthrough GPU or none)"
    fi
    [ -n "$npt" ] && detail "passthrough device(s): $(echo $npt)"
    [ -n "$sriov" ] && detail "SR-IOV NIC(s): $(echo $sriov) ($(for e in $sriov; do printf '%s ' "$(get "$e.pfId")"; done | sed 's/ $//'))"
    [ "$has_nic" -eq 0 ] && warn "$name: no passed-through or SR-IOV NIC found" "GPUDirect RDMA needs the RDMA NIC (PF or SR-IOV VF) passed through to the VM"
    for k in pciPassthru.allowP2P pciPassthru.RelaxACSforP2P; do
        v=$(get "$k")
        if is_true "$v"; then
            pass "$name: $k = $v"
        elif [ "$has_gpu" -eq 1 ] && [ "$has_nic" -eq 1 ]; then
            fail "$name: $k = ${v:-not set}" "Needed for P2P between the GPU and the NIC in the VM: set $k = \"TRUE\" in the VM's advanced settings (VM powered off)"
        else
            info "$name: $k = ${v:-not set} (only matters with both a GPU and an RDMA NIC in the VM)"
        fi
    done
    v=$(get pciPassthru.use64bitMMIO); s=$(get pciPassthru.64bitMMIOSizeGB)
    [ -n "$v$s" ] && detail "pciPassthru.use64bitMMIO = ${v:-unset}, pciPassthru.64bitMMIOSizeGB = ${s:-unset}"
    mem=$(get memSize); min=$(get sched.mem.min); pin=$(get sched.mem.pin)
    if is_true "$pin" || { [ -n "$mem" ] && [ -n "$min" ] && [ "$min" -ge "$mem" ] 2>/dev/null; }; then
        pass "$name: memory fully reserved"
    else
        warn "$name: memory not fully reserved (memSize ${mem:-?} MB, sched.mem.min ${min:-0})" "Passthrough and vGPU VMs need all guest memory reserved ('Reserve all guest memory')"
    fi
done <"$VMS_RAW"
[ -s "$LOGDIR/.vms-found" ] || {
    if [ -n "$VM" ]; then fail "VM '$VM' not found (vim-cmd vmsvc/getallvms)"
    else info "No VM with a vGPU, passthrough or SR-IOV device"; fi
}
# Recount from the report (robust whatever ran in a subshell)
N_PASS=$(grep -c '^  \[PASS\]' "$REPORT"); N_FAIL=$(grep -c '^  \[FAIL\]' "$REPORT"); N_WARN=$(grep -c '^  \[WARN\]' "$REPORT")
rm -f "$LOGDIR/.vms-found"

# -------------------------------------------------------------- summary ---
section "Summary"
out "  $N_PASS passed, $N_FAIL failed, $N_WARN warnings"
if [ "$N_FAIL" -gt 0 ] || [ "$N_WARN" -gt 0 ]; then
    list=$(grep '^  \[FAIL\]' "$REPORT"; grep '^  \[WARN\]' "$REPORT")   # read fully before appending
    out ""
    out "$list"
fi
out ""
out "  Logs: $LOGDIR"

# --------------------------------------------------------------- bundle ---
# Same rules as gdcheck.sh: redacted by default with its redactor; never an unredacted
# fallback. The redaction map stays in $LOGDIR.
bundle_error() {
    echo "  [FAIL] No support bundle made: $1" >&2
    [ -n "${2:-}" ] && echo "      -> $2" >&2
    exit 3
}
parent=$(dirname "$LOGDIR"); base=$(basename "$LOGDIR")
STAGE=$(mktemp -d 2>/dev/null || { d=/tmp/esxi-gdcheck.$$; mkdir -m 700 "$d" && echo "$d"; }) \
    || bundle_error "couldn't create a temporary directory"
if [ $REDACT -eq 1 ]; then
    if [ -n "$REDACTOR" ]; then   # given: that one or nothing
        [ -r "$REDACTOR" ] || bundle_error "--redactor $REDACTOR can't be read"
    else   # next to this script; in a clone, src/gpudirect/; installed (uv), the package's
        for g in "$SELF_DIR/redact.py" "$SELF_DIR/../src/gpudirect/redact.py" "$SELF_DIR/../../redact.py"; do
            [ -r "$g" ] && { REDACTOR=$g; break; }
        done
        [ -n "$REDACTOR" ] || bundle_error "the redactor (redact.py) not found next to this script" \
            "Copy src/gpudirect/redact.py from gpu-direct-tests here, pass --redactor PATH, or re-run with --no-redact"
    fi
    PY=$(command -v python3 || command -v python) || bundle_error "no python on this host to run the redactor" "Re-run with --no-redact"
    cp "$REDACTOR" "$LOGDIR/redact.py" || bundle_error "couldn't copy the redactor to $LOGDIR"
    # VM names are identifying too: redact them like hostnames
    set -- "self=$HOST" "host=$(hostname 2>/dev/null)" "domain=$(hostname -d 2>/dev/null)"
    while IFS= read -r n; do [ -n "$n" ] && set -- "$@" "host=$n"; done <"$NAMES"   # not a pipe: keeps set --
    # base names its own output dir after itself; the redactor skips these helper files
    base=$("$PY" -I "$LOGDIR/redact.py" "$LOGDIR" "$STAGE" "$LOGDIR/redaction-map.txt" "$base" "$@" 2>"$LOGDIR/redact-errors.log") \
        && [ -n "$base" ] && [ -d "$STAGE/$base" ] \
        || bundle_error "redaction failed (see $LOGDIR/redact-errors.log)" "Re-run with --no-redact to bundle the logs unredacted"
else
    cp -a "$LOGDIR" "$STAGE/$base" 2>/dev/null || cp -r "$LOGDIR" "$STAGE/$base" || bundle_error "couldn't copy $LOGDIR"
    rm -f "$STAGE/$base/redact.py" "$STAGE/$base/redaction-map.txt" "$STAGE/$base/redact-errors.log"
fi
tgz="$parent/$base.tgz"
if tar czf "$tgz" -C "$STAGE" "$base" 2>/dev/null; then
    out "  To get help, send this file: $tgz"
    if [ $REDACT -eq 1 ]; then
        echo "  (Redacted: host and VM names, IPs, MACs/GUIDs, serials and UUIDs are placeholders;"
        echo "   $LOGDIR/redaction-map.txt maps them back: keep that file to yourself)"
    else
        echo "  (NOT redacted: it contains host and VM names, addresses and hardware serials)"
    fi
else
    rm -f "$tgz"
    bundle_error "tar couldn't write $tgz"
fi

[ "$N_FAIL" -gt 0 ] && exit 1
exit 0
