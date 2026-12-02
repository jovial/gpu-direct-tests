#!/usr/bin/env bash
# Run the bats tests (bash glue): tests/bats/run.sh [bats args, e.g. -f cufile or a .bats file]
# Uses bats from PATH, else fetches bats-core (pinned) into tests/bats/.deps/ (gitignored).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
BATS_REF=v1.11.1
if command -v bats >/dev/null 2>&1; then
    BATS=bats
else
    BATS=.deps/bats-core/bin/bats
    if [[ ! -x $BATS ]]; then
        mkdir -p .deps
        git clone -q --depth 1 --branch "$BATS_REF" https://github.com/bats-core/bats-core.git .deps/bats-core
    fi
fi
if [[ $# -eq 0 ]]; then set -- ./*.bats; fi
exec "$BATS" "$@"
