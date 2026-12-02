# install-deps.sh's peermem_stale before it moved to gpudirect.peermem (from d9e7f38), with the OFED
# paths under $R. tests/test_peermem_equiv.py checks the Python port gives the same answers.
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
    for d in $R/usr/src/ofa_kernel/"$(uname -m)"/"$KVER" $R/usr/src/ofa_kernel/"$KVER" $R/usr/src/ofa_kernel/default \
             $R/var/lib/dkms/mlnx-ofed-kernel; do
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
