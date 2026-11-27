# GPUDirect RDMA between VMs

How to test GPUDirect RDMA between two VMs with [`tools/gdr-vm-test.sh`](../tools/gdr-vm-test.sh),
and what the hypervisor has to provide for it to work.

## Running the test

On both VMs: NVIDIA driver, CUDA, DOCA-OFED (for `nvidia_peermem`) or the open GPU modules
(for DMA-BUF), and perftest built with CUDA. [`install-deps.sh`](../install-deps.sh) installs all of them.
You also need ssh from VM A to VM B, root or passwordless sudo on both, and **TCP ports
18700–18720** (`-p` changes the base) open from VM A to VM B for the test's setup connections.
On OpenStack, add a security-group rule for them.

```bash
# on VM A
tools/gdr-vm-test.sh --peer vm-b                 # auto: peermem if loaded, else DMA-BUF
tools/gdr-vm-test.sh --peer vm-b --mode both     # test peermem and DMA-BUF
tools/gdr-vm-test.sh --peer ubuntu@10.0.0.12 --peer-addr 10.10.1.12 -d mlx5_2 --peer-dev mlx5_2
```

`--peer-addr` is only used for the TCP connection that sets up the test. RDMA traffic uses the
selected device and GID (RoCE v2 IPv4 GID by default).

What it does:

| Step | Why |
|---|---|
| Preflight on both VMs | GPU visible, BAR1 size, `nvidia_peermem` / DMA-BUF, active RDMA port + GID, SR-IOV VF, guest vIOMMU, ATS, memlock |
| Data integrity (`tools/gdr-verify.c`) | RDMA WRITE and READ between host/GPU memory on each side, **every byte checked**, for host↔host (control), GPU↔GPU, host↔GPU and GPU↔host |
| Bandwidth (perftest) | host↔host baseline vs GPU↔GPU write/read |
| dmesg on both VMs | NVRM Xid, mlx5 CQE/syndrome errors, IOMMU faults during the test |
| Verdict | exit 0 when GPU memory transfers are intact |

Why check the data: in a VM, NIC↔GPU traffic is peer-to-peer DMA between two passed-through
devices. If the host's IOMMU or root complex blocks those transactions, writes into GPU memory
can be **dropped without any error at the RDMA level**: perftest still prints a bandwidth number.
`gdr-verify` poisons the destination before each transfer and reports how many words never
arrived. Read the hypervisor's `dmesg` too: DMAR/AMD-Vi faults show up there, not in the guest.

How to read the mixed results:

| host↔host | GPU↔GPU | host→GPU / GPU→host | Meaning |
|---|---|---|---|
| ✘ | ✘ | ✘ | Plain RDMA between the VMs is broken: fabric, GIDs/IPs, VF config. Not a GPU problem |
| ✔ | ✘ | one side ✘ | The VM whose GPU memory fails can't do P2P: check that VM/host |
| ✔ | ✔ (slow) | ✔ | Works, but P2P goes through the host root complex: see ATS/ACS/placement below |
| ✔ | ✔ | ✔ | Working |

You can also run `gdr-verify` by hand:

```bash
gcc -O2 -o gdr-verify tools/gdr-verify.c -I/usr/local/cuda/include \
    -L/usr/local/cuda/lib64/stubs -lcuda -libverbs
vm-b$ sudo ./gdr-verify -d mlx5_0 -x 3 -m gpu            # server
vm-a$ sudo ./gdr-verify -d mlx5_0 -x 3 -m gpu vm-b       # client; add --dmabuf for DMA-BUF
```

## Hypervisor requirements

Checked by the test where the guest can see them; the rest has to be checked on the host.

- **Passthrough**: GPU and NIC (PF, or SR-IOV VF) both passed through with VFIO. Plain virtio
  networking can't do RDMA.
- **Placement**: GPU and NIC on the same host PCIe switch or at least the same root complex and
  NUMA node (`nvidia-smi topo -m` and `lspci -tv` **on the host**). Crossing sockets kills bandwidth.
- **Host IOMMU**: VFIO needs it enabled. Peer-to-peer TLPs between the two devices are then
  translated or redirected at the root complex, which must support P2P forwarding. Most current
  server root complexes do; some older or desktop platforms don't.
- **ACS**: on the host, ACS on the switch above the GPU and NIC sends P2P traffic up to the root
  complex. That's what keeps VFIO isolation safe. If both devices go to the **same** VM and are in
  the same IOMMU group, you can trade isolation for speed. Don't disable ACS on a host where other
  tenants' devices share the switch.
- **ATS** on the NIC (VF) and GPU lets the device cache translations and send P2P directly. Without
  it, every P2P transaction is translated at the root complex. Usually slower, but should still work.
- **No vIOMMU in the guest** (or `iommu=pt` in the guest). Two levels of translation is extra
  risk and cost for no benefit here.
- **BAR1 size** comes from the GPU and host: "Above 4G decoding" / Resizable BAR in the host
  BIOS, and the card in compute (not display) mode. A small BAR1 in the guest (256 MiB) usually
  means the host side, not the VM.
- **64-bit MMIO window** in the guest: the guest firmware must be able to map that large BAR1
  (tens of GiB on L40S). If it can't, the GPU fails to initialise in the guest (no device in
  `nvidia-smi`, `NVRM: BAR1 is 0M` / resource errors in dmesg). Enlarge the window: OVMF
  `-fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=262144`, or the equivalent in your platform.
- **PCIe topology in the guest**: with a flat topology, `nvidia-smi topo -m` shows GPU↔NIC as
  `SYS`/`PHB` and NCCL won't use GDR by default. Either build an emulated switch hierarchy
  (QEMU `pcie-root-port` → `x3130-upstream` → `xio3130-downstream`) with GPU and NIC under it, or
  set `NCCL_NET_GDR_LEVEL=SYS` (or provide an NCCL topology file with `NCCL_TOPO_FILE`).
- **memlock**: unlimited in the guest (`install-deps.sh` sets it).

### OpenStack notes

- GPU via a PCI passthrough alias in the flavor; NIC as an SR-IOV port (`--vnic-type direct`),
  or a whole PF via alias.
- Use `hw:pci_numa_affinity_policy` / `hw:numa_nodes=1` so GPU and NIC come from the NUMA node
  the VM is pinned to. Nova doesn't place them under a shared emulated switch, so expect `SYS`/`PHB`
  in the guest topology (see the NCCL note above).
- Use the q35 machine type with UEFI so the large BAR fits. If BAR1 is still small, check how
  your libvirt/QEMU/OVMF version sizes the 64-bit PCI hole.
- RoCE VFs need an IPv4 address on the VF netdev in the guest for the RoCE v2 GID to exist.
