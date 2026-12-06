# AxiomOS

AxiomOS is a freestanding operating system written primarily in Ada 2022 and built with Alire, GNAT and GPRbuild. It develops its own kernel architecture: scheduling, memory and VFS policy live in `kernel/`, portable HAL contracts in `hal/`, ISA mechanisms in `arch/<isa>/`, and QEMU board discovery in `platform/`.

The **multikernel** design gives each CPU its own run queue and bounded admission, reply and memory inboxes. An address space has a stable home CPU for ELF installation, demand faults, VM syscalls, user-buffer access, stack reclamation and teardown. Resident page tables and backing frames come from home-CPU pools. Each process slot has a gate for publishing and quiescing its hardware root. The boot CPU owns resident VFS and handle state and coordinates image staging, read offset commits and exit cleanup. The process and VM lock still protects shared process, thread-group and IPC metadata and parts of the runtime VM path. See the [ownership and messaging decision](docs/adr/0003-multikernel-ownership.md).

The native UEFI loader starts an independently linked Ada kernel. After `ExitBootServices`, the kernel initializes physical memory and hardware page tables, binds VirtIO devices, mounts the default read-only EXT4 system volume, and starts static Ada userspace on the resident scheduler.

## Validated targets

x86-64, AArch64, RISC-V64 and LoongArch64 use the same common kernel code and separate HAL backends. All four pass cross-builds and single-vCPU and four-vCPU UEFI/QEMU acceptance, including mixed scheduling, inbox draining, parked fault retry, VM syscalls from migrated threads and read copy-out by the address-space owner. The four-vCPU runs use 1 GiB of guest RAM and verify at least 900 MiB of allocatable physical memory. EXT persistence and crash recovery have separate test suites. Physical hardware is not covered by these tests.

### Guest `uname -a` screenshots

Each screenshot captures `uname -a` in the AxiomOS serial console of a four-vCPU QEMU guest.

<table>
  <tr>
    <td align="center" width="50%"><strong>x86-64</strong><br><img src="assets/uname-x86_64.png" alt="AxiomOS x86_64 0.1.0-dev AxiomOS" width="430"></td>
    <td align="center" width="50%"><strong>AArch64</strong><br><img src="assets/uname-aarch64.png" alt="AxiomOS aarch64 0.1.0-dev AxiomOS" width="430"></td>
  </tr>
  <tr>
    <td align="center" width="50%"><strong>RISC-V64</strong><br><img src="assets/uname-riscv64.png" alt="AxiomOS riscv64 0.1.0-dev AxiomOS" width="430"></td>
    <td align="center" width="50%"><strong>LoongArch64</strong><br><img src="assets/uname-loongarch64.png" alt="AxiomOS loongarch64 0.1.0-dev AxiomOS" width="430"></td>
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
| Scheduling and SMP | Resident per-CPU EEVDF queues schedule both user threads and kernel fibers. The destination CPU admits remote work from its FIFO inbox. User threads support `spawn`/`wait`, bounded parent-child IPC, yield, join and explicit migration. Kernel fibers support sleeping mutexes and timer preemption outside IRQ-masked sections. The four HALs preserve baseline FP/SIMD state where supported; x86-64 also preserves AVX state on supported CPUs. | Kernel preemption does not extend to arbitrary syscalls or VFS continuations. Automatic donation moves saved user contexts at switch boundaries; it does not migrate fibers or use CPU topology. Other extended vector states are not supported. |
| Memory | Four-level hardware page tables, W^X, demand-paged anonymous mappings backed by scattered frames, partial unmap and protection changes. TLB shootdowns quiesce user roots before changes or frame reuse. Resident user pools support bounded zero-page reclaim within each allocation domain. | The boot allocator imports RAM in the 4 GiB identity window. Resident pools have fixed budgets. General reclaim, swap, copy-on-write, file-backed mappings and page cache remain future work. |
| Drivers and I/O | PCI enumeration precedes driver matching and startup. VirtIO Block and Entropy share a coherent identity-mapped DMA interface and PCI queue IRQ dispatch on the boot CPU. A block completion wakes the VFS continuation. The address-space owner revalidates read destinations and copies the data. The boot CPU advances the handle offset only after successful copy-out. | One cross-block read can submit two requests in flight. Separate VFS continuations are serialized. General IRQ allocation, non-coherent DMA and IOMMU support remain future work. |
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

The unified test script accepts `--arch=<target>`, `--cpus=<count>`, `--timeout=<seconds>` and `--host-only`. Use `--memory-mib=1024 --min-usable-mib=900` with `scripts/run-qemu.py` to repeat the larger-memory check. On x86-64, add `--x86-avx` to exercise the XSAVE path and verify the upper halves of the YMM registers. Generated images and serial logs are kept under `build/` and ignored by Git.

## Storage checks

Use disposable images only. After building a target, run:

| Command | What it verifies |
| --- | --- |
| `bash scripts/test-persistence.sh <target>` | EXT2/3/4 overwrite, flush and reboot readback. |
| `sh scripts/test-ext-qemu.sh <target>` | EXT3/4 metadata changes, cross-CPU IRQ completion and internal journal replay. |
| `sh scripts/test-ext-crash-qemu.sh <target>` | Inject a home-block write error after the journal commit is flushed, force-stop QEMU, and verify recovery on restart. |
| `sh scripts/test-ext-transactions.sh` | Model flush durability on the host, inject transaction and replay failures, and check resulting images with `e2fsck`. |

These checks cover simulated faults and guest restarts, not torn writes or power loss on physical devices. The default system volume stays read-only; see [the serial storage console](docs/filesystems.md#串口持久化) for an opt-in writable demo.
