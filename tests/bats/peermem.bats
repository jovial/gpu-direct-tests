#!/usr/bin/env bats
# The nvidia_peermem decisions (gpudirect.peermem) as the scripts use them.
load helpers
SYM=ib_register_peer_memory_client

setup() {
    common_setup
    command -v as >/dev/null || skip "needs as (binutils)"
    # m.ko imports $SYM at 0xaabbccdd (as nvidia_peermem) and exports it at 0x1badb002 (as ib_core)
    cat >"$T/m.s" <<X
.section __versions,"a"
1: .long 2f-1b
   .long 0xaabbccdd
   .asciz "$SYM"
   .balign 4
2:
.globl __crc_$SYM
.set __crc_$SYM, 0x1badb002
X
    as --64 -o "$T/m.ko" "$T/m.s"
    KV=6.8.0-99-test
    OFA=$T/root/usr/src/ofa_kernel/default
    mkdir -p "$OFA" "$T/lib/updates"
    cp "$T/m.ko" "$T/lib/updates/ib_core.ko"
    stub modinfo 'case "$*" in
        *filename*nvidia_peermem) echo "'"$T"'/m.ko" ;;
        *filename*ib_core) echo "'"$T"'/lib/updates/ib_core.ko" ;;
    esac'
}
symvers() { printf '%s\t%s\tdrivers/infiniband/core/ib_core\tEXPORT_SYMBOL\t\n' "$1" "$SYM" >"$OFA/Module.symvers"; }

@test "install-deps peermem_stale: built against another OFED's Module.symvers -> rebuild" {
    symvers 0x12345678
    run in_script install-deps.sh "KVER=$KV OFA_ROOT=$T/root OFED_DIAG=stale
        peermem_stale && echo \"stale: \$PEERMEM_STALE_WHY\""
    assert_output "stale: was built against a different OFED (its $SYM symbol version 0xaabbccdd isn't the one in $OFA/Module.symvers)"
}

@test "install-deps peermem_stale: matches Module.symvers but not the installed ib_core -> symvers_bad" {
    symvers 0xaabbccdd
    stub dmesg 'exit 0'
    run in_script install-deps.sh "KVER=$KV OFA_ROOT=$T/root OFED_DIAG=ok
        peermem_stale || echo \"rc=\$? bad=\$PEERMEM_SYMVERS_BAD: \$PEERMEM_SYMVERS_DETAIL\""
    assert_output "rc=1 bad=1: the installed OFED ib_core exports $SYM version 0x1badb002, nvidia_peermem expects 0xaabbccdd, and $OFA/Module.symvers (what a rebuild uses) has 0xaabbccdd"
}

@test "install-deps: ofa_info and peer_exporter read OFED's Module.symvers" {
    printf '0x1\t%s\tdrivers/infiniband/core/ib_uverbs\tEXPORT_SYMBOL\t\n' "$SYM" >"$OFA/Module.symvers"
    run in_script install-deps.sh "KVER=$KV OFA_ROOT=$T/root; ofa_info; echo \"\$OFA_USED \$OFA_SYMVERS_CRC\"; peer_exporter"
    assert_output "$OFA 0x00000001
ib_uverbs"
}

@test "peermem-check: OFED updated after nvidia_peermem was built -> rebuild" {
    symvers 0x1badb002
    touch -d 2020-01-01 "$T/m.ko"
    stub modprobe 'exit 1'
    for c in dkms dmesg lsinitramfs unmkinitramfs; do stub $c 'exit 0'; done
    stub find "case \"\$*\" in *'-name Module.symvers'*) echo '$OFA/Module.symvers' ;; esac"
    run bash -c "sed 's|^OFA_ROOT=\"\"|OFA_ROOT=$T/root|' '$REPO/tools/peermem-check.sh' >'$T/pc.sh'
        GPUDIRECT_SRC='$REPO/src' bash '$T/pc.sh' -k $KV"
    [[ $status -eq 1 ]]
    assert_contains "expects $SYM 0xaabbccdd"
    assert_contains "exports $SYM 0x1badb002"
    assert_contains "* 0x1badb002 $OFA/Module.symvers"
    assert_contains "✘ nvidia_peermem expects 0xaabbccdd, but the installed OFED ib_core exports 0x1badb002"
    assert_contains "changed after nvidia_peermem was built (OFED updated since), so a rebuild should fix it"
    assert_contains "Re-run with --fix to do this."
}

@test "gdcheck: a failed load's kernel messages pick the hint" {
    run in_script gdcheck.sh "gpy_kv km KIND SYMBOL < <(gpy gpudirect.peermem dmesg 'nvidia_peermem: disagrees about version of symbol nvidia_p2p_put_pages'); echo \"\$km_KIND \$km_SYMBOL\""
    assert_output "other nvidia_p2p_put_pages"
}
