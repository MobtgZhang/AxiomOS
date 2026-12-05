# AxiomOS

AxiomOS is a freestanding operating system written primarily in Ada 2022 and built with Alire, GNAT and GPRbuild. It develops its own kernel architecture: scheduling, memory and VFS policy live in `kernel/`, portable HAL contracts in `hal/`, ISA mechanisms in `arch/<isa>/`, and QEMU board discovery in `platform/`.

The native UEFI loader starts an independently linked Ada kernel. After `ExitBootServices`, the kernel initializes physical memory and hardware page tables, binds VirtIO devices, mounts the default read-only EXT4 system volume, and starts static Ada userspace on the resident scheduler.

## Validated targets

x86-64, AArch64, RISC-V64 and LoongArch64 use the same common kernel code and separate HAL backends. All four pass cross-builds and single-vCPU and four-vCPU UEFI/QEMU acceptance. The four-vCPU runs use 1 GiB of guest RAM and verify at least 900 MiB of allocatable physical memory. The EXT persistence, metadata and forced-stop recovery tests also pass on all four targets. Physical hardware is not covered by these tests.

The cards show `uname -a` from each target image.

<table>
<tr>
<td><img src="assets/uname-x86_64.png" alt="x86-64 uname result" width="430"></td>
<td><img src="assets/uname-aarch64.png" alt="AArch64 uname result" width="430"></td>
</tr>
<tr>
<td><img src="assets/uname-riscv64.png" alt="RISC-V64 uname result" width="430"></td>
<td><img src="assets/uname-loongarch64.png" alt="LoongArch64 uname result" width="430"></td>
</tr>
</table>

## Implemented subsystems

| Subsystem | Current support | Limits |
| --- | --- | --- |
| Scheduling and SMP | Resident per-CPU dispatch, timer-preempted EEVDF user threads, `spawn`/`wait`, bounded parent-child IPC, `thread_yield`, thread join, explicit migration and load transfer at switch boundaries. Kernel fibers support sleeping mutexes and scoped preemption; the four HALs preserve baseline FP state and SIMD where supported. | User threads and kernel fibers do not share a fair queue. Kernel preemption is limited to designated IRQ-safe, lock-free regions. No topology-aware balancing or extended vector state beyond the baseline. |
| Memory | Four-level hardware page tables, W^X, scattered frames for demand-paged anonymous mappings, partial unmap and protection changes. TLB shootdown IPIs quiesce shared user roots before the kernel changes mappings or frees frames. The physical allocator indexes free runs by size; if frame allocation fails during demand paging, the kernel can reclaim a limited number of zero pages from the same address space. | Only RAM in the 4 GiB identity window is imported. The buddy allocator and VMA table are tested separately from the runtime paths. No global reclaim, swap, copy-on-write, file-backed mappings or page cache. |
| Drivers and I/O | PCI enumeration precedes driver matching and startup. VirtIO Block and Entropy share a coherent identity-mapped DMA interface and PCI queue IRQ dispatch on the boot CPU. A block completion wakes the VFS continuation, which finishes the operation and notifies the caller's CPU to resume the syscall. | One cross-block read can submit two requests in flight; separate VFS continuations are serialized. No general IRQ allocator, non-coherent DMA or IOMMU support. |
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

The unified test script accepts `--arch=<target>`, `--cpus=<count>`, `--timeout=<seconds>` and `--host-only`. Use `--memory-mib=1024 --min-usable-mib=900` with `scripts/run-qemu.py` to repeat the larger-memory check. Generated images and serial logs are kept under `build/` and ignored by Git.

## Storage checks

Use disposable images only. After building a target, run:

| Command | What it verifies |
| --- | --- |
| `bash scripts/test-persistence.sh <target>` | EXT2/3/4 overwrite, flush and reboot readback. |
| `sh scripts/test-ext-qemu.sh <target>` | EXT3/4 metadata changes, cross-CPU IRQ completion and internal journal replay. |
| `sh scripts/test-ext-crash-qemu.sh <target>` | Inject a home-block write error after the journal commit is flushed, force-stop QEMU, and verify recovery on restart. |
| `sh scripts/test-ext-transactions.sh` | Model flush durability on the host, inject transaction and replay failures, and check resulting images with `e2fsck`. |

These checks cover simulated faults and guest restarts, not torn writes or power loss on physical devices. The default system volume stays read-only; see [the serial storage console](docs/filesystems.md#串口持久化) for an opt-in writable demo.
