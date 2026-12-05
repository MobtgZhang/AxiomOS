# 平台验收记录

验收环境为 QEMU + EDK2/OVMF 固件，512 MiB 内存，每架构分别配置 1 和 4 个虚拟 CPU。当前验证覆盖从 UEFI 到隔离用户程序、用户态抢占、显式开启抢占的内核纤程，以及 VirtIO PCI 队列中断。没有实机验证；任意内核路径抢占和支持任意设备或目标核的中断分配尚未实现。

四个已验证目标：

- x86-64：q35/OVMF，xAPIC INIT/SIPI、PML4、Local APIC 计时器、MSI-X/xAPIC、Ring 3 + int 0x80。
- AArch64：virt/cortex-a72/AAVMF，MPIDR/PSCI、四级 EL1 页表、generic timer、MSI-X/GICv2m、EL0 + SVC。
- RISC-V64：virt/EDK2，EFI boot hart ID/SBI HSM、Sv48、SBI 计时器、PCI INTx/PLIC、U-mode + ECALL。
- LoongArch64：virt/EDK2，ACPI CorePIC/IOCSR mailbox/IPI、四级页表及 refill、本地计时器、MSI-X/PCH MSI/EXTIOI、PLV3 + SYSCALL。

每个目标分别通过 GNAT 编译公共 Ada 源码及目标后端，生成各自的 EFI PE32+、独立内核 ELF、静态用户 ELF、FAT ESP 与 EXT4 系统盘。ELF 机器类型、重定位与未解析运行时依赖在构建阶段检查。

共同检查项包括：

- UEFI 菜单自动启动、ExitBootServices、真实内存图、物理页/堆读写及统一单调时钟。
- 四级页表实际高地址访问，叶映射在 0/1/2/3 个表页预算下的失败、回滚与成功回收；共享根跨核改权和重映射清零。
- 小型页分配池模拟按需补页触及应急水位，验证只回收请求区间以外的全零页、不丢失非零数据，以及再次访问恢复零页。
- 三个 AP 启动、两轮共享锁任务、邮箱 Busy/旧票据拒绝、Wait 超时后完成收取。
- VirtIO 块读、中断完成、分阶段提交/回收、队列 Busy 和失效票据；设备停止/复位确认后回收 DMA，以及 BSP/AP 并发读取。`AXIOM:BLOCK:IRQ-QUEUE:PASS` 验证两个独立缓冲、逆序回收、队列满拒绝和 FLUSH 互斥。
- `AXIOM:VFS:IRQ-READ-BATCH:PASS` 验证一次用户跨块读产生两个由 IRQ 完成的实际块请求，复制结果后才推进文件偏移。
- PCI 启动路径一次枚举、匹配已注册的驱动，再由生命周期接口启动设备；未匹配的设备不会被初始化。当前根盘和熵驱动各只使用首个匹配实例。
- VirtIO Block 和 Entropy 共用有界 PCI 队列 IRQ 注册和分发。MSI-X 设备共用一个平台向量并检查各自的完成环；PCI INTx 设备先核对各自的 ISR 状态。`AXIOM:PCI:ENTROPY-IRQ:PASS` 要求连续九次经 IRQ 完成、随后注销回调、复位并回收 DMA 页。同一引导核串行管理路由；熵设备尚未接入用户随机源，DMA 不支持 IOMMU 或非一致性缓存维护。
- 实际定时器抢占、共享根的线程创建与阻塞 join、FIFO 用户互斥竞争及共享计算结果验证。
- 内核纤程迁移、睡眠互斥、用户线程迁移与基线浮点上下文；四核共享用户根的 IPI TLB shootdown。
- EXT4 默认根、VFS/句柄权限、用户匿名内存零填充、重映射清零、W^X/对齐/重叠拒绝、跨映射用户复制。
- 用户态 tmpfs 文件写入、带符号 seek、长度查询、权限收缩复制/独立游标、旧句柄拒绝及退出后解除挂载。
- 三个独立用户异常程序：写 supervisor 地址、写只读用户页、写已解除映射页；分别核对异常地址，并检查进程资源回收。

完整验收标记由 `scripts/run-qemu.py` 的 MARKERS 定义；缺少任一标记或 AP 数量不符都会失败。源码边界由 `scripts/check-architecture.py` 检查，不能代替运行证据。

复现入口为 `scripts/test.sh`，可用 `--arch=<架构>` 限定平台。每次运行保存 `build/<arch>/qemu-boot.log` 和 `qemu-result.json`；JSON 包含 QEMU 命令、CPU 数、观测到的 AP 数、检查标记及最终结果。修改源代码后需要重新构建再运行，旧日志只代表生成它时的映像。

磁盘格式解析另外通过宿主 Ada 程序读取六种真实 mkfs 镜像验证。该测试证明公共解析器的所测功能；不能据此扩大为所有特性、可写卷、任意硬件或固件兼容保证。具体限制见 `filesystems.md`。

矩阵使用 `--cpus=4 --test` 和 `--cpus=1 --test`，共八次普通启动；仅四核验收 AP 并行工作。`bash scripts/test-persistence.sh <arch>` 对每个架构及每种 EXT 格式做两次启动，共二十四次，另存 `build/<arch>/qemu-<ext格式>-persist-<启动次数>.log`。`sh scripts/test-ext-qemu.sh <arch>` 额外覆盖四核的 AP 元数据事务 IRQ 恢复；`sh scripts/test-ext-crash-qemu.sh <arch>` 覆盖 QEMU 强制停止和重启恢复。这些测试不覆盖实机断电、设备迟到 DMA 或硬件压力。

普通启动还要求 `AXIOM:USER:SPAWN-IPC:PASS` 和 `AXIOM:USER:PROCESS-WAIT:PASS`，分别检查用户态 ELF 启动与邮箱、父进程真正阻塞后恢复。可用 `--memory-mib=1024 --min-usable-mib=900` 启动并断言 PMM 提供至少 900 MiB 可分配内存。`AXIOM:USER:MAP-RANGES:PASS` 还验证 2 MiB 按需映射和跨两个相邻映射的 4 MiB 改权与解除映射。

`AXIOM:SCHED:RESIDENT:PASS` 在常驻调度循环中的 `/bin/init` 完成后输出。`AXIOM:SCHED:MIXED:PASS` 要求内核纤程让出后经过用户派发再恢复，并验证进程页与纤程栈全部回收。`AXIOM:SCHED:RESIDENT-THREADS:PASS` 验证常驻共享线程创建、join 和带代次的槽复用。四核启动额外要求 `AXIOM:SCHED:REMOTE-SPAWN:PASS`，验证子进程实际在另一核完成、回收地址空间后父进程读到正确退出码和 IPC 数据；`AXIOM:SCHED:BALANCE:PASS` 和 `AXIOM:SCHED:BALANCE-BUSY:PASS` 分别检查向空闲核和已有入队或待入队实体的低负载核转交任务。
