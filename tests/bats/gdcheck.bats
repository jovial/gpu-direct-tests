#!/usr/bin/env bats
# gdcheck.sh helpers, and the support bundle: redacted, or none at all.
load helpers

setup() {
    common_setup
    LOGDIR=$T/gdcheck-gpunode7-20261202
    mkdir -p "$LOGDIR/diag"
    echo "gpunode7 10.1.2.37 /home/jdoe/x" >"$LOGDIR/gdcheck-report.txt"
    echo "ens65 10.1.2.37/24" >"$LOGDIR/diag/ip-addr.log"
    stub hostname 'case "$1" in -s) echo gpunode7 ;; -f) echo gpunode7.corp.example ;; -d) echo corp.example ;; esac'
    stub logname 'echo jdoe'
    PRE="setup_output; LOGDIR=$LOGDIR REDACT=1 TESTDIRS=()"
}

@test "gdsio_tp: the last Throughput line; none -> empty" {
    printf 'IoType: READ Throughput: 1.5 GiB/sec x\nIoType: READ Throughput: 3.215 GiB/sec, Avg\n' >"$T/log"
    run in_script gdcheck.sh "gdsio_tp '$T/log'"
    assert_output "3.215 GiB/sec"
    : >"$T/empty"
    run in_script gdcheck.sh "gdsio_tp '$T/empty'"
    assert_output ""
}

@test "tp_ratio: unit conversion; zero or empty gives nothing" {
    run in_script gdcheck.sh 'tp_ratio "3.2 GiB/sec" "1.6 GiB/sec"; tp_ratio "900 MiB/sec" "1.8 GiB/sec"
        tp_ratio "1 TiB/sec" "512 GiB/sec"; tp_ratio "1048576 KiB/sec" "1 GiB/sec"; tp_ratio "" "1 GiB/sec"; tp_ratio "0 GiB/sec" "1 GiB/sec"'
    assert_output "2.0
0.5
2.0
1.0"
}

@test "make_bundle: redacted bundle hides host, IPs and user; helper files left out" {
    : >"$LOGDIR/.created-dirs"
    echo secret >"$LOGDIR/redaction-map.txt"
    cd "$T"
    run in_script gdcheck.sh "$PRE; make_bundle"
    assert_success
    # the bundle's own name is redacted too
    assert_contains "send this file: $T/gdcheck-host1-20261202.tgz"
    [[ ! -e $LOGDIR.tgz ]]
    mkdir "$T/x"
    tar xzf "$T/gdcheck-host1-20261202.tgz" -C "$T/x"
    [[ -d $T/x/gdcheck-host1-20261202 ]]
    ! grep -rq -e gpunode7 -e 10.1.2.37 -e /home/jdoe "$T/x"
    [[ ! -e $T/x/gdcheck-host1-20261202/redaction-map.txt && ! -e $T/x/gdcheck-host1-20261202/.created-dirs ]]
    grep -q gpunode7 "$LOGDIR/redaction-map.txt"
}

@test "make_bundle: if redaction fails, no bundle at all" {
    mkdir -p "$T/broken/gpudirect"
    : >"$T/broken/gpudirect/__init__.py"
    for behaviour in 'raise SystemExit(1)' 'print("name-but-no-dir")' 'pass'; do
        echo "$behaviour" >"$T/broken/gpudirect/redact.py"
        run in_script gdcheck.sh "GPUDIRECT_SRC=$T/broken; $PRE; make_bundle; echo rc=\$? stage=\$STAGE"
        assert_contains "No support bundle made: redaction failed"
        assert_contains "rc=1 stage="
        [[ -z $(find "$T" -maxdepth 1 -name '*.tgz') ]]
    done
}

@test "make_bundle --no-redact: plain copy without the helper files" {
    echo secret >"$LOGDIR/redaction-map.txt"
    run in_script gdcheck.sh "setup_output; LOGDIR=$LOGDIR REDACT=0; make_bundle"
    assert_success
    assert_contains "NOT redacted"
    mkdir "$T/x"
    tar xzf "$LOGDIR.tgz" -C "$T/x"
    grep -q gpunode7 "$T/x/gdcheck-gpunode7-20261202/gdcheck-report.txt"
    [[ ! -e $T/x/gdcheck-gpunode7-20261202/redaction-map.txt ]]
}

@test "make_bundle: unwritable destination: tar fails, no partial bundle" {
    [[ $EUID -ne 0 ]] || skip "root can write anywhere"
    chmod 555 "$T"
    run in_script gdcheck.sh "$PRE; make_bundle; echo rc=\$?"
    chmod 755 "$T"
    assert_contains "No support bundle made: tar couldn't write"
    assert_contains "rc=1"
    [[ -z $(find "$T" -maxdepth 1 -name '*.tgz') ]]
}
