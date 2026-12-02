#!/usr/bin/env bats
# The bash/Python boundary: every script's copy of the gpy block is the same, and each script reads
# exactly the KEY=value lines its Python helper prints (a renamed key fails here).
load helpers

setup() { common_setup; }

GPY_SCRIPTS=(install-deps.sh gdcheck.sh tools/peermem-check.sh tools/gds-bench.sh)

# the gpy block of a script, without its one per-script line (where src/ is)
gpy_block() {
    sed -n '/^# Python helpers (src\/gpudirect/,/^# ---- end of the gpy block/p' "$REPO/$1" | grep -v '^GPUDIRECT_SRC='
}
# keys a helper printed (stdin)
keys() { sed -n 's/^\([A-Z][A-Z_]*\)=.*/\1/p' | sort -u | paste -sd' ' -; }
# keys a script reads with "gpy_kv PREFIX KEY..." (the first such call with that prefix)
reads() { grep -v "^ *#" "$REPO/$1" | grep -o "gpy_kv $2 [A-Z_@ ]*" | head -1 | cut -d' ' -f3- | tr -d @ | tr ' ' '\n' | grep . | sort -u | paste -sd' ' -; }
py() { GPUDIRECT_SRC=$REPO/src in_script gdcheck.sh "gpy $*"; }

@test "every script's gpy block is the same" {
    local ref s
    ref=$(gpy_block install-deps.sh)
    [[ $(wc -l <<<"$ref") -gt 30 ]]
    for s in "${GPY_SCRIPTS[@]}"; do
        diff <(echo "$ref") <(gpy_block "$s") || { echo "differs: $s"; return 1; }
    done
}

@test "netsel plan: install-deps reads every key" {
    local a b
    a=$(py "gpudirect.netsel plan --cufile '$FIX/cufile.json' --rdma-ips '10.0.0.1 ens1 mlx5_0/1 24'" | keys)
    b=$(py "gpudirect.netsel plan --cufile '$FIX/cufile.json'" | keys)
    [[ $(printf '%s\n' $a $b | sort -u | paste -sd' ' -) == "$(reads install-deps.sh CUFILE)" ]]
}

@test "peermem ofa: install-deps and peermem-check read every key" {
    local out
    out=$(py "gpudirect.peermem ofa arch=x86_64 kver=k" | keys)
    [[ $out == "$(reads install-deps.sh OFA)" ]]
    [[ $out == "$(reads tools/peermem-check.sh OFA)" ]]
}

@test "peermem stale and dmesg: the callers read every key" {
    [[ $(py "gpudirect.peermem stale no_import=1" | keys) == "$(reads install-deps.sh v)" ]]
    [[ $(py "gpudirect.peermem dmesg x" | keys) == "$(reads gdcheck.sh km)" ]]
}

@test "peermem verdict: peermem-check reads every key" {
    local seen=" " out k
    for args in "kver=k missing=zstd" "kver=k pcrc=0x1 icrc=0x1" "kver=k pcrc=0x1 icrc=0x2 stale_build=1"; do
        out=$(py "gpudirect.peermem verdict $args")
        for k in $(keys <<<"$out"); do seen+="$k "; done
    done
    for k in $seen; do
        case $k in
            BAD|GOOD|NOTE|SAY) grep -qE "(^|[ ;])$k\) " "$REPO/tools/peermem-check.sh" ;;   # its case on each line
            *) [[ " $(reads tools/peermem-check.sh V) " == *" $k "* ]] ;;
        esac || { echo "peermem-check ignores $k"; return 1; }
    done
}

@test "gpy_kv: stray lines (stderr, '=x', lowercase) are ignored, even under set -e" {
    run in_script install-deps.sh 'gpy_kv X A B@ <<<"=oops
Traceback (most recent call last): x=1
lower=1
A=1=2
B=y"; declare -p X_A X_B'
    assert_success
    assert_output 'declare -- X_A="1=2"
declare -a X_B=([0]="y")'
}
