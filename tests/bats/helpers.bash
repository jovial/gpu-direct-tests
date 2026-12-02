# Shared helpers for the bats tests. Each test gets a scratch dir ($T) and a stub bin dir
# ($T/bin) that is first on PATH, so external commands can be faked per test.

REPO=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
FIX=$REPO/tests/fixtures

common_setup() {
    T=$BATS_TEST_TMPDIR
    mkdir -p "$T/bin"
    export PATH="$T/bin:$PATH"
}

# stub NAME [SCRIPT]: a fake command; SCRIPT (bash, gets "$@") defaults to doing nothing
stub() {
    printf '#!/usr/bin/env bash\n%s\n' "${2:-:}" >"$T/bin/$1"
    chmod +x "$T/bin/$1"
}
# stub_out NAME FILE: a fake command that prints FILE
stub_out() { stub "$1" "cat '$2'"; }

# in_script SCRIPT CODE: run CODE (bash) after sourcing SCRIPT (relative to the repo) in a fresh
# bash with the script's own strict mode, as in a real run. Use with bats' run:
#   run in_script install-deps.sh 'same_net 10.0.0.1 10.0.0.9 24'
in_script() {
    local script=$1 code=$2 mode="set -euo pipefail"
    [[ $script == tools/peermem-check.sh ]] && mode="set -uo pipefail"
    [[ $script == gdcheck.sh ]] && mode="set -o pipefail"
    bash -c "$mode; source \"\$1\"; $mode; $code" in_script "$REPO/$script"
}

# assert helpers (bats-assert style, without the dependency)
assert_success() { [[ $status -eq 0 ]] || { echo "expected success, got status $status; output:"; echo "$output"; return 1; }; }
assert_failure() { [[ $status -ne 0 ]] || { echo "expected failure, got 0; output:"; echo "$output"; return 1; }; }
assert_output() { [[ $output == "$1" ]] || { printf 'expected output:\n%s\ngot:\n%s\n' "$1" "$output"; return 1; }; }
assert_line() { local l; for l in "${lines[@]}"; do [[ $l == "$1" ]] && return 0; done; printf 'no line %q in:\n%s\n' "$1" "$output"; return 1; }
assert_contains() { [[ $output == *"$1"* ]] || { printf 'expected to contain %q, got:\n%s\n' "$1" "$output"; return 1; }; }
refute_contains() { [[ $output != *"$1"* ]] || { printf 'expected NOT to contain %q, got:\n%s\n' "$1" "$output"; return 1; }; }
