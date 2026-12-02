#!/usr/bin/env bats
# Argument handling, run as the real scripts (not sourced).
load helpers
setup() { common_setup; cd "$T"; }

@test "an option missing its value fails with status 2, without hanging" {
    for c in "gdcheck.sh --logdir" "gdcheck.sh -g" "gdcheck.sh --only" "install-deps.sh --cuda" \
             "install-deps.sh --cufile-addrs" "tools/peermem-check.sh -k" "tools/gds-bench.sh -D" \
             "tools/gdr-vm-test.sh --peer" "tools/gdr-perftest-2node.sh server -d"; do
        run timeout 10 bash $REPO/$c
        [[ $status -eq 2 ]] || { echo "$c: status $status: $output"; return 1; }
        assert_contains "needs a value"
    done
}

@test "unknown options fail with status 2" {
    for s in gdcheck.sh install-deps.sh tools/peermem-check.sh; do
        run timeout 10 bash "$REPO/$s" --bogus
        [[ $status -eq 2 ]] || { echo "$s: status $status"; return 1; }
    done
}

@test "install-deps.sh: bad --driver-branch and --cuda values" {
    run bash "$REPO/install-deps.sh" --driver-branch x
    [[ $status -eq 2 ]]; assert_contains "bad --driver-branch"
    run bash "$REPO/install-deps.sh" --cuda 13
    [[ $status -eq 2 ]]; assert_contains "bad --cuda"
    run bash "$REPO/install-deps.sh" --cuda 13.0 --dry-run
    refute_contains "bad --cuda"
}

@test "gdcheck.sh --only takes gdr or gds" {
    run bash "$REPO/gdcheck.sh" --only foo
    [[ $status -eq 2 ]]
}

@test "--help works for every script" {
    for s in gdcheck.sh install-deps.sh tools/peermem-check.sh; do
        run bash "$REPO/$s" --help
        assert_success
        [[ -n $output ]]
    done
}
