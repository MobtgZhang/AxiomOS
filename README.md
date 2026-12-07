# AxiomOS

AxiomOS is a freestanding operating system written primarily in Ada 2022 and built with Alire, GNAT and GPRbuild. It develops its own kernel architecture: scheduling, memory and VFS policy live in `kernel/`, portable HAL contracts in `hal/`, ISA mechanisms in `arch/<isa>/`, and QEMU board discovery in `platform/`.

The **multikernel** design gives each participating CPU separate idle and dispatch page-table roots. Private mappings hold the CPU's resident thread records, saved registers, EEVDF run queue, continuations, and guarded scheduler and trap stacks. Each process owner keeps thread-group membership, joins, mutex queues, child indexes, and mailboxes in its own mapping. CPUs share an explicit transport window for bounded messages, generation-tagged request tokens, load summaries, and TLB coordination. A thread can move between execution CPUs without moving its process owner. When multiple CPUs participate, a secondary CPU owns resident VFS work; the boot CPU still receives the hardware block interrupt and forwards completion wakeups.

The linked kernel image and much of the direct map are still shared. `Process_VM_Guard` still protects shared process slots, PID recycling, and parts of VM. The private mappings enforce ownership conventions; they are not security boundaries between mutually untrusted supervisor code. See the [ownership and messaging decision](docs/adr/0003-multikernel-ownership.md).

The native UEFI loader starts an independently linked Ada kernel. After `ExitBootServices`, the kernel initializes physical memory and hardware page tables, binds VirtIO devices, mounts the default read-only EXT4 system volume, and starts static Ada userspace on the resident scheduler.

## Validated targets

x86-64, AArch64, RISC-V64, and LoongArch64 share the common kernel code and use separate HAL backends. All four pass cross-builds and UEFI/QEMU acceptance with one and four vCPUs. The four-vCPU runs check private page-table views, cross-owner `wait` and IPC, opt-in fiber migration at yield, and block completion wakeups on the VFS service CPU. They also check that at least 900 MiB of a 1 GiB guest is allocatable. A separate x86-64 run checks AVX state preservation and two firmware locality domains. EXT persistence and crash recovery have separate test suites. These tests do not cover physical hardware.

### Guest `uname -a` screenshots

Each image shows the actual `uname -a` command and reply captured from a four-vCPU UEFI/QEMU guest and rendered from its serial transcript. The command reports the AxiomOS build version and the guest architecture, not the host operating system.

<table>
  <tr>
    <td align="center" width="50%"><strong>x86-64</strong><br><img src="assets/uname-x86_64.png" alt="uname -a: AxiomOS x86_64 0.1.0-dev AxiomOS" width="420"></td>
    <td align="center" width="50%"><strong>AArch64</strong><br><img src="assets/uname-aarch64.png" alt="uname -a: AxiomOS aarch64 0.1.0-dev AxiomOS" width="420"></td>
  </tr>
  <tr>
    <td align="center" width="50%"><strong>RISC-V64</strong><br><img src="assets/uname-riscv64.png" alt="uname -a: AxiomOS riscv64 0.1.0-dev AxiomOS" width="420"></td>
    <td align="center" width="50%"><strong>LoongArch64</strong><br><img src="assets/uname-loongarch64.png" alt="uname -a: AxiomOS loongarch64 0.1.0-dev AxiomOS" width="420"></td>
  </tr>
</table>

After building a target, run the following with a disposable EXT4 image. Change `target` to `aarch64`, `riscv64` or `loongarch64` to view another guest.

```bash
target=x86_64
demo_dir=$(mktemp -d)
python3 scripts/make-root.py --arch="$target" --kind=ext4 --output="$demo_dir/root.ext4"
python3 scripts/run-qemu.py --arch="$target" --cpus=4 --memory-mib=1024 \
    --output-dir="$demo_dir/qemu" --data-write-disk="$demo_dir/root.ext4"
```

Enter `uname -a` at the `axiom>` prompt. This command belongs to the opt-in serial storage console.

## Implemented subsystems

| Subsystem | Current support | Limits |
| --- | --- | --- |
| Scheduling and SMP | Per-CPU EEVDF queues schedule user threads and kernel fibers. Destination CPUs admit remote work from FIFO inboxes. The scheduler prefers nearby CPUs at equal load. Opt-in fibers can migrate at an eligible yield; by default they stay pinned. The four HALs preserve baseline FP/SIMD state where supported; x86-64 also preserves AVX on supported CPUs. | No periodic topology rebalancer. Kernel preemption does not extend to arbitrary syscalls or VFS continuations. Timer-interrupted fiber continuations are not migrated. Other extended vector states are not supported. |
| Job placement | Resident `spawn` uses per-owner PID shards and job managers, bounded retries, and separate execution placement. Job selection compares load, available pages and firmware locality in that order. Owners release job reservations, destroy address spaces and publish exit after handle closure. | Admission estimates startup pages; it is not a lifetime memory quota or a public batch-job API. Page pools are not physically NUMA-placed. |
| Memory | Four-level hardware page tables, CPU-private scheduler and process endpoint mappings, a shared transport window, W^X, and demand-paged anonymous mappings. TLB shootdowns quiesce logical user roots before mapping changes or frame reuse. Resident pools support bounded zero-page reclaim within each allocation domain. | The boot allocator imports RAM in the 4 GiB identity window. Resident pools have fixed budgets. General reclaim, swap, copy-on-write, file-backed mappings and page cache remain future work. |
| Drivers and I/O | PCI enumeration precedes driver matching and startup. VirtIO Block and Entropy share a coherent identity-mapped DMA interface. The boot CPU receives the hardware block IRQ and forwards completion notification to the VFS owner. The address-space owner validates and copies read data; the VFS owner commits the offset only after successful copy-out. | One cross-block read can submit two requests in flight. Separate VFS continuations are serialized. Hardware IRQs are not rerouted to the service CPU. General IRQ allocation, non-coherent DMA and IOMMU support remain future work. |
| VFS and storage | Read-only FAT16/FAT32/NTFS and EXT2/3/4; writable `tmpfs`; mount routing, generation-tagged handles and independent stream offsets. Opt-in EXT2/3/4 overwrites flush before returning. EXT3/4 also support bounded file creation, growth, removal and replay of committed internal journal transactions across block groups. | Metadata transactions touch at most four active block groups and require supported on-disk layouts. EXT2 and ordinary overwrites are not crash-atomic. External journals are unsupported; recovery has not been verified on physical devices. |

See the [syscall ABI](docs/abi.md), [locking and CPU context](docs/locking.md), [memory management](docs/memory.md), [filesystem limits](docs/filesystems.md), and [platform acceptance matrix](docs/platform-support.md) for details.

## Build and test

Install the pinned tools described in [Toolchains](toolchains/README.md), then run:

    alr -n build
    alr -n run
    scripts/build.sh --arch=all
    scripts/test-storage.sh
    scripts/test.sh

To run one target directly:

    python3 scripts/run-qemu.py --arch=x86_64 --cpus=4 --test
    python3 scripts/run-qemu.py --arch=aarch64 --cpus=4 --test
    python3 scripts/run-qemu.py --arch=riscv64 --cpus=4 --test
    python3 scripts/run-qemu.py --arch=loongarch64 --cpus=4 --test

The unified test script accepts `--arch=<target>`, `--cpus=<count>`, `--timeout=<seconds>` and `--host-only`. Use `--memory-mib=1024 --min-usable-mib=900` with `scripts/run-qemu.py` to repeat the larger-memory check. On x86-64, add `--x86-numa` with four vCPUs to verify SRAT locality discovery, or `--x86-avx` to verify the upper halves of the YMM registers. Generated images and serial logs are kept under `build/` and ignored by Git.

## Storage checks

Use disposable images only. After building a target, run:

| Command | What it verifies |
| --- | --- |
| `bash scripts/test-persistence.sh <target>` | EXT2/3/4 overwrite, flush and reboot readback. |
| `sh scripts/test-ext-qemu.sh <target>` | EXT3/4 metadata changes, cross-CPU IRQ completion and internal journal replay. |
| `sh scripts/test-ext-crash-qemu.sh <target>` | Inject a home-block write error after the journal commit is flushed, force-stop QEMU, and verify recovery on restart. |
| `sh scripts/test-ext-transactions.sh` | Model flush durability on the host, inject transaction and replay failures, and check resulting images with `e2fsck`. |

These checks cover simulated faults and guest restarts, not torn writes or power loss on physical devices. The default system volume stays read-only; see [the serial storage console](docs/filesystems.md#串口持久化) for an opt-in writable demo.
