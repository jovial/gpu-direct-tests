#!/usr/bin/env bats
# install-deps.sh's cufile.json step: collecting NIC addresses and applying the plan.
load helpers

setup() {
    common_setup
    cp "$FIX/cufile.json" "$T/cufile.json"
    # (PHASE=apply: do_cufile runs in the apply phase, where warn() prints)
    # Two ACTIVE ports (one with a VLAN on top) and a DOWN one
    stub rdma 'cat <<X
link mlx5_0/1 state ACTIVE physical_state LINK_UP netdev ens65
link mlx5_1/1 state ACTIVE physical_state LINK_UP netdev ens66
link mlx5_2/1 state DOWN physical_state DISABLED netdev ens67
link mlx5_3/1 state ACTIVE physical_state LINK_UP
X'
    stub ip 'case "$*" in
        *"dev ens65 "*) echo "3: ens65    inet 10.99.1.94/24 brd 10.99.1.255 scope global ens65" ;;
        *"dev ens65.100 "*) echo "5: ens65.100    inet 10.50.0.4/24 scope global ens65.100" ;;
        *"dev ens66 "*) echo "4: ens66    inet 10.99.1.243/24 scope global ens66" ;;
        *"dev ens67 "*) echo "6: ens67    inet 172.16.0.5/24 scope global ens67" ;;
    esac'
    mkdir -p "$T/sys/ens65/upper_ens65.100" "$T/sys/ens66"
    stub weka 'case "$*" in
        "local ps") printf "CONTAINER  STATE    DISABLED\nclient     Running  False\n" ;;
        "local resources -C client") cat "'"$FIX"'/weka-local-resources.txt" ;;
    esac'
    printf '10.99.1.10/fs /mnt/w wekafs rw 0 0\n' >"$T/mounts"
    VARS="PHASE=apply SYS_NET=$T/sys PROC_MOUNTS=$T/mounts CUFILE_JSON=$T/cufile.json STATE_DIR=$T/state STATE=$T/state/install-state BACKUP_DIR=$T/state/backup"
}

@test "rdma_ipv4s: ACTIVE ports with a netdev, including stacked devices" {
    run in_script install-deps.sh "$VARS; rdma_ipv4s"
    assert_success
    assert_output "10.99.1.94 ens65 mlx5_0/1 24
10.50.0.4 ens65.100 mlx5_0/1 24
10.99.1.243 ens66 mlx5_1/1 24"
}

@test "rdma_ipv4s: no rdma tool, no output" {
    rm "$T/bin/rdma"
    run in_script install-deps.sh "$VARS; PATH=$T/bin; command -v rdma && exit 9; rdma_ipv4s"   # (only the stubs: the host may have rdma)
    assert_success
    assert_output ""
}

@test "weka_resources: only running containers; no weka, no output" {
    run in_script install-deps.sh "weka_resources"
    assert_contains "NET DEVICE"
    rm "$T/bin/weka"
    run in_script install-deps.sh "PATH=$T/bin; weka_resources"   # (only the stubs: the host may have weka)
    assert_success
    assert_output ""
}

@test "cufile_wanted: plan from the system's NICs and Weka's" {
    run in_script install-deps.sh "$VARS; RDMA_IPS=\$(rdma_ipv4s) WEKA_RES=\$(weka_resources); cufile_wanted
        printf '%s\n' \"\${CUFILE_SET[@]}\" \"want=\$CUFILE_WANT\""
    assert_success
    assert_line "addrs=10.99.1.94,10.99.1.243"
    assert_line "weka_write=true"
    assert_line "want=10.99.1.94,10.99.1.243"
}

@test "cufile_wanted: unparseable cufile.json is an error with the reason" {
    echo '{ nope' >"$T/cufile.json"
    run in_script install-deps.sh "$VARS; RDMA_IPS='' WEKA_RES=''; cufile_wanted || echo \"failed: \${CUFILE_WHY[*]}\""
    assert_contains "failed: can't parse"
}

@test "do_cufile: edits in place, keeps comments, backs up the original, then has nothing to do" {
    run in_script install-deps.sh "$VARS; do_cufile"
    assert_success
    assert_contains "rdma_dev_addr_list=[10.99.1.94 (ens65 mlx5_0/1), 10.99.1.243 (ens66 mlx5_1/1)]"
    grep -q '"rdma_dev_addr_list": \[ "10.99.1.94", "10.99.1.243" \]' "$T/cufile.json"
    grep -q '// enable/disable WekaFs rdma write' "$T/cufile.json"
    grep -qx "FILE_REPLACED $T/cufile.json" "$T/state/install-state"
    cmp "$FIX/cufile.json" "$T/state/backup$T/cufile.json"
    run in_script install-deps.sh "$VARS; RDMA_IPS=\$(rdma_ipv4s) WEKA_RES=\$(weka_resources); cufile_wanted; echo \"\${#CUFILE_SET[@]} changes\""
    assert_output "0 changes"
}

@test "do_cufile: Weka NICs without OS addresses (DPDK): sets write support only, explains" {
    stub ip ':'
    run in_script install-deps.sh "$VARS; do_cufile"
    assert_success
    assert_contains "no IPv4 address in the OS on Weka's dataplane NICs ens65 (Weka: 10.99.1.94/24)"
    grep -q '"rdma_dev_addr_list": \[ \]' "$T/cufile.json"
    grep -q '"rdma_write_support" : true' "$T/cufile.json"
}

@test "do_cufile: missing cufile.json is a warning, not a failure" {
    rm "$T/cufile.json"
    run in_script install-deps.sh "$VARS; do_cufile"
    assert_success
    assert_contains "not found"
}
