# 作业管理

`AxiomOS.Jobs` 提供静态、有界的作业表。每个作业包含待执行程序及启动资源估计；每个常驻 CPU 拥有自己的管理器，启动自测另用独立表。常驻 `spawn` 在内核中驱动作业的录取、绑定和回收，用户仍使用原有的 PID 及 `spawn`/`wait` ABI。拥有者协议见 [ADR 0003](adr/0003-multikernel-ownership.md)。

## 模型

- **作业槽**：每管理器有 `Max_Jobs = 8` 个静态槽位。每槽携带状态机 `Empty → Held → Admitted → Running → Done`、代次（Generation）、优先级、类别（System/Interactive/Batch）、用户编号、页估计值、程序路径（≤127 字符）、工作进程 PID、退出码与启动失败标志。
- **代次**：`Job_Id = 0` 表示无作业；槽位复用时代次递增，携带旧编号的 Wait/Cancel 调用按失效句柄拒绝，不会命中新作业。
- **页预算**：`Set_Page_Limit` 配置所属管理器的预算（0 表示不限制）。Admit 预留估计页数，完成/失败/取消时归还；`Reserved_Pages` 查询当前预留量。

## 生命周期

常驻作业先比较各拥有核的负载，再比较可用页数；两者相同时，优先选择靠近请求执行核的固件亲和域。每个候选核最多尝试一次。作业拥有核与执行核可以不同，线程迁移不改变前者。

1. **Submit**：把程序放入后备队列（Held）。队列满返回 Busy 类错误。
2. **Admit**：在 Held 作业中按"优先级最高、同级 FIFO"选择一个；预算不为 0 时，若该作业超过剩余预算则跳过（全部超预算返回 Out_Of_Memory，队列空返回 Not_Found）。返回程序路径与页估计值，状态转为 Admitted 并预留页数。
3. **Bind**：装载器把已录取作业绑定到一个进程 PID；绑定后状态为 Running。只接受 Admitted 状态与有效 PID。
4. **Complete / Fail**：进程正常退出以退出码 Complete（Done）；进程启动失败经 Fail 标记为 `Failed_To_Start`，Wait 时返回退出码 127。
5. **Wait**：收集 Done 作业的退出码并释放槽位，供下一代作业使用。
6. **Cancel**：可取消 Held 作业，或取消尚未绑定进程的 Admitted 作业并退还预算；Running 作业由进程退出路径结束。

## 验收

内核自测（`AXIOM:JOBS:PASS`，四架构 QEMU）与宿主测试覆盖同一语义：

- 优先级与同级 FIFO 录取顺序；页预算下的录取/拒绝（全超预算返回 Out_Of_Memory）。
- Bind 的忙冲突（同一槽重复绑定）与坏句柄（旧代次）拒绝。
- Complete 记录退出码 42；Fail 对应退出码 127；Cancel 只对 Held 生效。
- Wait 回收槽位后代次变化，旧句柄失效；Count 按状态统计正确。

宿主测试覆盖拥有核选择、候选耗尽和预算溢出。`AXIOM:JOBS:OWNER-ADMISSION:PASS` 验证常驻作业启动、由拥有核拒绝无效 ELF，以及作业槽和启动预算全部归还。用户探针还检查可执行文件不存在时返回 `Not_Found`。内部 `Jobs.Wait` 不阻塞，但用户进程的 `wait` 系统调用可以阻塞；启动预算不限制运行中的内存用量。
