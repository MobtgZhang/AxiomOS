# 用户态 ABI v1

调用号由 `kernel/syscall/axiomos-syscall.ads` 定义；Ada 用户入口为 `libs/sysapi/sysapi.ads`。陷入接口支持调用号和三个 64 位参数。成功返回非负值；错误返回 `-(Status'Pos + 1)` 的 64 位补码。状态枚举取自 `AxiomOS.Types`，变更顺序需要更新 ABI。

## 陷入约定

- x86-64：`int 0x80`，RAX 为调用号，RDI/RSI/RDX 为参数，RAX 返回。
- AArch64：`svc #0`，X8 为调用号，X0/X1/X2 为参数，X0 返回。
- RISC-V：`ecall`，A7 为调用号，A0/A1/A2 为参数，A0 返回。
- LoongArch64：`syscall 0`，A7 为调用号，A0/A1/A2 为参数，A0 返回。

`Sysapi.Call` 经汇编把目标函数调用约定转换为陷入寄存器。x86-64 普通裸机函数调用使用 Microsoft x64 ABI，与上述系统调用寄存器不同。新线程入口按目标普通函数调用约定接收一个 64 位参数，并取得独立栈。调度器保存基线浮点及 SIMD 现场，具体 ISA 扩展见 `docs/locking.md`。

## 已实现调用

- 0 Exit_Process(code)：单线程进程关闭句柄并转为 zombie；在共享线程组中仅退出调用线程，保留共享资源直到整个组结束。退出码截取低 32 位。
- 1 Read(handle, address, length)：验证用户写权限，读取最多 4096 字节。EXT 普通文件读取可阻塞等待块中断；同一句柄已被其他线程用于挂起的 I/O 时返回 Busy，使用独立句柄的同核线程可同时排队。
- 2 Write(handle, address, length)：验证用户读权限，写入最多 4096 字节。可写 EXT 的原地覆盖可阻塞等待块中断；先复制用户数据，成功 FLUSH 后才推进偏移。读写共用句柄占用标志，等待状态归调用线程所有。
- 3 Open(path_address, path_length, rights)：路径最长 127 字节，不含尾 NUL；rights bit 0 为读，bit 1 为写。打开已有文件或字符设备，不创建文件。未缓存的磁盘路径可挂起等待 I/O。
- 4 Close(handle)：关闭带代次句柄，旧句柄失效。
- 5 Spawn(path_address, path_length, argument)：从 VFS 装载静态 ELF，建立独立地址空间和栈。子进程继承凭据，但不继承父进程句柄或 EXT 元数据写权限；入口接收一个 64 位参数。装载走块中断等待，成功后返回带代次 PID，目标由常驻调度器按各 CPU 已分配的实体数选择。路径限制与 Open 一致。
- 6 Wait(child_pid)：仅父进程可等待；子进程尚未退出时挂起调用者。退出后回收子进程 PID，返回低 32 位退出码（用户故障为 128）。子进程的页表和页面在离开该用户根后回收，不保留到 Wait；父进程先退出时，内核回收已退出子进程，并接管仍在运行的子进程。
- 7 Map(address, length, permissions)：映射按页清零的匿名内存，物理页可不连续，返回 address。权限 bit 0/1/2 为读/写/执行，必须可读，禁止 W+X。设置 bit 3 时预留区间，首次访问或准备系统调用缓冲时才分配数据页，不允许执行。默认仍立即分配。
- 8 Unmap(address, length)：解除匿名地址范围并回收其中已驻留的页，返回 0；允许部分解除或跨相邻区域，拒绝空洞。
- 9 IPC_Send(peer_pid, address, length)：向父进程（`peer_pid = 0`）或指定的直接父/子进程发送 1–64 字节。返回写入长度；对方单槽邮箱满时返回 Would_Block，不覆盖旧消息。
- 10 IPC_Receive(address, capacity, 0)：取出一条消息，前 8 字节为小端发送者 PID，其余为消息负载。返回总字节数；邮箱为空时返回 Would_Block。缓冲区不合法或容量不足不会丢弃消息。
- 11 Clock_Get()：返回内核启动时钟基点后的单调微秒值。跨核使用需目标计数器同步，当前验收范围是 QEMU。
- 12 Thread_Yield()：有同核且符合调度资格的线程时切换到该线程；否则继续执行调用者。调用者恢复后返回 0，不消耗一笔定时器时钟记账。
- 13 Protect(address, length, permissions)：修改匿名地址范围的权限，返回 0；范围规则同 Unmap，W^X 规则同 Map。
- 14 Seek(handle, offset, origin)：offset 为有符号 64 位二进制补码，origin 0/1/2 表示文件首/当前位置/文件尾；返回新偏移。仅普通文件支持，禁止负位置及超出 I64 最大值。
- 15 Stat_Length(handle)：返回文件长度。
- 16 Duplicate(handle, rights)：复制句柄，权限只能收缩；新句柄从当前偏移开始，之后偏移独立，不采用 POSIX dup 的共享游标语义。
- 17 Mutex_Lock(slot) / 18 Mutex_Unlock(slot)：共享线程组四个锁槽（1–4），遇到竞争时阻塞并按 FIFO 移交；递归锁定和非所有者释放返回错误。
- 19 Thread_Create(entry, argument)：常驻进程可用 ELF 的可执行用户地址启动共享线程组并创建线程，返回带代次的组内 ID。入口须调用 0 退出，不能正常返回。线程共享页表与句柄表，使用独立栈；每组容量为参与 CPU 数的两倍（含主线程）。已 join 的常驻工作线程槽可复用。
- 20 Thread_Join(thread_id)：共享线程组内阻塞直到目标退出，返回低 32 位退出码（用户故障为 128）。目标只允许一名回收者；拒绝自等和纯 join 环；不存在、代次不匹配或已回收的 ID 返回 Not_Found。
- 21 File_Create(path_address, path_length)、22 File_Grow(path_address, path_length, length)、23 File_Remove(path_address, path_length)：EXT 元数据事务完成后才向用户返回；IRQ 模式下等待磁盘不占用调用 CPU。进程必须由内核显式授予元数据修改权限，启动时只授予可写盘验收程序。路径限制与 Open 一致；扩容和删除打开中的文件返回 Busy。EXT2 不支持这些调用。
- 24 Thread_Move(cpu)：仅共享线程组可用。迁移调用者到指定的零基参与 CPU，在目标 CPU 恢复并返回该编号；目标就是当前 CPU 时立即返回。无效编号返回 Invalid_Argument。

常驻单线程和共享线程进程都可使用 5、6、9、10；Spawn 还要求 IRQ 块续体可用。邮箱属于进程，不是通用端点，尚不支持句柄传递、共享缓冲区或阻塞收发。

## 内存及执行限制

动态区域为 `[0x10_0000_0000, 0x10_1000_0000)`；起址与长度均须 4 KiB 对齐，单次 Map 最多 2 MiB，每进程动态提交最多 16 MiB。Unmap/Protect 可拆分或跨相邻匿名区域，范围上限为 16 MiB；若范围有空洞或拆分超过 128 条映射记录的容量，则不修改。ELF 和用户栈不可用这两个调用修改。分配与表页失败均回滚。

Read/Write 在消费文件偏移前验证整个用户缓冲，并填充需要的按需页；分配失败返回 `Out_Of_Memory`，撤回本次新装入的页，调用前已驻留的页不变。普通用户指令缺页时若无法分配，则按用户故障退出（128），不重试至无穷。缓冲可跨相邻映射及不连续物理页。静态 Ada ELF 使用独立进程根，同一进程的线程共享该根。内核页 supervisor、代码不可写、用户数据和栈不可执行。共享组内禁止动态可执行映射；修改页表之前等待其他 CPU 退出该用户根；内核异常进入 panic。

定时器抢占保存整数及基线浮点现场，可同时在最多四个 CPU 运行用户线程。共享组可显式迁移；常驻调度器可在调度边界把已保存现场的可运行进程或线程转交给空闲或负载较低的 CPU。系统调用不是可抢占内核线程。当前没有独立周期再均衡器、地址随机化、动态链接或完整 Ada 任务/异常运行时。
