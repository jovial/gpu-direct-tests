#!/usr/bin/env bats
# tools/build-dist.py: single-file scripts that work copied on their own.
load helpers

# DIST=dir tests files already built there (CI: the ones it publishes); else they're built here
setup_file() {
    if [[ -n ${DIST:-} ]]; then
        export D=$DIST VER=""
    else
        export D=$BATS_FILE_TMPDIR/dist VER=v9.9.9-test
        python3 "$BATS_TEST_DIRNAME/../../tools/build-dist.py" --out "$D" --version "$VER" >/dev/null
    fi
}
setup() { common_setup; }

GPY=(gdcheck.sh install-deps.sh peermem-check.sh gds-bench.sh)

@test "build: every file is there, and the same sources give the same bytes" {
    for f in "${GPY[@]}" gdr-vm-test.sh gdr-verify.c gdr-perftest-2node.sh esxi-gdcheck.sh redact.py SHA256SUMS; do
        [[ -f $D/$f ]] || { echo "missing $f"; return 1; }
    done
    python3 "$REPO/tools/build-dist.py" --out "$T/a" --version v1 >/dev/null
    python3 "$REPO/tools/build-dist.py" --out "$T/b" --version v1 >/dev/null
    diff "$T/a/SHA256SUMS" "$T/b/SHA256SUMS"
    (cd "$D" && sha256sum -c --quiet SHA256SUMS)
}

@test "each script, copied alone, runs its helpers from its own zip (not the cwd or PYTHONPATH)" {
    mkdir -p "$T/evil/gpudirect" "$T/alone"
    for m in json re runpy gpudirect/__init__ gpudirect/cufile; do echo 'print("PWNED")' >"$T/evil/$m.py"; done
    cd "$T/evil"
    export PYTHONPATH=$T/evil
    for s in "${GPY[@]}"; do
        cp "$D/$s" "$T/alone/$s"
        run bash -c 'set -uo pipefail; source "$1"; gpy_check; echo "build=$GPUDIRECT_BUILD"; gpy gpudirect.cufile show "$2"' x "$T/alone/$s" "$FIX/cufile.json"
        assert_success
        refute_contains PWNED
        assert_contains "build=${VER:-}"
        refute_contains "build=
"
        assert_contains "allow_compat_mode=true"
    done
}

@test "the built scripts run: --help as the originals, and sourcing stops before the zip" {
    local orig
    for s in "${GPY[@]}"; do
        orig=$(ls "$REPO/$s" "$REPO/tools/$s" 2>/dev/null | head -1)
        run bash "$orig" --help
        local want_status=$status want_output=$output
        run bash "$D/$s" --help
        [[ $status -eq $want_status && $output == "$want_output" && -n $output ]] || { echo "$s differs"; return 1; }
        run bash -c 'source "$1"; echo sourced' x "$D/$s"
        assert_output sourced
    done
}

@test "a built script's exit status is the script's own" {
    run bash "$D/peermem-check.sh" --bogus
    [[ $status -eq 2 ]]
}

@test "piped into bash (curl ... | sudo bash -s -- ARGS): runs, and commands can't read the script" {
    command -v as >/dev/null || skip "needs as (binutils)"
    local SYM=ib_register_peer_memory_client
    printf '.section __versions,"a"\n1: .long 2f-1b\n.long 0xaabbccdd\n.asciz "%s"\n.balign 4\n2:\n.globl __crc_%s\n.set __crc_%s, 0x1badb002\n' \
        "$SYM" "$SYM" "$SYM" >"$T/m.s"
    as --64 -o "$T/m.ko" "$T/m.s"
    mkdir -p "$T/lib/updates"
    cp "$T/m.ko" "$T/lib/updates/ib_core.ko"
    stub modinfo 'case "$*" in
        *filename*nvidia_peermem) echo "'"$T"'/m.ko" ;;
        *filename*ib_core) echo "'"$T"'/lib/updates/ib_core.ko" ;;
    esac'
    stub modprobe 'exit 1'
    # every command that might read stdin records what it got there
    for c in dkms dmesg lsinitramfs unmkinitramfs find; do stub $c "cat >>'$T/stdin-seen'; exit 0"; done
    cd "$T"
    run bash -c 'bash -s -- -k 6.8.0-99-test <"$1"' x "$D/peermem-check.sh"
    [[ $status -eq 1 ]]
    assert_contains "expects $SYM 0xaabbccdd"          # (gpudirect.kmod, from the embedded zip)
    assert_contains "✘ nvidia_peermem expects 0xaabbccdd, but the installed OFED ib_core exports 0x1badb002"
    [[ ! -s $T/stdin-seen ]] || { echo "a command read the script from stdin:"; head -3 "$T/stdin-seen"; return 1; }
}

@test "a copy that lost its helpers stops with exit 2 and says so" {
    run bash -c 'source "$1"; GPUDIRECT_ZIP=""; gpy_check' x "$D/peermem-check.sh"
    [[ $status -eq 2 ]]
    assert_contains "lost its Python helpers"
}

@test "a payload over 64 KiB still reaches python through a pipe (not a temp file)" {
    # (a here-string this big would be a temp file; the wrapper checks what python's fd 9 is)
    printf '#!/usr/bin/env bash\n[[ -p /dev/fd/9 ]] || { echo "fd 9 is not a pipe: $(readlink /dev/fd/9)" >&2; exit 99; }\nexec python3 "$@"\n' >"$T/py"
    chmod +x "$T/py"
    run bash -c 'source "$1"; printf -v pad "%100000s" ""; GPUDIRECT_ZIP+=$pad   # (padding base64 ignores)
        GPUDIRECT_PY=$2 gpy gpudirect.peermem dmesg "x: disagrees about version of symbol foo"' x "$D/peermem-check.sh" "$T/py"
    assert_success
    assert_output "KIND=other
SYMBOL=foo"
}

@test "confirm: piped, with a terminal: the answer comes from it, and the tty is closed again" {
    command -v script >/dev/null || skip "needs script (util-linux)"
    local code='source "$1"; SCRIPT_ON_STDIN=1; confirm "Apply? " </dev/null && echo ANSWER-YES || echo ANSWER-NO
        ls -l /proc/$$/fd | grep -cE "/dev/(pts|tty)" >"$2"'
    printf 'y\n' >"$T/in"
    run script -qec "bash -c '$code' x '$REPO/install-deps.sh' '$T/fds'" /dev/null <"$T/in"
    assert_contains ANSWER-YES
    # (stdin, stdout, stderr: the terminal script made; no extra fd left open on it)
    [[ $(cat "$T/fds") -le 3 ]] || { ls -l /proc/self/fd; cat "$T/fds"; return 1; }
}
