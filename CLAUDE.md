# gpu-direct-tests

Checks and installs what GPUDirect RDMA and GPUDirect Storage (WekaFS) need on Ubuntu 24.04 GPU
nodes, plus a host-side check for VMware ESXi. Users run the scripts as root on customer machines,
from a clone (`sudo ./gdcheck.sh`) or with uv (`uvx --from git+... gdcheck`). Read README.md for
what each script does.

## The hybrid pattern: bash orchestrates, Python decides

The user-facing tools are bash scripts (`install-deps.sh`, `gdcheck.sh`, `tools/*.sh`). The logic
that parses data and makes decisions lives in the Python package `src/gpudirect/`, which the
scripts call through `gpy`:

```bash
out=$(gpy gpudirect.netsel plan --cufile "$CUFILE_JSON" --rdma-ips "$RDMA_IPS" ...)
```

**Bash** does the system work: collecting facts (`rdma link`, `ip addr`, `weka local ...`,
`modinfo`, `/proc`, `/sys`), installing (apt, dkms, modprobe), running tests (gdsio, ib_write_bw)
with timeouts and log files, and printing results.

**Python** turns that data into answers. Write the code in Python when it does any of these:
- parses a binary or structured format (ELF sections, JSON with comments, `/proc/mounts`)
- parses a text table, especially one whose columns don't line up with its headers (`weka local resources`)
- chooses between candidates or compares versions, addresses or CRCs (which NIC IPs go in cufile.json, whether a module matches its exporter)
- needs more than about 15 lines of awk, or awk with arithmetic on bytes or addresses
- must give the same answer in more than one script: one module, not copies in each script
- is a rule that is easy to get subtly wrong and needs table-driven tests (redaction, subnet matching, version decisions)

Leave code in bash when it mostly runs commands and checks exit codes, or when a single
`grep`/`awk` line does the job. Don't move glue to Python just to use `subprocess` everywhere.

### Rules for `src/gpudirect/`

- **Stdlib only, no runtime dependencies.** The scripts run on fresh nodes with the system python3.
  install-deps runs before anything else is installed.
- **Python 3.8+.** `redact.py` also runs on ESXi's python (3.8). Keep `redact.py` standalone: it
  imports nothing from the package, because `esxi-gdcheck.sh` copies the file on its own.
- Each module has pure functions (inputs in, results out, no global state) and a `main(argv)` CLI:
  `python3 -m gpudirect.<module> <command> ...`.
- CLI output is meant for bash to read: plain lines, or `KEY=value` lines (see `netsel.plan`).
  Take inputs as options or `key=value` arguments (see `peermem verdict`); facts bash gathered go
  in, decisions and messages come out.
  Exit status: 0 = ok, 1 = not found / can't decide (with `ERROR=...` where useful), 2 = usage
  error or unreadable input.
- Errors are explicit. When something can't be read, say so; never guess. The redactor exits
  non-zero on any problem, and the callers then make no bundle. **Never fall back to an
  unredacted bundle.**

### Calling Python from bash: `gpy`

Every script defines `gpy`, which runs `python3 -I` with only our `src/` prepended to `sys.path`.
These scripts run as root, often from a user's directory, so a `json.py` or `gpudirect/` in the
current directory or on PYTHONPATH must never be imported. Don't call `python3 -m gpudirect...`
directly. The installed console scripts (`src/gpudirect/cli.py`) set `GPUDIRECT_PY` to the venv's
Python and `GPUDIRECT_SRC=""` (that Python already has the package, so nothing is prepended).
Each script calls `gpy_check` after parsing its arguments: it stops with a clear message if
python3 or `$GPUDIRECT_SRC/gpudirect` is missing (e.g. a script copied on its own), rather than
letting helpers fail one by one into wrong results.

Read `KEY=value` output with `gpy_kv PREFIX KEY... <<<"$out"`, naming the keys the script uses:
`KEY` for one value (`$PREFIX_KEY`, "" if absent), `KEY@` for a repeated key (the array
`PREFIX_KEY`). It writes to the caller's `local` of that name if there is one. Don't hand-roll
`while IFS='=' read` loops. For lines that must be handled in order (peermem-check's `BAD=`/`SAY=`
verdict lines), loop over the output and `case` on the key.

Single-file builds: `tools/build-dist.py` replaces the `GPUDIRECT_SRC=` line with
`zip:<the script itself>` and appends the package, zipped, after a `__GPUDIRECT_ZIP__` line
(gpy decodes it and imports from it in memory, writing nothing to disk). So a script with gpy must keep exactly one
`GPUDIRECT_SRC=${GPUDIRECT_SRC-$SELF_DIR/...src}` line, and must not read files next to itself
from `src/` other than through gpy. `tests/bats/dist.bats` runs the built files.

The gpy block (`gpy`, `gpy_check`, `gpy_kv`, up to `# ---- end of the gpy block`) is the same in
every script but for its `GPUDIRECT_SRC=` line: change all copies together.
`tests/bats/contract.bats` checks that, and that each `gpy_kv` call reads exactly the keys the
Python CLI prints; add a case there for every new `gpy_kv` call.

## Script structure

Each bash script with gpy has this shape, so tests can source it without running anything, and so
it works piped into bash (`curl ... | sudo bash -s -- ARGS`):
1. defaults and function definitions only
2. `main() { ... }`: the flow (argument parsing, preflight, the work), not re-indented
3. the last two lines: `[[ ${BASH_SOURCE[0]:-$0} == "$0" ]] || return 0`, then `main "$@"`

Nothing runs until the last line, so when the script comes in on stdin bash has read all of it
first, and no command in it can read the rest of the script as its input. Keep `main "$@"` the
last line (tools/build-dist.py inserts the helpers just before the guard). Prompts go through
`confirm`, which asks `/dev/tty` when `SCRIPT_ON_STDIN=1`; don't read the script's own file (`$0`)
without a fallback (see `usage` in peermem-check.sh). New functions go above `main`.
Variables that functions read from the system can be pointed elsewhere for tests (`PROC_MOUNTS`,
`SYS_NET`, `CUFILE_JSON`, `STATE_DIR`, `GPUDIRECT_SRC`). Add one like these when a function
hard-codes a path that a test needs to fake.

Conventions in the scripts:
- strict mode: install-deps `set -euo pipefail`; peermem-check `-uo pipefail`; gdcheck `pipefail`
  only. Under `-e`, a function whose last command fails aborts the caller's `x=$(f)`, so end
  collector functions with `return 0`, or use `|| true` where failure is normal.
- `need_arg "$@"` before every `X=$2; shift 2` in an argument loop.
- The history guard at the top of every script (`set +o history; unset HISTFILE ...`) stays.
- Use `${BASH_SOURCE[0]:-$0}`, not `$0`, for the script's own path.
- `esxi-gdcheck.sh` is POSIX `sh` (ESXi has no bash).

## Tests

```bash
uv run pytest            # Python modules (tests/test_*.py)
tests/bats/run.sh        # bash glue (tests/bats/*.bats); fetches bats-core if not installed
uv run ruff check . && uv run ruff format --check .
```

- Test Python logic with pytest, straight from inputs (bytes, text, dicts) to outputs. Build
  fixtures in the test: `as` assembles ELF modules. Don't commit third-party files: the
  cufile.json fixture is hand-written.
- Test bash with bats through `in_script SCRIPT 'code'` (tests/bats/helpers.bash). It sources the
  script in a fresh bash with that script's own strict mode, so `set -e` problems show up as they
  would in a real run. Fake external commands with `stub NAME 'script'`; they go first on PATH.
- In tests, a function that calls `warn` prints only with `PHASE=apply` (install-deps collects
  warnings silently while it detects).
- When you move bash logic into Python, prove the two are equivalent before deleting the bash, on
  real data where possible (e.g. every module in `/lib/modules`, a real gdcheck bundle). Keep the
  test that shows it. For decision logic, keep the old bash as a fixture and run both over every
  combination of facts (`tests/test_peermem_equiv.py`); check the harness catches a planted bug.

## Privacy and safety

- Support bundles are redacted by default; if redaction fails there is no bundle.
- Never put user, customer or host details (names, IPs, emails) in commits, fixtures or test data.
  Use placeholders such as `gpunode7`, `10.99.x.y` and `jdoe`.
- install-deps records every change in its state file, so `--uninstall` can undo it. Write files
  with `write_file` / `track_file`, never `cat >` directly.
