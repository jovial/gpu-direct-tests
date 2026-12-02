#!/usr/bin/env bats
# The scripts must be sourceable (for these tests) without running anything.
load helpers
setup() { common_setup; cd "$T"; }

no_new_files() { [[ -z $(ls -A "$T" | grep -v '^bin$') ]]; }

@test "install-deps.sh: sourcing defines functions, runs nothing, sets no traps" {
    run in_script install-deps.sh 'declare -F plan cufile_wanted do_cufile ko_modversions gpy >/dev/null; trap -p EXIT; echo ok'
    assert_success
    assert_output ok
    no_new_files
}

@test "gdcheck.sh: sourcing defines functions, writes no log dir, sets no traps" {
    run in_script gdcheck.sh 'declare -F check_gds make_bundle setup_output gpy >/dev/null; trap -p EXIT; echo ok'
    assert_success
    assert_output ok
    no_new_files
}

@test "peermem-check.sh: sourcing defines functions and MISSING_TOOLS, prints nothing" {
    run in_script tools/peermem-check.sh 'declare -F expects exports readable >/dev/null; declare -p MISSING_TOOLS'
    assert_success
    assert_output 'declare -A MISSING_TOOLS=()'
}

@test "gpy runs the package from src/, not from the current directory or PYTHONPATH" {
    mkdir -p "$T/evil/gpudirect"
    echo 'print("PWNED")' >"$T/evil/gpudirect/__init__.py"
    cp "$T/evil/gpudirect/__init__.py" "$T/evil/gpudirect/cufile.py"
    # stdlib names the helpers import: without -I these would run from the cwd / PYTHONPATH
    for m in json re runpy; do echo 'print("PWNED")' >"$T/evil/$m.py"; done
    cd "$T/evil"
    export PYTHONPATH=$T/evil
    run in_script install-deps.sh "gpy gpudirect.cufile show '$FIX/cufile.json'"
    assert_success
    refute_contains PWNED
    assert_contains allow_compat_mode=true
}

@test "esxi-gdcheck.sh makes a redacted bundle with the redactor from the clone" {
    for c in esxcli vim-cmd vmware localcli; do stub "$c"; done
    run sh "$REPO/tools/esxi-gdcheck.sh" --logdir "$T/esxi-myesx"
    assert_contains "To get help, send this file: $T/esxi-myesx.tgz"
    assert_contains "(Redacted:"
    [[ -f $T/esxi-myesx.tgz ]]
}

@test "esxi-gdcheck.sh: no redactor, no bundle (exit 3)" {
    for c in esxcli vim-cmd vmware localcli; do stub "$c"; done
    mkdir "$T/alone"
    cp "$REPO/tools/esxi-gdcheck.sh" "$T/alone/"
    run sh "$T/alone/esxi-gdcheck.sh" --logdir "$T/esxi-x"
    [[ $status -eq 3 ]]
    assert_contains "No support bundle made"
    [[ ! -e $T/esxi-x.tgz ]]
}
