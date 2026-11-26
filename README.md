# gpu-direct-tests

Scripts to check that **GPUDirect RDMA** and **GPUDirect Storage (GDS) against WekaFS**
actually work on a GPU node, with a tick or cross per check.

| File | What it does |
|---|---|
| [`gdcheck.sh`](gdcheck.sh) | Main checker: about 40 config and functional checks, PASS/FAIL/WARN, overall verdict, non-zero exit on failure |
| [`tools/gdr-perftest-2node.sh`](tools/gdr-perftest-2node.sh) | GPU↔GPU RDMA bandwidth between two nodes vs a host-memory baseline |
| [`tools/gds-bench.sh`](tools/gds-bench.sh) | gdsio sweep on Weka: GDS vs CPU bounce buffer, CSV output |
| [`tools/cufile-tool.py`](tools/cufile-tool.py) | Parse `cufile.json` (handles `//` comments) / write a strict copy |
| [`examples/cufile.json.weka-snippet`](examples/cufile.json.weka-snippet) | cuFile settings needed for Weka |
| [`docs/weka-gds-setup.md`](docs/weka-gds-setup.md) | Creating Weka filesystems and mounting clients in DPDK mode, configuring GDS |
| [`docs/blockers.md`](docs/blockers.md) | Known blockers, symptom → cause → fix |

## Quick start

```bash
scp -r gpu-direct-tests gpu-node:
ssh gpu-node
sudo ./gpu-direct-tests/gdcheck.sh -m /mnt/weka/gds-test
```

Each node has its own `cufile.json` and PCIe topology, so run the checker on every node.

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

## What gets checked

**Platform**: root, bare metal vs VM, Secure Boot, `memlock` ulimit.
**GPU**: driver present, open vs proprietary kernel modules, persistence mode, BAR1 size.
**RDMA**: active ports, OFED vs inbox stack, verbs tools.
**PCIe topology**: GPU→nearest active NIC distance (`PIX/PXB` ✔, `PHB/NODE/SYS` !),
IOMMU mode per device, ACS on switch ports above GPUs/NICs, link width.
**GPUDirect RDMA**: `nvidia_peermem` loaded, DMA-BUF capable, then a **functional**
`ib_write_bw --use_cuda` loopback (and `--use_cuda_dmabuf`). Optionally NCCL with P2P/SHM
disabled, checking the log for `GDRDMA`.
**GPUDirect Storage**: libcufile, gdsio, `nvidia-fs` (+ PeerDirect support),
`cufile.json` (`rdma_dev_addr_list` IPs exist locally and are on ACTIVE RDMA ports,
compat mode, `fs.weka.rdma_write_support`), `gdscheck -p` (WekaFS / Userspace RDMA / PeerDirect).
**WekaFS**: CLI, running client container, UDP-mode detection, kernel driver, mount, writability, space.
**GDS functional**: gdsio write+verify, write and read throughput with **`allow_compat_mode=false`**
(so falling back to CPU is an error, not a slowdown), CPU-bounce baseline, and confirmation that
nvidia-fs I/O counters moved.

## Requirements on the target node

Ubuntu 22.04/24.04 (targeted; should work on other distros). bash, python3, iproute2, pciutils; NVIDIA driver; CUDA + `nvidia-gds`; CUDA-enabled
`perftest` for the functional GDR test (build steps in [docs/blockers.md](docs/blockers.md#perftest));
Weka client. Missing tools produce SKIP/WARN, not crashes.

## Caveats

- The perftest check is a **loopback on one HCA**. It proves GPU memory can be registered and
  DMA'd by the NIC, but not link bandwidth between nodes. Use `tools/gdr-perftest-2node.sh` for that.
- Weka output formats (`weka local resources`) differ between versions, so the UDP-mode check is
  best-effort. `gdscheck`'s `WekaFS : Supported` line and the strict gdsio run are the checks that count.
- Developed without access to an L40S/Weka node. Parsers were tested against sample
  output, but expect to tweak them on the first real run. Logs show the raw output.
