# Blockers and troubleshooting

Common reasons GPUDirect RDMA / GDS doesn't work, roughly from most to least likely.
Each `gdcheck.sh` failure prints a hint pointing to one of these.

## Quick symptom table

| Symptom | Likely cause | Fix |
|---|---|---|
| `gdscheck -p`: `WekaFS : Unsupported` | nvidia-fs loaded after Weka client started; empty `rdma_dev_addr_list`; client in UDP mode | `weka local restart`; fill `rdma_dev_addr_list`; remount with `-o net=<iface>` |
| `Userspace RDMA : Unsupported` | No `rdma_dev_addr_list`, NIC down, or no peer-memory | See [peer memory](#peer-memory-nvidia_peermem-vs-dma-buf) |
| gdsio works but GDS ≈ CPU speed | `allow_compat_mode: true` is silently falling back | Run `gdcheck.sh` (forces compat off) and read `cufile*.log` |
| `ib_write_bw --use_cuda`: `Couldn't allocate MR` | GPU memory can't be registered with the NIC | Load `nvidia_peermem` or use `--use_cuda_dmabuf` |
| `modprobe nvidia_peermem`: `Invalid argument` | Driver built against inbox ib_core (no peer-memory API) | Install DOCA-OFED, **then** reinstall/rebuild the NVIDIA driver |
| nvidia-fs stats: `Mellanox PeerDirect Supported: False` | nvidia-fs built before OFED was installed | `dkms autoinstall` / reinstall `nvidia-fs-dkms` after OFED |
| Modules won't load, `Key was rejected by service` | Secure Boot | Sign DKMS modules with an enrolled MOK, or disable Secure Boot |
| dmesg: `nvidia_peermem: disagrees about version of symbol ib_register_peer_memory_client` | nvidia_peermem was built before OFED, or against a different OFED version than the one loaded | `install-deps.sh` (plans the rebuild), or `dkms build --force nvidia/<ver> -k $(uname -r)` then `dkms install --force nvidia/<ver> -k $(uname -r)` (`install --force` alone reinstalls the old build without compiling), then `modprobe nvidia_peermem`. `tools/peermem-check.sh` shows which case it is. The peer-memory API may be exported by `ib_uverbs` rather than `ib_core` |
| perftest: `DMA-BUF is not supported on this GPU` | CUDA doesn't offer DMA-BUF for this GPU (typical for [vGPU](#nvidia-vgpu)) | Use `nvidia_peermem` |
| dmesg: `nvfs_pin_gpu_pages ... Error ret -22 invoking nvidia_p2p_get_pages_persistent`; cuFile: `nvfs internal driver error` | The NVIDIA driver refuses to pin GPU memory for P2P, so no GDS I/O can work | On a [vGPU](#nvidia-vgpu): host side. Otherwise: BAR1 size, nvidia-fs built for this driver |
| dmesg: `NVRM: ... Unsupported ROUTE_TO_PHYSICAL control 0x20803404 was called on vGPU guest`; perftest: `Couldn't allocate MR with error=14` | The vGPU guest driver forwards P2P pinning to the host's vGPU Manager, which refuses it | [vGPU](#nvidia-vgpu): needs host-side support for this profile, or full GPU passthrough |
| gdscheck: `WekaFS: Unsupported`, `rdma_dev_addr_list` empty, and the RDMA NICs have no IPv4 address in `ip addr` | Weka client in DPDK mode: its IPs live inside Weka, but cuFile finds RDMA NICs by OS address | Give each Weka NIC an OS address on Weka's data network, then `install-deps.sh` fills in `rdma_dev_addr_list` |
| `nvidia_peermem` fails even with DOCA-OFED installed | Ubuntu's prebuilt signed driver modules (`linux-modules-nvidia-*`) were built against the inbox `ib_core` | Use the DKMS driver (`nvidia-dkms-<ver>-server-open`) so it rebuilds against OFED |
| Low GDR bandwidth, works | GPU and NIC on different sockets (`SYS`/`NODE`), or ACS on | Use the nearest NIC; disable ACS |
| cuFile errors registering buffers | memlock limit | `memlock unlimited` |
| GDS errors / IO_MMU faults in dmesg | IOMMU translating | `iommu=pt` or IOMMU off |

## Peer memory: nvidia_peermem vs DMA-BUF

The NIC needs a way to pin and map GPU memory. There are two:

1. **`nvidia_peermem`** (part of the NVIDIA driver). Uses the peer-memory API, which
   exists **only in MLNX_OFED / DOCA-OFED's** `ib_core`, not in upstream/inbox
   kernels. Install OFED first, then the NVIDIA driver, so the module builds against it.
   This is the path GDS (nvidia-fs PeerDirect, cuFile userspace RDMA to Weka) relies on.
2. **DMA-BUF**: upstream mechanism that needs kernel ≥ 5.12, the **open** GPU kernel
   modules, and rdma-core with `ibv_reg_dmabuf_mr`. Works with inbox drivers. NCCL and
   perftest (`--use_cuda_dmabuf`) use it. **Don't assume** GDS-to-Weka works over DMA-BUF
   alone. Check `gdscheck -p` and the NVIDIA GDS release notes for your version.

On kernels 6.x, also check the DOCA-OFED and GDS support matrices for your exact OS
release and kernel (e.g. Ubuntu 22.04/24.04 GA vs HWE kernel). An unsupported kernel is the biggest single risk.

## ACS

PCIe Access Control Services on switch downstream ports send peer-to-peer
TLPs up to the root complex. That can be slow, or blocked when the IOMMU is involved. NCCL
docs recommend disabling it on bare-metal GPU servers.

Check (root): `lspci -vvv | grep -E 'ACSCtl'`. `SrcValid+` means it's on.

Disable: BIOS option (often "PCIe ACS" / "ACS control") or at each boot:

```bash
for bdf in $(lspci -d "*:*:*" | awk '{print $1}'); do
  setpci -v -s "$bdf" ECAP_ACS+0x6.w=0000 2>/dev/null
done
```

Don't disable ACS on a host where VMs rely on it for device isolation.

## IOMMU

GDS needs the IOMMU disabled or in passthrough for GPU and NIC. `gdcheck.sh` reads
`/sys/bus/pci/devices/<bdf>/iommu_group/type`: `identity` is fine, `DMA`/`DMA-FQ` is not.
Fix: add `iommu=pt` to `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub`, run `update-grub`, then reboot.

## Virtual machines

GPUDirect inside a VM is possible but awkward. Test it with `tools/gdr-vm-test.sh` and see [vm-gdr.md](vm-gdr.md) for the hypervisor side:
- GPU and NIC (PF or SR-IOV VF) must both be passed through. P2P between them
  must be allowed by the host: ACS settings, both in compatible IOMMU groups,
  and a hypervisor that exposes a sensible PCIe topology (QEMU `pcie-root-port` /
  switch emulation so `nvidia-smi topo -m` doesn't show everything as `SYS`).
- ATS on the NIC VF and GPU helps. Without it, P2P DMA goes through the host IOMMU.
- NVIDIA officially supports GDS in VMs only for specific configurations. Check the GDS
  release notes. Bare metal is far easier.

## NVIDIA vGPU

A vGPU (`nvidia-smi -q`: `Virtualization Mode : VGPU`; profile names like `L40S-48Q` or
`-48C`) is a slice of the GPU handed out by the NVIDIA vGPU Manager on the hypervisor.
It isn't a passed-through PCIe device, so the guest can't set up GPUDirect alone:

- DMA-BUF is usually not offered (perftest: `DMA-BUF is not supported on this GPU`), so
  GPUDirect RDMA needs `nvidia_peermem`.
- Pinning GPU memory for P2P (`nvidia_p2p_get_pages*`, used by both `nvidia_peermem` and
  nvidia-fs) only works if the vGPU release supports GPUDirect for this hypervisor and
  profile, and the host allows P2P between the vGPU and the NIC VF. Otherwise it fails
  with EINVAL and both GPUDirect RDMA and GDS fail.
- Check the NVIDIA vGPU release notes and user guide for your vGPU branch (search for
  "GPUDirect") for supported hypervisors, profiles and GPUs. Compute (`-C`) profiles and
  whole-GPU profiles are the likeliest to be supported.
- Host side: `tools/esxi-gdcheck.sh` (copy it to the ESXi host with `src/gpudirect/redact.py`
  and run it there) reports the vGPU Manager
  version, the VM's vGPU profile, and the VM's P2P/passthrough settings.

Quick test from the guest, once `nvidia_peermem` loads: `gdcheck.sh` keeps it loaded for its
`ib_write_bw --use_cuda` run. If that fails with `Couldn't allocate MR` (and `gdsio` with
`nvfs internal driver error`), the vGPU is refusing P2P. Fix it on the host, or pass the whole
GPU through instead of using vGPU.

## L40S specifics

- PCIe Gen4 x16, no NVLink. All GPUDirect traffic is PCIe peer-to-peer, so GPU/NIC
  placement under the same PCIe switch (`PIX`/`PXB` in `nvidia-smi topo -m`) matters a lot.
- Data-center L40S cards expose a large BAR1 (`nvidia-smi -q -d MEMORY`, "BAR1 Memory
  Usage" Total; tens of GiB). If it shows 256 MiB, enable "Above 4G decoding" /
  "Resizable BAR" in BIOS. If it's still small, check whether the card is in display
  mode (NVIDIA `displaymodeselector` tool) and switch it to compute/headless mode.
- GDS and GPUDirect RDMA are supported on L40S (Ada, data-center SKU).

## perftest

Distro `perftest` packages are usually built **without** CUDA. Build your own:

```bash
apt install -y git autoconf automake libtool pkg-config libibverbs-dev librdmacm-dev libibumad-dev libpci-dev
git clone https://github.com/linux-rdma/perftest && cd perftest
./autogen.sh
./configure CUDA_H_PATH=/usr/local/cuda/include/cuda.h
make -j && sudo make install
ib_write_bw --help | grep use_cuda      # must show --use_cuda and --use_cuda_dmabuf
```

## nccl-tests (optional, gives a GDRDMA yes/no from NCCL)

```bash
git clone https://github.com/NVIDIA/nccl-tests && cd nccl-tests
make CUDA_HOME=/usr/local/cuda NCCL_HOME=/usr        # libnccl-devel from CUDA repo
sudo ../gdcheck.sh --nccl-tests $PWD/build
```

## Getting more info

- `cufile.json`: `"logging": {"level": "TRACE"}`, then read `cufile_<pid>.log`
- `cat /proc/driver/nvidia-fs/stats` (enable counters:
  `echo 1 > /sys/module/nvidia_fs/parameters/rw_stats_enabled`)
- `dmesg | grep -Ei 'nvidia-fs|nvfs|wekafs|peermem|DMAR|AMD-Vi'`
- `gdscheck -p`, `nvidia-smi topo -m`, `weka local resources`
- `gdcheck.sh` keeps every command's output in its log directory. Attach it to any
  support case.
