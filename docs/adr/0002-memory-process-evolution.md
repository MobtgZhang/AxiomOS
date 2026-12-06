# ADR-0002：内存与进程管理向 Linux 量度演进（M1–M6）

状态：采用（M1–M5 本轮落地，M6 落地能力传递内核侧，服务化部分另行验收）。

本文记录历史里程碑；当前架构方向以 [ADR 0003](0003-multikernel-ownership.md) 为准。

## 背景

现有内存管理（位图 PMM、size-class 堆、裸映射表地址空间）与进程管理（静态
round-robin 运行队列、非阻塞作业收集）是可用骨架，但距离现代操作系统的机制
量度有明显差距。本轮参照三类来源设计演进路线，并保持 AxiomOS 的 multikernel
立场：

1. **Linux**：机制清单的对照系。6.2 起 per-VMA 锁、6.6 起 EEVDF 取代 CFS。
2. **GNU Hurd（Debian GNU/Hurd 为其发行版）**：ports 能力、translator、
   external pager 的可扩展思想；以及 Walfield/Brinkmann《A Critique of the
   GNU Hurd》（2007）的教训——资源核算缺失导致系统性 DoS，进程策略放用户态
   单服务器导致单点与跨服务器调度退化，Mach IPC 慢且缺阻塞语义。
3. **Barrelfish / The Multikernel（SOSP 2009）**：每核独占内核状态、跨核只走
   显式消息；按核划分的调度与资源协调协议。

## 设计立场

- **Multikernel 的解读**：不是现在就把内核做成分布式系统（ADR-007、设计报告
  §22.6 要求先测量），而是**状态划分方式**——每核独占自己的分配缓存、运行
  队列与等待队列；跨核借页、负载均衡、唤醒走显式消息协议；不共享可变内核
  数据结构。这与 Linux 的 per-CPU 化方向同构，不与"Linux 量度"冲突。
- **Hurd 的取舍**：执行平面（地址空间、线程、页表、记账）留在内核；命名与
  策略平面（能力传递、将来挂载 translator、external pager 协议）上移用户态。
  直接避开 Critique 指出的两条死路：无核算、策略服务器化。
- **Linux 机制的取舍**：吸收 buddy + per-CPU pageset、VMA/rmap、调度类 +
  EEVDF、资源域（cgroup 思想的最小闭环）；不引入 NUMA、THP、per-VMA 锁、
  namespaces 这类与四架构有界内核不匹配的机制。

## 分期与验收

每期一个有界、静态、无分配器的 Ada 策略包，宿主测试与内核自测覆盖同一语义，
内核自测在四架构 QEMU 上产出标记。

| 期 | 内容 | 包 | 宿主测试 | 内核标记 |
|---|---|---|---|---|
| M1 | 可中断等待/唤醒队列（代次令牌、FIFO、wake one/all、陈旧唤醒拒绝）；时间片与抢占决策入口 | `Scheduler.Waits` | `test_waits` | `AXIOM:WAITS:PASS` |
| M2 | VMA 层：区间表、匿名/文件映射、部分保护修改时的拆分、缺页分类 | `Memory.VMA` | `test_vma` | `AXIOM:VMA:PASS` |
| M3 | buddy 分配器：阶 0..N、迁移类型（可/不可迁移）、每 CPU 页缓存与借用阈值 | `Memory.Buddy` | `test_buddy` | `AXIOM:BUDDY:PASS` |
| M4 | EEVDF 公平调度类：虚拟时间、lag、虚拟截止时间、资格判定 | `Scheduler.EEVDF` | `test_eevdf` | `AXIOM:EEVDF:PASS` |
| M5 | 资源域：页/句柄/线程/CPU 份额记账与限额；作业录取/回收按域记账 | `Jobs.Domains` + `Jobs` 扩展 | `test_domains` | `AXIOM:RSRC:PASS` |
| M6 | 能力传递（句柄 move 语义，保留权利且源句柄失效）；translator/external pager 协议草案 | `IO.Handles` 扩展 | 内嵌于 `axiomos_tests` | 随 `AXIOM:IO:PASS` |

### M1 语义

等待通道是固定条目数组，睡眠者持有 `Token = Generation * 256 + Slot` 形式的
代次化句柄；唤醒移除条目并推进该槽代次，携带旧令牌的唤醒与查询按 Bad_Handle
拒绝。抢占决策：调度方以"时间片余额"为入口，`Waits` 只负责阻塞侧；真正由
计时器中断驱动的抢占在四架构陷入路径接入时另行验收（本 ADR 不虚报）。

### M2 语义

VMA 表为按基址有序的有界数组；映射携带权限、类别（Anonymous/File）、后备
节点与文件偏移。部分保护修改通过拆分实现（一段最多拆成三段），表满返回
No_Space。缺页分类：未映射返回 Not_Found，权限不足返回 Permission_Denied，
写 COW 区间报告 Copy_On_Write。文件后备只记录节点号与偏移，页缓存接入在
磁盘可写路径完成后进行。

### M3 语义

buddy 分配器管理一个对齐区域，阶 0..Max_Order；每阶每迁移类型一条空闲链。
分配按"够用的最小块"从高阶劈开；释放与伙伴合并（伙伴判定用块号异或）。
每 CPU 页缓存持有少量热页，耗尽时按块借用、归还超阈值批量回流，避免跨核
共享锁。可迁移块优先成组，降低不可迁移块的碎片化。

### M4 语义

实体携带权重 w 与虚拟运行时 v；每次运行以 1024/w 的速率推进 v（权重的唯一
来源，nice 换算另议）。资格判定：lag = 时钟 − v ≥ 0。虚拟截止时间为
d = v + ⌈slice · 1024 / w⌉；挑选资格实体中 (d, v) 最小者。权重大的实体截止
时间早、推进慢，公平性与延迟感知都由此推出；不引入 CFS 的补丁机制。

### M5 语义

资源域表固定 8 槽、代次化；域限额覆盖页、句柄、线程、CPU 权重份（基点）。
作业记录新增域字段：`Submit` 指定域（0 表示不入域）；`Admit` 在录取时对域
记账并预留，`Complete/Fail/Cancel` 归还；域限额不足返回 Out_Of_Memory，与
全局页预算独立。域 0 不记账，既有语义不变。

### M6 语义

`IO.Handles.Pass`：把句柄移动到新槽，权利不变、源句柄失效——对应 Hurd
"一次性发送权"的 move 语义，复制路径继续只允许权利收缩。VFS 挂载点将来
指向用户态服务、内存对象 external pager 注册协议，按本 ADR 草案另行立项。

## 本轮明确不做

- 计时器中断驱动的真抢占、跨核 TLB shootdown（M1 只提供阻塞侧与决策入口）。
- 页缓存、写回、swap（依赖磁盘可写路径）。
- rmap 完整反向映射（M2 只记录 VMA，反向索引随页缓存立项）。
- 把 buddy 替换为默认 PMM：先在自测与宿主测试中验证，替换点单独立项，
  避免未验证就替换已验收的分配路径。
- namespaces、cgroup 层级、NUMA。

## 参考

- Baumann 等，The Multikernel: A New OS Architecture for Scalable Multicore
  Systems, SOSP 2009（Barrelfish）。
- GNU，Towards a New Strategy of OS Design（ports、translator、proc server）。
- Walfield & Brinkmann，A Critique of the GNU Hurd Multi-Server Operating
  System, 2007（资源核算、调度与安全教训）。
- kernel.org 文档：EEVDF Scheduler（6.6 起）、per-VMA locking（6.2 起）。
- Fuchsia Zircon（job/process/thread 层级 + 能力）、seL4（能力模型 + 形式化
  验证），作为 M5/M6 的横向参照。
