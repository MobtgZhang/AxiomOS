# 存储与文件系统

默认启动布局为 FAT ESP + 独立 EXT4 系统盘。固件从 ESP 读取原生 EFI 应用、内核 ELF 和救援 initramfs；退出 Boot Services 后，Ada VirtIO 驱动读取系统盘，VFS 挂载 EXT4，用户 ELF 和 `/etc/motd` 从 EXT4 读取。系统盘挂载失败会明确 panic，不会用 initramfs 冒充 EXT4 启动。

## 模块边界

- `Drivers.PCI`：MCFG/ECAM 枚举及 VirtIO PCI 能力结构。
- `Drivers.Virtio_Block`：现代 VirtIO PCI、split virtqueue、DMA 缓冲、带票据的扇区读、写和 FLUSH IRQ 完成。
- `Storage`：带长度和基址的块设备视图，统一字节范围检查。
- `Storage.Endian` / `Storage.Checksums`：有界小端字段读取、名字比较、CRC32C。
- `Storage.FAT`：BPB、簇链、FAT16 固定根目录、FAT32 簇根目录、8.3/LFN。
- `Storage.Ext`：超级块、组描述符、inode、目录、直接/三级间接块、EXT4 extent 树、稀疏数据。
- `Storage.NTFS`：卷参数、MFT、USA 修复、属性、驻留/非驻留数据、带符号数据运行表、目录索引和分配位图。
- `Storage.Volumes`：格式识别、逐分量路径查找、统一读取接口。
- `VFS.Mounts`：根及附加卷挂载、分量边界最长前缀路由、磁盘 inode 缓存、挂载写入策略与忙卸载。
- `IO.Handles` / `IO.Streams`：句柄代次、打开引用、权限收缩复制、seek/stat 与流读写。

磁盘文件按需读取，不复制进 tmpfs；文件读取不受 tmpfs 的 32 KiB 上限限制。当前静态用户 ELF 装载缓冲仍限制为 32 KiB，VFS 文件大小上限为 `Natural'Last`，节点缓存 64 个。上限耗尽必须返回错误。

## 当前实现边界

FAT16/FAT32/NTFS 和默认 EXT4 系统盘只读，tmpfs 可写。EXT2/3/4 仅在显式选用可丢弃镜像时允许覆盖现有可写常规文件的预分配、已初始化区间；拒绝空洞和越过 EOF，成功前执行 VirtIO FLUSH。普通覆盖写不经过日志，错误或断电可能只写入一部分。EXT2 不支持元数据修改或日志恢复；NTFS dirty 卷拒绝挂载。

元数据写入限于 **4 KiB 块、已初始化位图、内部日志**的 EXT3/4。目录、文件 inode 和数据可位于不同块组；所属组空间不足时可从其他组分配。同一事务最多载入四个块组（含日志组），提交所有受影响的位图、组描述符、超级块计数和文件变更。内部日志及其索引块仍须在第 0 组；多组卷不允许 `flex_bg`，主组描述符表须放得进一块。只编辑常规单链接文件；扩容和删除支持非稀疏文件，直接块最多 12 块（48 KiB），EXT4 inode 内最多四段 extent、合计 32 块（128 KiB）。创建先复用线性目录空闲记录，不够时把新的目录块、父 inode 和新文件 inode 纳入同一事务；目录增长仍限 12 块和同样的映射格式。拒绝打开中的文件扩容或删除，不支持 rename、硬链接管理、索引目录或外部映射树写入。用户态调用 21–23 走同一 VFS 路径，只对显式授权的可写盘验收进程开放。事务 I/O 出错后冻结该挂载的文件 I/O，需重启或重新挂载恢复。

事务先持久化日志映像，再置 `needs_recovery`、发布日志起点、持久化提交块，随后回写主区、清空日志并最后清除恢复标记。EXT4 新事务启用日志 CRC32C v3。恢复支持内置 JBD/JBD2 日志的无校验和格式和 CRC32C v3，扫描最多 4096 个日志块和 1024 项，支持环回绕、转义和撤销；只应用已提交事务。只读挂载不尝试恢复。外置日志、fast commit、v1/v2 校验和及 orphan 清理不支持。恢复依赖可靠的 FLUSH 和设备写入语义，不承诺介质写撕裂或任意介质损坏可修复。

FAT 支持 FAT16/FAT32（不支持 FAT12/exFAT），短文件名与 ASCII LFN，读取簇链有上限；尚未实现完整 Unicode 名称转换。NTFS 支持 ASCII 路径、不分大小写比较、普通未压缩未加密数据、稀疏 run；拒绝扩展属性列表和压缩/加密属性；不实现重解析点、硬链接管理、命名流、NTFS 日志恢复或完整 `$UpCase` Unicode 语义。非驻留目录索引通过位图筛选有效 INDX 页，目前采用有界扫描。

EXT2/3 支持直接及单/双/三级间接寻址。EXT4 支持至 4 KiB 块、64bit 描述符、flex_bg、metadata_csum_seed、extent 树及未初始化 extent 零读取。启用 metadata_csum 时检查超级块、组描述符、inode、extent 索引块与普通目录块校验和；文件数据本身没有额外校验。索引目录、bigalloc、加密、inline data、meta_bg 等未实现布局明确返回 Unsupported。普通路径不跟随符号链接。

当前 QEMU 使用独立原始文件系统镜像作为整块系统盘，没有实现 GPT/MBR 分区自动选择。PCI 后端扫描 MCFG 各区域的总线、设备及多功能函数，检查能力链边界/循环及必要的 VirtIO 能力。当前仅验证固件已配置 BAR 的四个 QEMU 平台；尚无通用 PCI 桥配置、BAR 空间分配、NVMe/SATA、IOMMU 或非一致性 DMA 支持。各 CPU 上的用户线程可提交磁盘 `open`、普通文件读、预分配区间覆盖写和 EXT3/4 元数据事务。BSP 单 FIFO 在独立内核栈上执行同一套 VFS/EXT 代码；未缓存的路径查找、inode/块映射、扇区读写与 FLUSH 均可挂起，等待期间不持有调度自旋锁。块 IRQ 唤醒执行栈，操作完成后通知原 CPU 恢复系统调用。内存节点和已缓存的路径通常不进入 FIFO；元数据事务期间的打开请求排在事务之后，避免在删除或扩容前建立新的打开引用。串口的创建、扩容和删除复用该栈；串口数据读写和挂载时日志重放仍同步。部分扇区先读后改写，整扇区直接写；写入只在最后一次 FLUSH 完成后返回成功。设备停止时确认复位后才释放 DMA，可重新初始化。

PCI 枚举先按厂商和设备 ID 绑定实例，驱动的启动回调才初始化并分配 DMA。VirtIO Block 和 VirtIO Entropy 共用一致性恒等 DMA 分配、同步屏障及 BSP 的 PCI 队列 IRQ 分发；启动探针检查中断完成、停止、重新启动和页数恢复。Entropy 尚未接入用户随机源；当前 IRQ 分发不支持任意设备或目标核。

异步传输将最多八个连续扇区合为一次请求；整块 EXT 日志映像不再逐扇区等待中断。EXT2/3/4 普通文件读先解析跨块区间，再在同一续体中批量提交最多两个请求；按各自票据领取数据，空洞补零，失败时收回同批票据且不推进文件偏移。路径查找、写入和日志事务请求仍按顺序执行；部分扇区写入只读改写受影响的扇区。`AXIOM:VFS:IRQ-READ-BATCH:PASS` 要求跨块用户读确实提交两个请求、分别由 IRQ 完成并校验读回内容。`AXIOM:BLOCK:IRQ-MULTISECTOR:PASS` 验证一次 IRQ 完成即可读取 4 KiB，且数据与同步路径一致，同时检查磁盘边界和接收缓冲容量。单请求仍有 5 秒超时；启动验收在收到成功的 I/O 完成后重置无进展计时，不再对整批事务共用固定的 30 秒总额度。

每个线程保存自己的磁盘请求，同核多个线程可同时阻塞在不同句柄上。BSP 串行处理这些 VFS 请求，完成操作后将对应线程送入目标 CPU 的完成队列。若块 IRQ 打断用户态，立即返回调度循环，不把设备完成记作定时器配额用尽；若 IRQ 到来时已在内核态，则无需再次抢占用户。启动探针让同核两个进程挂起、确认两者均由块 IRQ 完成恢复，再校验不同偏移的读回内容，要求出现 `AXIOM:VFS:IRQ-MULTIWAIT:PASS` 和 `AXIOM:VFS:IRQ-RESCHEDULE:PASS`。

## 串口持久化

编译相应架构后，使用 `python3 scripts/make-root.py --arch=x86_64 --kind=ext4 --output=/tmp/axiom-demo.ext4` 创建可销毁镜像，再执行 `python3 scripts/run-qemu.py --arch=x86_64 --cpus=1 --data-write-disk=/tmp/axiom-demo.ext4`。镜像测试同样支持 `ext2` 和 `ext3`。不要使用真实系统盘或重要数据卷。

- `save TEXT` / `show`：保存/读取 `/etc/user-note` 的固定 128 字节区域，保存时使用空格填充。
- `write PATH OFFSET TEXT`：以十进制字节偏移覆盖现有文件，单次最多 128 字节。例如 `write /etc/persist 1022 hello`。
- `read PATH OFFSET COUNT`：读取指定区间，单次最多 128 字节，以 `?` 显示非打印字节。例如 `read /etc/persist 1022 5`。
- `create PATH` / `grow PATH LENGTH` / `remove PATH`：在支持元数据写入的 EXT3/4 卷上创建空文件、扩容并补零、删除文件。例如先 `create /etc/demo`，再 `grow /etc/demo 8192` 和 `write /etc/demo 4094 hello`。
- `halt`：退出串口命令循环并停机。

`bash scripts/test-persistence.sh <arch>` 对每种 EXT 格式启动两次，验证用户跨块和整扇区写入经 IRQ 恢复、跨扇区串口写入、越过 EOF/只读文件拒绝、重启读回；再用 `debugfs` 比对写入与相邻未改动字节，并用 `e2fsck -fn` 检查可销毁镜像。不包含断电注入。

`sh scripts/test-ext-qemu.sh <arch>` 在 EXT3 和 EXT4 上分别验证 IRQ 驱动的创建、扩容和删除；四核启动要求 AP 的三种操作均能从 BSP 收到完成通知。测试用填满的线性目录验证新增目录块、重启读回及删除，并验证内核可以重放 `debugfs` 构造的内部日志。

`sh scripts/test-ext-crash-qemu.sh <arch>` 对单组和跨组 EXT3/4 事务注入目录主区回写错误，此时提交块已经 FLUSH。验证失败由写入 IRQ 报告、后续读写被拒绝，再强制终止 QEMU。跨组镜像填满第 0 组 inode，并在独立副本上用 `e2fsck` 重放，核对新文件 inode 不在目录组。去掉故障注入后启动原镜像，要求内核重放自己写出的日志、找回文件并能继续扩容和删除，最后运行 `e2fsck -fn`。这是虚拟机异常停止，不模拟设备写撕裂或真实断电。

`sh scripts/test-ext-transactions.sh` 使用真实单组及双组 EXT3/4 镜像和只在 FLUSH 后持久化的宿主设备模型，在创建、文件扩容、删除和目录扩容的每次事务或重放写入、FLUSH 前注入失败，验证重新挂载可见完整旧状态或完整新状态；再用 `e2fsck` 独立重放 AxiomOS 生成的日志并检查卷。双组镜像分别验收单组事务不修改其他组、跨组事务把 inode 和数据分配到目录所在组之外。EXT4 另验收环回绕、转义、同事务/后续事务撤销、撤销后重写，以及描述块、载荷和提交块校验损坏时拒绝挂载且不写盘。这不是实机掉电测试。

若宿主的临时目录或工作区写入慢，QEMU 内的块 FLUSH 可能超过设备超时阈值。可将 `TMPDIR` 和 `AXIOM_QEMU_OUTPUT_DIR` 指向有足够空间的本机快速文件系统（例如 Linux 的 `/dev/shm` 下的独立目录），再重跑可写镜像用例。

## 验证入口

`python3 scripts/make-fs-fixtures.py` 使用系统 mkfs 工具产生六种真实镜像；`scripts/test-storage.sh` 经 Alire/GPRbuild 编译并运行 Ada 测试。覆盖空文件、长文件名、普通与嵌套目录、NTFS 分配目录索引、400000 字节文件跨块/不同偏移、EOF、路径逃逸、VFS 权限、seek、挂载路径边界/嵌套/引用/卸载、越界和截断设备。测试使用与内核相同的 Ada 解析器。

`scripts/build.sh --arch=all` 构建每架构独立 EXT4 系统盘；`scripts/run-qemu.py --arch=<arch> --test` 检查从 UEFI 到磁盘根文件系统、用户态系统调用与隔离异常的日志。
并行验收同一架构时，须为每次运行选择独立的 `--output-dir` 和可写数据盘；持久化、事务和恢复脚本通过 `AXIOM_QEMU_OUTPUT_DIR` 指定输出目录。
可用 `AXIOM_QEMU_ARTIFACT_DIR` 指定某个架构的只读构建快照目录（含 `esp.img` 和 `root.ext4`），让测试不受并行重建影响，也可避免从慢盘逐块读取启动镜像。

镜像测试另覆盖 1 MiB 交替数据/空洞文件、EXT4 外部 extent 节点、FAT 簇链自循环、EXT4 超级块校验和损坏和 NTFS torn-sector 拒绝。FAT/NTFS 测试文件的零区域也要返回相同内容，但镜像工具不一定把这些零区域编码为稀疏分配。

## 挂载与句柄

一个 File_System 最多 8 个挂载，根为槽 1。附加卷只能挂到已存在目录；按规范化路径的最长完整分量前缀路由，`/mnt` 不覆盖 `/mntx`。挂载点拥有独立节点，卸载后恢复被覆盖目录。根不能卸载；子挂载或打开/复制句柄存在时返回 Busy。这里是单个全局有界挂载表，尚无每进程 mount namespace。64 节点缓存没有淘汰，耗尽返回 No_Space。

默认 EXT4 根的 `/tmp`、`/dev` 可挂可写 tmpfs。禁止在只读磁盘目录下隐式创建内存覆盖文件；须显式挂载 tmpfs。退出会关闭所有句柄、释放挂载引用。用户验收在 `/tmp` 写入并定位读取文件，故意保留一个打开句柄退出，随后内核卸载该 tmpfs 验证引用清理。
