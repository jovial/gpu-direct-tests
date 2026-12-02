# WekaFS + GPUDirect Storage setup guide

How to go from a working Weka cluster to a GPU client doing GPUDirect Storage
(GDS) reads and writes, then confirm it with `gdcheck.sh`.

> Weka CLI syntax shifts between releases. The commands below match Weka 4.x.
> Run `weka <cmd> --help` and check the Weka docs for your version, especially
> the "GDS" / "NVIDIA GPUDirect Storage" page.

## 0. How the data path works

```
 GPU (L40S) <--PCIe P2P--> ConnectX NIC <==RDMA==> Weka backends
     ^                          ^
     | cuFile (libcufile)       | Weka client (DPDK, dedicated cores)
     +-- nvidia-fs.ko ----------+-- wekafsio.ko
```

Without GDS, data goes storage -> NIC -> **host RAM bounce buffer** -> GPU.
With GDS, the NIC DMAs straight into GPU memory through the GPU's BAR1. For
that, every layer has to cooperate:

| Layer | Requirement |
|---|---|
| GPU driver | NVIDIA driver with `nvidia_peermem` (needs DOCA/MLNX-OFED) loaded |
| GDS | `nvidia-gds` (libcufile, gdsio, gdscheck) + `nvidia-fs` kernel module |
| NIC | ConnectX (RDMA-capable), close to the GPU in PCIe |
| Weka client | **DPDK mode** (not UDP), using the RDMA NIC(s); started *after* nvidia-fs is loaded |
| cuFile | `/etc/cufile.json` `rdma_dev_addr_list` = this node's Weka NIC IPs |
| Platform | IOMMU off/passthrough, ACS off on PCIe switches, memlock unlimited |

## 1. Create the filesystem (shares) on the Weka cluster

Run these on a backend, or on any host logged in as a Weka cluster admin (`weka user login`).

```bash
# Check cluster health and free capacity
weka status
weka fs                          # existing filesystems
weka fs group                    # existing filesystem groups

# A filesystem group sets tiering/retention policy. One group for GPU workloads is enough.
weka fs group create gpu-data

# Create the filesystem: weka fs create <name> <group> <total-capacity>
weka fs create gds-test gpu-data 10TiB
#   optional: --ssd-capacity 10TiB (all-flash, no object-store tiering)
#             --auth-required yes  (clients must 'weka user login' before mounting)
#             --encrypted          (needs KMS)

weka fs -v                       # confirm it's there and READY
```

Optional, for multi-tenant setups:

```bash
# Separate organisation with its own admin, then create the fs as that org admin
weka org create research research-admin '<password>' --ssd-quota 50TiB --total-quota 50TiB
# Regular user that can only mount (role: regular / readonly / orgadmin / clusteradmin)
weka user add gpuuser regular '<password>'
```

Directory layout and permissions are ordinary POSIX once it's mounted:

```bash
mkdir -p /mnt/weka/gds-test/{datasets,scratch}
chown -R <uid>:<gid> /mnt/weka/gds-test/datasets
```

Optional per-directory quota (Weka 4.x):

```bash
weka fs quota set /mnt/weka/gds-test/scratch --hard 2TiB
```

## 2. Prepare the GPU client (order matters)

Install in this order. Many GDS problems come from installing things out of order.

These steps target **Ubuntu 22.04 / 24.04**. Add the NVIDIA CUDA apt repo first:

```bash
. /etc/os-release; v=${VERSION_ID/./}            # 2204 or 2404
wget https://developer.download.nvidia.com/compute/cuda/repos/ubuntu$v/x86_64/cuda-keyring_1.1-1_all.deb
dpkg -i cuda-keyring_1.1-1_all.deb && apt update
```

1. **DOCA-OFED (or MLNX_OFED)**: `apt install doca-ofed` from NVIDIA's DOCA repo for
   your Ubuntu release. `nvidia_peermem` and the PeerDirect support in `nvidia-fs` both
   depend on it. Check that your kernel (GA or HWE) is in the DOCA support matrix.
2. **NVIDIA driver, DKMS build, open modules**: `apt install nvidia-dkms-<ver>-server-open nvidia-driver-<ver>-server-open`
   (or `nvidia-open` from the CUDA repo). Install it *after* OFED so `nvidia_peermem` builds
   against OFED's peer-memory API. Avoid Ubuntu's prebuilt `linux-modules-nvidia-*`
   packages here. They're built against the inbox `ib_core`, so `nvidia_peermem` won't load.
   Hold the driver version (`apt-mark hold`) so an unattended upgrade doesn't break the stack.
3. **CUDA toolkit + GDS**: `apt install cuda-toolkit-X-Y nvidia-gds-X-Y` (e.g. `13-0` with driver 580;
   the CUDA version must be supported by the driver, see `nvidia-smi`)
   (pulls in `nvidia-fs-dkms`, `libcufile`, `gdsio`, `gdscheck`). Ubuntu's own
   `nvidia-cuda-toolkit` package doesn't include GDS; use the NVIDIA repo.
4. Load and persist the modules:
   ```bash
   modprobe nvidia_peermem
   modprobe nvidia-fs
   printf 'nvidia_peermem\nnvidia-fs\n' > /etc/modules-load.d/gpudirect.conf
   ```
5. memlock: `/etc/security/limits.d/90-memlock.conf`
   ```
   *   -   memlock   unlimited
   ```
   plus `LimitMEMLOCK=infinity` in any systemd unit, or `--ulimit memlock=-1` for containers.
6. Kernel cmdline: IOMMU passthrough (`iommu=pt`, with `intel_iommu=on` or `amd_iommu=on`
   if those are already set) or IOMMU disabled. Edit `GRUB_CMDLINE_LINUX_DEFAULT` in
   `/etc/default/grub`, run `update-grub`, then reboot.
   Also install the tools the checker uses: `apt install pciutils ibverbs-utils rdma-core infiniband-diags python3`.
7. GPU persistence: `systemctl enable --now nvidia-persistenced`.

## 3. Install and mount the Weka client in DPDK mode

Stateless client: mounting from the backend installs and starts the client automatically.

```bash
mkdir -p /mnt/weka/gds-test

# InfiniBand (IPoIB interface ib0), 2 dedicated client cores
mount -t wekafs -o net=ib0 -o num_cores=2 \
      backend01,backend02,backend03/gds-test /mnt/weka/gds-test

# Two NICs (e.g. one per PCIe switch / GPU pair)
mount -t wekafs -o net=ib0 -o net=ib1 -o num_cores=2 \
      backend01/gds-test /mnt/weka/gds-test

# RoCE/Ethernet: give the netdev and, if not DHCP-assigned, a dedicated IP:
#   -o net=ens1f0/10.10.1.121/24/10.10.1.1
```

**Do not** use `-o net=udp`. UDP mode works without DPDK but **cannot do GDS**.

Persist in `/etc/fstab`:

```
backend01,backend02/gds-test  /mnt/weka/gds-test  wekafs  net=ib0,num_cores=2,x-systemd.requires=weka-agent.service,x-systemd.mount-timeout=infinity,_netdev  0 0
```

Verify:

```bash
weka local ps                   # client container Running
weka local resources            # NET section lists ib0 (DPDK), not UDP
mount | grep wekafs
```

If `nvidia-fs` was installed or loaded **after** the Weka client started, restart the client
so its driver registers with nvidia-fs:

```bash
umount /mnt/weka/gds-test; weka local restart; mount /mnt/weka/gds-test
```

## 4. Configure cuFile for Weka

Edit `/etc/cufile.json` on every client. **Merge** the keys from
[`examples/cufile.json.weka-snippet`](../examples/cufile.json.weka-snippet); don't replace the file.

`install-deps.sh` does the first and last of these for you (keeping the file's comments): it sets
`rdma_dev_addr_list` to the OS IPv4 addresses of ACTIVE RDMA ports, preferring those on the NICs
or networks the Weka client uses (`weka local resources`) or on the backends' network (the wekafs
mount source, as `df` shows it), and sets `fs.weka.rdma_write_support` to `true`. Override the
addresses with `--cufile-addrs A,B`, or skip the step with `--skip-cufile`. In DPDK mode the
Weka client's IPs exist only inside Weka; if the NICs have no OS address it says so instead of
guessing.

```jsonc
"properties": {
    "rdma_dev_addr_list": [ "10.10.1.21", "10.10.2.21" ],  // this node's Weka NIC IPs
    "allow_compat_mode": false                           // while validating
},
"fs": { "weka": { "rdma_write_support": true } }
```

- `rdma_dev_addr_list` is **per node**. Use the IPs of the RDMA interfaces the Weka
  client uses (`ip -4 addr show ib0`). If it's empty, cuFile has no userspace-RDMA
  path to Weka and gdscheck reports WekaFS as unsupported.
- `allow_compat_mode: true` is the shipped default. It hides GDS failures by silently
  falling back to slow CPU I/O. `gdcheck.sh` forces it off for its own test regardless.

## 5. Validate

```bash
/usr/local/cuda/gds/tools/gdscheck -p     # expect: WekaFS : Supported, Userspace RDMA : Supported
sudo ./gdcheck.sh -m /mnt/weka/gds-test
sudo ./tools/gds-bench.sh -D /mnt/weka/gds-test --strict -g 0
```

Rough expectations for an **L40S** (PCIe Gen4 x16, about 25 GB/s usable):
- One GPU with one 100 Gb/s NIC: about 10–12 GB/s read, bounded by the NIC.
- One GPU with 200 Gb/s or 2×100 Gb/s: about 20–24 GB/s read, bounded by the GPU's PCIe link.
- GDS (`-x 0`) should beat CPU bounce (`-x 2`) at large I/O sizes (≥1 MiB) and many threads, and use much less CPU.
  If they're identical, you're probably in compat mode.

## 6. Kubernetes / containers

- Pass in `/dev/nvidia-fs*` and `/dev/infiniband/*` and set `memlock=-1`. The NVIDIA GPU
  Operator can deploy `nvidia-fs` and `nvidia_peermem` (`gds.enabled=true`,
  `driver.rdma.enabled=true`).
- Mount Weka with the Weka CSI plugin. The client's DPDK/NIC settings still apply on the host.
- Mount the per-node `cufile.json` into the container, or set `CUFILE_ENV_PATH_JSON`.
