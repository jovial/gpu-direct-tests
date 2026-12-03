# gpu-direct-tests

Scripts to check that **GPUDirect RDMA** and **GPUDirect Storage (GDS) against WekaFS**
actually work on a GPU node, with a tick or cross per check.

| File | What it does |
|---|---|
| [`install-deps.sh`](install-deps.sh) | Ubuntu 24.04: checks what's installed, shows a plan (DOCA-OFED, driver, CUDA + GDS, NCCL, perftest with CUDA, nccl-tests, host config, `cufile.json`) and installs only what's missing after confirmation. Also reports IOMMU/ACS state |
| [`gdcheck.sh`](gdcheck.sh) | Main checker: about 40 config and functional checks, PASS/FAIL/WARN, overall verdict, non-zero exit on failure |
| [`tools/gdr-vm-test.sh`](tools/gdr-vm-test.sh) | GPUDirect RDMA between two **VMs** (or nodes) over ssh: preflight on both, byte-checked RDMA WRITE/READ between GPU/host memory, perftest bandwidth, dmesg, verdict |
| [`tools/gdr-verify.c`](tools/gdr-verify.c) | Small verbs + CUDA program used by the VM test: moves patterns between GPU/host buffers on two nodes and checks every word |
| [`tools/gdr-perftest-2node.sh`](tools/gdr-perftest-2node.sh) | GPU↔GPU RDMA bandwidth between two nodes vs a host-memory baseline |
| [`tools/peermem-check.sh`](tools/peermem-check.sh) | Why `nvidia_peermem` won't load: compares the symbol version it expects with what the installed OFED `ib_core` exports, the OFED `Module.symvers` NVIDIA's build uses, and the `ib_core` in the initramfs. Says whether a DKMS rebuild will help; `--fix` repairs a stale `Module.symvers` and rebuilds |
| [`tools/gds-bench.sh`](tools/gds-bench.sh) | gdsio sweep on Weka: GDS vs CPU bounce buffer, CSV output |
| [`tools/cufile-tool.py`](tools/cufile-tool.py) | Parse `cufile.json` (handles `//` comments) / write a strict copy / set `rdma_dev_addr_list` and `fs.weka.rdma_write_support` keeping comments (same as `python3 -m gpudirect.cufile`) |
| [`src/gpudirect/`](src/gpudirect) | Python helpers the scripts call (stdlib only): module symbol versions (`kmod`), `cufile.json` (`cufile`), NIC address choice for cuFile (`netsel`), whether a DKMS rebuild fixes `nvidia_peermem` (`peermem`), the support-bundle redactor (`redact`). See [CLAUDE.md](CLAUDE.md) for what goes where |
| [`examples/cufile.json.weka-snippet`](examples/cufile.json.weka-snippet) | cuFile settings needed for Weka |
| [`docs/weka-gds-setup.md`](docs/weka-gds-setup.md) | Creating Weka filesystems and mounting clients in DPDK mode, configuring GDS |
| [`docs/vm-gdr.md`](docs/vm-gdr.md) | GPUDirect RDMA in VMs: running the VM test, hypervisor requirements, OpenStack notes |
| [`docs/blockers.md`](docs/blockers.md) | Known blockers, symptom → cause → fix |

## Quick start

On the GPU node:

```bash
git clone https://github.com/jovial/gpu-direct-tests.git
sudo ./gpu-direct-tests/install-deps.sh --dry-run   # what would be installed/changed
sudo ./gpu-direct-tests/install-deps.sh             # shows the plan again and asks before applying
sudo ./gpu-direct-tests/gdcheck.sh                  # finds the wekafs mounts, asks which to test if several
sudo ./gpu-direct-tests/install-deps.sh --uninstall # undo what install-deps.sh changed (plan + confirm)
```

`git pull` in the clone gets the latest. No internet access on the node: clone elsewhere and copy
the whole directory across (`scp -r gpu-direct-tests gpu-node:`), or use the single files below.

`install-deps.sh` records every change it makes in `/var/lib/gpu-direct-tests/install-state`
(packages added/upgraded/removed, holds, files written with backups of originals, services).
`--uninstall` undoes exactly those, keeps files you edited since, and stops if apt would remove
anything the script didn't install.

If `nvidia_peermem` won't load, `install-deps.sh` tries loading it and works out whether rebuilding
the NVIDIA DKMS modules against OFED would fix it. It compares the symbol version nvidia_peermem
expects with the one the installed OFED `ib_core` exports and the one in the OFED `Module.symvers`
the build uses. It won't plan a rebuild that can't help: when `/usr/src/ofa_kernel` doesn't match
the installed OFED, when the loaded `ib_core` is an old copy (initramfs or not rebooted), or when
the module that fails is the one its last rebuild produced.

`gdcheck.sh` checks every wekafs mount (UDP mode, read-only, writable, free space) and runs the GDS
I/O test on one of them: `-m DIR` picks it, `-m all` tests each mount. Test files always go in a new
`gdcheck-<host>-<time>-<pid>` directory, removed afterwards unless `--keep`.

### Single files, without a clone

Each script is also published as one self-contained file (its Python helpers are embedded in it),
so you can copy just that file to a node. `latest` follows `master` (rebuilt on every push); for a
fixed version, use a `v*` release instead (`.../releases/download/v0.2.0/gdcheck.sh`).

The recommended way: download, check the checksums, then run.

```bash
U=https://github.com/jovial/gpu-direct-tests/releases/download/latest
curl -fLO $U/SHA256SUMS
curl -fLO $U/install-deps.sh -O $U/gdcheck.sh      # and any of: peermem-check.sh gds-bench.sh
                                                   # gdr-perftest-2node.sh, gdr-vm-test.sh + gdr-verify.c
sha256sum -c --ignore-missing SHA256SUMS           # each downloaded file must say OK
sudo bash install-deps.sh --dry-run
sudo bash gdcheck.sh
```

If `sha256sum -c` fails right after a push to `master`, the release was being updated: download
again. The scripts need `python3` (3.8 or later). `gdcheck`'s report records which build ran
(`diag/system.log`). On a node without internet access, download on another machine and `scp` the
files across.

#### For the reckless: pipe it into bash

No checksum check, and you run as root whatever the network handed you. It works (`-s --` passes the
options; prompts still ask your terminal):

```bash
U=https://github.com/jovial/gpu-direct-tests/releases/download/latest
curl -fsSL $U/gdcheck.sh       | sudo bash -s -- -m /mnt/weka/gds-test
curl -fsSL $U/peermem-check.sh | sudo bash -s
curl -fsSL $U/install-deps.sh  | sudo bash -s -- --dry-run
```

Fine for a quick look on a test node. For anything that changes the system (install-deps without
`--dry-run`, peermem-check `--fix`), use the checked download above.

### With uv

Without a clone, with [uv](https://docs.astral.sh/uv/): `uvx --from git+https://github.com/jovial/gpu-direct-tests gdcheck`
(also `gpudirect-install-deps`, `peermem-check`, `esxi-gdcheck`, `gdr-vm-test`,
`gdr-perftest-2node`, `gds-bench`). For root: `sudo "$(command -v uvx)" --from ... gdcheck`.
The scripts need `python3` (3.8 or later; stock on Ubuntu 24.04) for their helpers.

Between two VMs: `tools/gdr-vm-test.sh --peer <other-vm>` (see [docs/vm-gdr.md](docs/vm-gdr.md)).

VMware ESXi host side: copy `tools/esxi-gdcheck.sh` and `src/gpudirect/redact.py` (its redactor)
to the same directory on the host (or download both: `curl -fLO $U/esxi-gdcheck.sh -O $U/redact.py`
with `U` as above, on a machine with internet access) and run
`sh esxi-gdcheck.sh [--vm NAME]` in the ESXi shell. It reads (never changes) the vGPU Manager,
graphics mode, PCIe placement, ATS and each GPU VM's vGPU profile and P2P settings, and makes a
redacted bundle the same way as `gdcheck.sh`. See [docs/blockers.md](docs/blockers.md#nvidia-vgpu).

Each node has its own `cufile.json` and PCIe topology, so run the checker on every node.

Every run writes `gdcheck-<host>-<time>/` (command logs, a plain-text `gdcheck-report.txt`, and
`diag/` with dmesg, `nvidia-smi -q`, lspci, modinfo, `ibv_devinfo`, `cufile.json` and weka status)
and packs a copy into a `.tgz`. `diag/peermem-build.log` shows why `nvidia_peermem` doesn't load
after a rebuild (which module file loads, the symbol versions involved, OFED's `Module.symvers`,
the DKMS build log). That one file is all that's needed to diagnose a failure from
elsewhere. The copy is redacted by default: hostnames, usernames in paths, IPs (mapped to
`10.99.<subnet>.<host>`, so /24 subnets stay grouped), MACs/GUIDs, serials and UUIDs become
placeholders, and the tarball is named `gdcheck-host1-<time>.tgz`. The log directory keeps the
real values, and its `redaction-map.txt` maps placeholders back (it is never bundled).
`--no-redact` bundles the logs as they are. If redaction fails (or python3 is missing) gdcheck
never falls back to an unredacted bundle: it makes none and exits with status 3.

Options: `--only gdr|gds`, `--gpu N`, `--rdma-dev mlx5_X`, `--no-func` (config checks only),
`--size/--io-size/--threads` (gdsio), `--nccl-tests DIR`, `--ascii`, `-v`. See `--help`.

Example output (abridged):

```
== GPUDirect RDMA ==
  ✔ nvidia_peermem module loaded
  ✔ GPUDirect RDMA mechanism available: peermem dmabuf
  ✔ ib_write_bw GPU0<->GPU0 loopback via mlx5_0 (peermem): 97.8 Gb/s
== GPUDirect Storage ==
  ✔ nvidia-fs module loaded (2.20.5)
  ✘ rdma_dev_addr_list is empty in cufile.json
      -> WekaFS GDS uses cuFile userspace RDMA: list the IPv4 addresses of this client's RDMA NICs
...
  ✔ GPUDirect RDMA         WORKING (functional test passed)
  ✘ GPUDirect Storage/Weka NOT WORKING (2 failing check(s))
```

Exit codes: `0` no failures, `1` at least one FAIL, `2` usage error. All command output goes to
`./gdcheck-<host>-<timestamp>/`.

## Testing on a single VM or node

Everything except the two-VM test runs on one machine. The loopback tests send data out of
the NIC and back in. That still exercises the path that matters, especially in a VM: the NIC
reading and writing GPU memory directly across PCIe (and the host IOMMU). What a loopback
can't show is the network between machines or real wire bandwidth; use
`tools/gdr-vm-test.sh` / `tools/gdr-perftest-2node.sh` for that.

**1. Checker.** `ib_write_bw --use_cuda` loopback (and `--use_cuda_dmabuf`) through one NIC,
plus all the config checks. In a VM, ACS is skipped (check it on the hypervisor).

```bash
sudo ./gdcheck.sh --only gdr                    # GPUDirect RDMA only
sudo ./gdcheck.sh --only gdr -d mlx5_2 -g 0     # pick the NIC / GPU
```

With 2 or more GPUs and nccl-tests installed it also runs NCCL and checks for `GDRDMA`.

**2. Data-integrity loopback** (most useful in a VM). perftest only measures speed, so it can't
show RDMA writes into GPU memory being dropped. [`tools/gdr-verify.c`](tools/gdr-verify.c)
checks every byte:

```bash
gcc -O2 -o /tmp/gdr-verify tools/gdr-verify.c -I/usr/local/cuda/include \
    -L/usr/local/cuda/lib64/stubs -lcuda -libverbs

sudo /tmp/gdr-verify -d mlx5_0 -m gpu -g 0 &            # server
sudo /tmp/gdr-verify -d mlx5_0 -m gpu -g 0 127.0.0.1    # client
```

It should end with `RESULT write=OK read=OK`; a failure reports how many words never arrived.

- RoCE (Ethernet): add `-x <gid index>` on both sides, using the RoCE v2 IPv4 GID (`show_gids`, or
  `grep -l 'RoCE v2' /sys/class/infiniband/mlx5_0/ports/1/gid_attrs/types/*` and pick the index whose
  `ports/1/gids/<index>` starts with `0000:0000:0000:0000:0000:ffff:`).
- `--dmabuf` tests DMA-BUF registration instead of `nvidia_peermem`.
- To narrow a failure down, run one side with `-m host`: if host↔host works and GPU doesn't,
  the GPU↔NIC peer-to-peer path is the problem.
- With two GPUs, use `-g 0` for the server and `-g 1` for the client.

**3. GDS on Weka** (needs a Weka mount):

```bash
/usr/local/cuda/gds/tools/gdscheck -p                      # expect WekaFS : Supported
sudo ./gdcheck.sh --only gds                               # asks which Weka mount if several
sudo ./tools/gds-bench.sh -D /mnt/weka/<dir> --strict -g 0 # GDS vs CPU bounce-buffer sweep
```

**4. Quick looks:** `nvidia-smi topo -m` (GPU↔NIC distance as this machine sees it) and
`nvidia-smi -q -d MEMORY | grep -A3 BAR1` (BAR1 size).

## What gets checked

- **Platform:** root, bare metal vs VM, Secure Boot, `memlock` ulimit.
- **GPU:** driver present, open vs proprietary kernel modules, persistence mode, BAR1 size.
- **RDMA:** active ports, OFED vs inbox stack, verbs tools.
- **PCIe topology:**
  - distance from each GPU to its nearest active NIC (`PIX`/`PXB` ✔, `PHB`/`NODE`/`SYS` !)
  - IOMMU mode per device
  - ACS on the switch ports above GPUs and NICs
  - link width
- **GPUDirect RDMA:**
  - `nvidia_peermem` loaded, DMA-BUF capable
  - a **functional** `ib_write_bw --use_cuda` loopback (and `--use_cuda_dmabuf`)
  - optionally NCCL with P2P/SHM disabled, checking its log for `GDRDMA`
- **GPUDirect Storage:**
  - libcufile, gdsio, `nvidia-fs` (with PeerDirect support)
  - `cufile.json`: the `rdma_dev_addr_list` IPs exist locally and are on ACTIVE RDMA ports; compat
    mode; `fs.weka.rdma_write_support`
  - `gdscheck -p`: WekaFS, Userspace RDMA, PeerDirect
- **WekaFS:**
  - CLI, a running client container, UDP-mode detection, kernel driver
  - for every wekafs mount: UDP mount option, read-only, writable (in a dedicated test directory),
    free space
- **GDS functional:** these run whatever the earlier checks found.
  - gdsio write + verify
  - write and read throughput with **`allow_compat_mode=false`**, so falling back to the CPU is an
    error, not a slowdown
  - CPU bounce-buffer write and read baselines; GDS is shown as a multiple of them, with a warning
    if it's slower
  - the `nvidia-fs` I/O counters moved
  - if GDS fails, the same I/O again with `allow_compat_mode=true`, to show what cuFile
    applications get on that node now

## Requirements on the target node

Ubuntu 22.04/24.04 (targeted; should work on other distros). bash, python3, iproute2, pciutils; NVIDIA driver; CUDA + `nvidia-gds`; CUDA-enabled
`perftest` for the functional GDR test; Weka client. On Ubuntu 24.04 `install-deps.sh` installs all of
these except the Weka client (mounting from the backends installs it). Manual perftest build steps are in
[docs/blockers.md](docs/blockers.md#perftest). Missing tools produce SKIP/WARN, not crashes.

## Caveats

- The perftest check is a **loopback on one HCA**. It proves GPU memory can be registered and
  DMA'd by the NIC, but not link bandwidth between nodes. Use `tools/gdr-perftest-2node.sh` for that.
- Weka output formats (`weka local resources`) differ between versions, so the UDP-mode check is
  best-effort. `gdscheck`'s `WekaFS : Supported` line and the strict gdsio run are the checks that count.
- Developed without access to an L40S/Weka node. Parsers were tested against sample
  output, but expect to tweak them on the first real run. Logs show the raw output.

## Development

Bash scripts do the system work; parsing and decisions are in the Python package `src/gpudirect/`
(stdlib only). [CLAUDE.md](CLAUDE.md) describes the split and the conventions.

```bash
uv run pytest                                      # Python modules
tests/bats/run.sh                                  # the bash scripts (bats; fetched if not installed)
uv run ruff check . && uv run ruff format --check .
python3 tools/build-dist.py                        # the single-file scripts, into dist/scripts/
```

CI ([.github/workflows/dist.yml](.github/workflows/dist.yml)) builds the single files on every push
to `master` and replaces the assets of the `latest` pre-release; a `v*` tag publishes a fixed
release. `tests/bats/dist.bats` tests the built files on every push and pull request.
