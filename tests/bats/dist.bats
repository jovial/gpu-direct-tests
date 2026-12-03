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

@test "piped into bash (no file to read the helpers from): stops with exit 2 and says why" {
    cd "$T"
    run bash -c 'bash -s -- -k 6.8.0-1 <"$1"' x "$D/peermem-check.sh"   # (as curl ... | bash -s -- ARGS)
    [[ $status -eq 2 ]]
    assert_contains "Download the script, then run it from the file"
    run bash -c 'source "$1"; GPUDIRECT_SRC=zip:/nonexistent gpy gpudirect.peermem dmesg x' x "$D/peermem-check.sh"
    [[ $status -eq 2 ]]
    refute_contains Traceback
}

