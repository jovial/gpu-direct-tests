#!/usr/bin/env bats
# install-deps.sh records every change so --uninstall can undo exactly those.
load helpers
setup() {
    common_setup
    VARS="STATE_DIR=$T/state STATE=$T/state/install-state BACKUP_DIR=$T/state/backup"
}

@test "track_file: new file -> FILE_NEW; existing -> FILE_REPLACED with a byte-identical backup" {
    echo original >"$T/existing"
    chmod 640 "$T/existing"
    run in_script install-deps.sh "$VARS; track_file '$T/new'; track_file '$T/existing'; echo \${#TOUCHED[@]}"
    assert_output 2
    grep -qx "FILE_NEW $T/new" "$T/state/install-state"
    grep -qx "FILE_REPLACED $T/existing" "$T/state/install-state"
    cmp "$T/existing" "$T/state/backup$T/existing"
    [[ $(stat -c %a "$T/state/backup$T/existing") == 640 ]]
}

@test "track_file: the first run's original wins; a later run records nothing new" {
    echo original >"$T/f"
    in_script install-deps.sh "$VARS; write_file '$T/f' <<<changed"
    in_script install-deps.sh "$VARS; write_file '$T/f' <<<changed-again"
    [[ $(grep -c "$T/f" "$T/state/install-state") -eq 1 ]]
    [[ $(cat "$T/state/backup$T/f") == original ]]
    [[ $(cat "$T/f") == changed-again ]]
}

@test "track_file: a symlink is backed up as a link" {
    ln -s /etc/hostname "$T/link"
    in_script install-deps.sh "$VARS; track_file '$T/link'"
    [[ $(readlink "$T/state/backup$T/link") == /etc/hostname ]]
}

@test "track_dir: records a new directory once, an existing one never" {
    mkdir "$T/there"
    in_script install-deps.sh "$VARS; mkdir -p '$T/state'; track_dir '$T/there'; track_dir '$T/new'; track_dir '$T/new'"
    run cat "$T/state/install-state"
    assert_output "DIR_NEW $T/new"
}

@test "finish_recording: package, hold and file changes" {
    printf 'installed a 1\ninstalled b 1\ninstalled libx:amd64 1\n' >"$T/before"
    printf 'installed a 2\ninstalled c 1\ninstalled libx:amd64 1\n' >"$T/after"
    stub dpkg-query "cat '$T/pkgs'"
    stub apt-mark "cat '$T/holds'"
    cp "$T/before" "$T/pkgs"
    : >"$T/holds"
    echo x >"$T/kept"
    run in_script install-deps.sh "$VARS; start_recording --yes
        cp '$T/after' '$T/pkgs'; echo c >'$T/holds'
        TOUCHED=('$T/kept' '$T/gone'); finish_recording; finish_recording; echo \"snap=\$SNAP_DIR\""
    assert_success
    assert_output "snap="
    run cat "$T/state/install-state"
    assert_contains "RUN "
    assert_line "PKG_CHANGED a 1 2"
    assert_line "PKG_REMOVED b 1"
    assert_line "PKG_NEW c 1"
    assert_line "HOLD c"
    assert_line "FILE_SUM $T/kept $(sha256sum "$T/kept" | cut -c1-64)"
    assert_line "FILE_SUM $T/gone missing"
    refute_contains libx
}
