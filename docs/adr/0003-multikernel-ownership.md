# ADR 0003: Evolve AxiomOS toward a multikernel

**Status:** Accepted. This supersedes the architecture direction in the initial design report and ADR 0002; it does not invalidate their completed subsystem work.

## Decision

Give each CPU or hardware locality domain an explicit owner for mutable state. Use bounded messages to request changes from that owner. Shared memory can carry messages and explicitly shared data; it does not give every CPU the right to mutate another CPU's scheduler or a device's private state. HAL backends deliver interrupts and enforce hardware ordering. The protocol belongs in common Ada code and must not depend on an ISA.

## Current boundary

Each CPU owns its EEVDF run queue for user threads and kernel fibers. Remote user-thread creation, explicit migration and automatic donation post to the target CPU's FIFO admission inbox. A migrating context leaves the source's user page-table root and run queue before publication. The inbox is bounded by the existing thread slots, with at most one outstanding admission per thread. The target consumes the message and creates its own fair-queue entity. The IPI is a notification, not the message itself.

Admission, reply and memory inboxes have individual queue locks and one consumer each. Each process slot maps to a home CPU for the lifetime of its address space, independent of thread placement. The boot CPU consumes the device inbox. A thread leaves its user root and run queue before handing its request slot to a service. The service returns that slot to the original CPU's reply inbox. The original CPU owns resumption, including restoring the original instruction and registers for a page fault.

The address-space owner resolves demand faults and serves resident `map`, `unmap`, `protect`, user-thread stack creation and syscalls that access user buffers. Requests carry a generation-tagged PID. The boot CPU owns VFS continuations, handle state and PCI queue IRQ dispatch. It sends read data to the address-space owner in the kernel request slot. The address-space owner validates the destination, copies the data and returns the result to the boot CPU. The handle stays busy until the boot CPU consumes that result and commits the offset after a successful copy. The calling scheduler then resumes the thread.

For `spawn`, the boot CPU reserves a process slot, stages the ELF and opens the initial console handle. The address-space owner installs the image and publishes readiness. A retiring thread leaves its root and run queue before sending the retirement request to that owner. Pending stack retirement counts toward the thread group's lifetime. The owner destroys the address space after the last thread and the boot CPU closes the handles before publishing the exit status. Failed installation follows the same resource order before recycling the slot.

Resident address spaces take page tables, user frames and mapping metadata from fixed home-CPU pools carved out before launching resident schedulers. A fault can request bounded zero-page reclaim from another process in the same allocation domain. The boot-time reclaim probe still exercises handoffs between different owners with a shared test allocator. Kernel fiber stacks use the remaining boot allocator under `Kernel_Page_Guard`, independently of the fiber lifecycle and mutex state. Where both locks are required, the kernel page lock precedes the fiber lock.

Queue operations only move entries. Consumers release the inbox lock before touching process, VM or VFS state. The kernel uses one linked image and a shared address space. Each process slot has its own root gate. Entering a root publishes it while holding the gate. Revocation holds the gate across the mapping change and waits for active CPUs to switch to the kernel root and complete the local TLB flush. The IPI handler acknowledges this without taking a lock. `Process_VM_Guard` still protects process and thread-group metadata, IPC and parts of the runtime VM path. Resident ELF installation, explicit mapping updates, stack release, address-space destruction and VFS execution run outside that shared lock. Early boot probes retain synchronous paths.

## Implications for the remaining work

| Area | Ownership boundary and next milestone |
| --- | --- |
| Scheduling | Exchange bounded load summaries across CPUs. Keep donation a source-owner decision and admission a destination-owner decision. Test idle and busy receivers, then test topology preferences and migration under mixed user/fiber load. |
| Preemption and context | Make the preemption state and trap stack CPU-local. Expand preemption to audited continuations without holding a lock while waiting for another owner. Negotiate vector capabilities before allowing migration across CPUs. |
| Memory | Add bounded page loans between pools and give VM objects explicit owners for cache pages and COW references. Reduce the remaining shared lock scope in the runtime VM path. |
| Devices | Extend the boot CPU's request and reply protocol to per-device owners that control IRQ routes, DMA mappings and teardown. Explicitly model coherent and non-coherent mappings and wait for device quiescence before reuse. |
| Storage | Give each writable mount a transaction owner. Keep EXT4 layout compatibility, journal ordering and recovery tests separate from the transport used to reach that owner. Reject unsupported layouts before updating the disk. |

Do not add a new global mutable queue or lock as the permanent solution to cross-CPU coordination. Retire shared transitional state incrementally, with tests for bounded queues, concurrent owners and owner handoff before removing the old path.
