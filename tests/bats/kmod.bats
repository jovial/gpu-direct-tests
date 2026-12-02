#!/usr/bin/env bats
# The scripts read module symbol versions through gpudirect.kmod (gpy).
load helpers
SYM=ib_register_peer_memory_client

setup() {
    common_setup
    command -v as >/dev/null || skip "needs as (binutils)"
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
    xz -k "$T/m.ko"
}

@test "install-deps: ko_modversions and ko_export_crc, plain and .xz" {
    for f in m.ko m.ko.xz; do
        run in_script install-deps.sh "ko_modversions '$T/$f'; ko_export_crc '$T/$f' $SYM; ko_export_crc '$T/$f' nope"
        assert_output "0xaabbccdd $SYM
0x1badb002"
    done
}

@test "install-deps: unreadable module gives nothing, not an error" {
    echo junk >"$T/bad.ko"
    stub modprobe 'exit 1'
    run in_script install-deps.sh "ko_modversions '$T/bad.ko' || true; ko_export_crc '$T/bad.ko' $SYM; echo end"
    assert_output end
}

@test "peermem-check: expects/exports, and a .zst with no zstd is recorded as a missing tool" {
    run in_script tools/peermem-check.sh "expects '$T/m.ko.xz'; exports '$T/m.ko'"
    assert_output "0xaabbccdd
0x1badb002"
    cp "$T/m.ko" "$T/m.ko.zst"
    mkdir "$T/py"
    ln -s "$(command -v python3)" "$T/py/python3"
    run in_script tools/peermem-check.sh "PATH=$T/bin:$T/py; command -v zstd && exit 9
        readable '$T/m.ko.zst' || echo unreadable; declare -p MISSING_TOOLS"
    assert_output 'unreadable
declare -A MISSING_TOOLS=([zstd]="1" )'
}

@test "gdcheck: peermem_build_diag reports the expected and exported CRCs" {
    # m.ko both imports the symbol (as nvidia-peermem does) and exports it (as ib_core does)
    stub find "case \$* in *nvidia-peermem*) echo '$T/m.ko.xz';; esac"
    stub modinfo "[ \"\$2\" = filename ] && [ \"\$3\" = ib_core ] && echo '$T/m.ko'; exit 0"
    for c in lsinitramfs dkms dmesg dpkg rpm; do stub $c 'exit 0'; done
    run in_script gdcheck.sh peermem_build_diag
    assert_contains "$T/m.ko.xz  expects 0xaabbccdd"
    assert_line "   exports $SYM version: 0x1badb002"
}

@test "gdcheck: peermem_build_diag says so when a module has no versions or can't be read" {
    echo junk >"$T/bad.ko"
    stub find "case \$* in *nvidia-peermem*) echo '$T/bad.ko';; esac"
    stub modinfo "[ \"\$3\" = ib_core ] && echo '$T/bad.ko'; exit 0"
    stub modprobe 'exit 1'
    for c in lsinitramfs dkms dmesg dpkg rpm; do stub $c 'exit 0'; done
    run in_script gdcheck.sh peermem_build_diag
    assert_contains "expects (none: built without OFED)"
    assert_contains "exports $SYM version: (not found, or unreadable"
}
