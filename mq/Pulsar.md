# Pulsar 深度解析：存算分离的消息平台（附与 Kafka / RocketMQ / RabbitMQ 的全面对比）

> **本文的口径**：以 **Pulsar 5.0 LTS**（2026-10-05 发布，当前 5.0.1）为主线，兼顾 4.0 LTS（2024-10）与 4.2 特性线（2026-03）。
>
> **本文的源码**：`D:\code\3rd\pulsar`，Apache Pulsar **5.0.1 官方源码包**（`apache-pulsar-5.0.1-src.tar.gz`，downloads.apache.org，2026-10-22 打包；非 git 快照，无 commit 号）。文中【源码证据】的文件路径与行号均为对该快照实际读取所得，行号只对该版本精确；读者按类名定位即可。
>
> **阅读约定**：每章"先白话、后机制"——先用人话讲清"这是什么、为什么需要它"，再给【源码证据】（`模块/src/main/.../类名` + 行号）。机制分析集中在第二、三章；四~八章偏架构与选型，只在关键结论处给证据。与同目录三份源码级深读（`Kafka.md`/`RocketMQ.md`/`RabbitMQ.md`）与《MQ选型对比.md》互补，引用处标为"见《Kafka.md》x.x"。
>
> **一句话前提**：Pulsar 是四方里唯一"天生分三层"的系统。它的绝大多数优点（弹性、故障切换、无限分区、多租户）和绝大多数缺点（组件多、运维重、写放大、峰值吞吐不及 Kafka）都从这一件事推出来。

## 如何读这份文档

三条路径，按角色选：

- **只想要结论（15 分钟）**：读第一章 1.1 的三句话定位、第七章 7.1 的概念映射总表和 7.3 的性能量级、第八章 8.2 的决策树与 8.4 的结论衔接。
- **要理解 Pulsar 本身（2 小时）**：顺序读第二、三章（存储与消费模型是全部机制的地基），再读第五章（平台能力）与第六章（代价）。
- **要做选型（1 小时）**：读第四章能力矩阵（重点 4.2 六件套）、第六章优缺点、第七章总对比、第八章选型建议。

阅读约定：每章"先白话、后机制"，章末有"本章小结"。文中【源码证据】给出类名/行号，行号只对 5.0.1 快照精确。文中【机制说明】给出类名/模块名作为定位线索。

---

# 一、总览：Pulsar 的定位、设计哲学与整体架构

## 1.1 一句话定位

**Pulsar 是一个把"服务"与"存储"彻底拆开的消息平台：broker 层不存数据、随时可以搬家；BookKeeper 把 topic 切成一段段 ledger，横向摊在 bookie 集群上。**

在四方里给它一个坐标：

| | 一句话定位 | 它首先是一个什么 | 消息在它眼里是什么 |
|---|---|---|---|
| **Kafka** | 分布式、分区、多副本的**提交日志** | 存储系统 | 一条历史记录，按 offset 编号，可反复读 |
| **RocketMQ** | 单 CommitLog 顺序写为内核、NameServer 管路由的消息中间件 | 消息队列 | 一条待办 + 历史，消费成功不删除，按时间过期 |
| **RabbitMQ** | 智能 broker + 每队列一个 Erlang 进程的通用投递系统 | 投递系统 | 一条待办清单上的事项，签收即消失 |
| **Pulsar** | **无状态服务层（broker）+ 分段化日志存储层（BookKeeper）** 的分层消息平台 | **带队列语义的日志平台** | 一条写进分布式账本的记录，每个订阅者拿一根"游标"独立移动 |

这个定位解释了它最反直觉的一点：**Pulsar 的消息既是"账本"（可重放、可长保留）又是"待办"（有 per-key 顺序、有重投、有死信）**——因为存储模型是账本（ledger），消费模型是游标（cursor），两者天然解耦。Kafka 只做了前一半，RabbitMQ 只做了后一半。

## 1.2 设计哲学：读本文前先记住六句话

1. **存算分离是第一原则，不是优化手段**。broker 不持有任何消息数据，topic 的"归属"只是元数据里的一条记录。broker 挂了，新 broker 接手时**一个字节都不用搬**——这是 Kafka"分区迁移要拷数据"、RocketMQ"主从切换要追日志"都不具备的性质。
2. **日志不是文件，是 ledger 序列**。Kafka 的分区是"一个目录下的段文件序列"；Pulsar 的 topic 是"一段段 ledger 的有序序列"，每段 ledger 由 3~N 个 bookie 共同持有。**段与段之间的边界，就是水平扩展与故障恢复的缝隙**——写入永远追加到"当前 ledger"，写满就切换新 ledger，旧 ledger 永远不变。
3. **多数派写换不丢与弹性**。写入要经过 ensemble（E 个 bookie）→ 写 quorum（Qw 个）→ 确认 quorum（Qa 个）才返回成功。它不像 Kafka 那样先写 leader 再等 follower 追（ISR 模型），而是**一次写入直接扇出到多个 bookie**。没有 leader 分区，也就没有 ISR 追赶、没有副本再平衡。
4. **多租户是一等公民**。`tenant/namespace/topic` 三层结构写在对象模型里，配额、隔离、TTL、地理复制都按 namespace 配置。Kafka 要靠命名约定 + 外部工具拼凑的多租户能力，Pulsar 是内建的。
5. **订阅模式即语义**。Exclusive / Failover / Shared / Key_Shared 四种订阅模式，把"这是流还是队列"从架构选择降级为**配置选择**——同一个 topic，A 团队用 Failover 做流处理，B 团队用 Shared 做工作队列，互不干扰。
6. **一切皆可分层与插拔**。冷数据分层到对象存储（offload）、轻量计算内嵌（Functions）、其他协议当插件挂进来（KoP/AoP/MoP 协议 handler）。代价是概念多、组件多——**Pulsar 的复杂度不是偶然的，是这套设计哲学的账单**。

## 1.3 组件分层全景

```
┌─────────────────────────────────────────────────────────────────┐
│ 客户端层                                                          │
│   Java/Go/Python/C++/Node 客户端（5.0 新增 pulsar-client-v5）     │
│   WebSocket API · REST API · 协议适配（KoP/AoP/MoP）              │
└──────────────┬──────────────────────────────────────────────────┘
               │
┌──────────────▼──────────────────────────────────────────────────┐
│ 接入层    Pulsar Proxy（无状态：路由 lookup、TLS 终结、限流）       │
└──────────────┬──────────────────────────────────────────────────┘
               │
┌──────────────▼──────────────────────────────────────────────────┐
│ 服务层    Broker（无状态，可弹性扩缩）                              │
│   · ManagedLedger：把 topic 实现为 ledger 序列                     │
│   · ManagedCursor：把订阅实现为 cursor ledger                      │
│   · 订阅分发器（四种模式）· 延迟 tracker · 事务协调 · Schema 注册   │
│   · 负载管理：namespace bundle 的分配/分裂/卸载                     │
│   · Functions/IO 运行时（连接器仓库 5.0 起独立，PIP-465）           │
└───────┬──────────────────────────────┬──────────────────────────┘
        │ 元数据                        │ 数据
┌───────▼───────────────┐   ┌──────────▼─────────────────────────┐
│ 元数据层               │   │ 存储层  BookKeeper（bookie 集群）     │
│  ZooKeeper（历史默认） │   │  · journal：WAL，顺序 fsync          │
│  Oxia（5.0 起推荐，    │   │  · entry log：多 ledger 混写的大文件  │
│   PIP-454/469 支持在  │   │  · compaction：碎片回收              │
│   线迁移，etcd 移除）  │   │  · ledger 元数据存元数据层            │
└───────────────────────┘   └──────────┬─────────────────────────┘
                                       │ 冷数据
                             ┌─────────▼──────────────┐
                             │ 分层存储 offloader       │
                             │  S3 / GCS / Azure / HDFS │
                             └────────────────────────┘
```

组件职责一览：

| 组件 | 职责 | 是否有状态 | 故障后果 |
|---|---|---|---|
| Client / Proxy | 协议、连接、路由 | 无 | 无影响（重连即可） |
| **Broker** | 服务与分发：ledger 编排、游标、订阅、事务、Schema | **逻辑无状态**（内存态会在接管后重建） | 其上的 bundle 被负载管理器转移到其他 broker，**秒级、无数据拷贝** |
| **BookKeeper / bookie** | 存储：journal + entry log + compaction | **有状态**（数据在这里） | 单 bookie 挂：靠 E/Qw/Qa 冗余继续读写；触发 ledger 恢复（recovery） |
| ZooKeeper / **Oxia** | 元数据：集群配置、ledger 元数据、bundle 分配 | 有（强一致） | 多数派存活即服务；这是 Pulsar 的"CP 心脏" |
| Offloader | 冷数据下沉对象存储 | 无 | 只影响冷读 |
| Function Worker | 内嵌轻量计算 | 无 | function 停，消息照常堆积 |

**读这张表的动线**：数据只落在 bookie；broker 是"会说话的调度员"；元数据层是"唯一的账房先生"。谁有状态、谁没状态，一眼就能推出后面所有的运维结论。

## 1.4 关键问题映射

| 你可能的问题 | 答案在 |
|---|---|
| Pulsar 为什么没有 Kafka 的"分区数诅咒"？ | 2.6 |
| broker 无状态为什么成立？接管时到底发生了什么？ | 2.1 |
| 一条消息写进去，几次 fsync、几份拷贝？写放大有多大？ | 2.2 |
| 订阅位点（游标）存在哪？Shared 模式怎么单条 ack？ | 2.3、3.3 |
| 四种订阅模式怎么选？Key_Shared 怎么做到"不建分区也有序"？ | 3.1 |
| Pulsar 的事务和 Kafka/RocketMQ 的事务是一回事吗？ | 5.4 |
| 延迟消息、死信、重试到底在 broker 还是在客户端？ | 4.2 |
| 该不该上 Pulsar？ | 第八章 |

## 1.5 版本演进：2.x → 5.0 的六个台阶

| 版本 | 时间 | 关键变化 |
|---|---|---|
| 1.x / 早期 2.x | 2016~2018 | Yahoo 内部孵化 → 进入 Apache；确立 broker + BookKeeper + ZooKeeper 三层 |
| 2.4~2.8 | 2019~2021 | Key_Shared 订阅（2.4）、事务（PIP-31，2.7 GA）、replicated subscriptions（PIP-37） |
| 3.0 LTS | 2023-05 | Java 17 基线；配置存储与本地元数据存储分离；Oxia 开始引入（3.3 实验性） |
| 4.0 LTS | 2024-10 | Java 21 基线；速率限制重写为令牌桶（PIP-322）；compaction 语义收紧（PIP-318） |
| 4.2 | 2026-03 | 原生 OpenTelemetry 链路追踪（PIP-446）；元数据存储迁移框架（PIP-454）；细粒度投递延迟策略（PIP-437） |
| **5.0 LTS** | **2026-10-05** | **Scalable Topics**（topic:// 方案，运行时自动拆分/合并热 key 段，取消"分区数"这个选择，PIP-460/466/468/473/475/483）；**V5 Java 客户端**（Stream/Queue/Checkpoint 三种消费者重设计）；**Oxia 成为新集群推荐元数据存储**，支持从 ZooKeeper 在线迁移（PIP-454/469），etcd 后端移除；结构化日志、jakarta 迁移、Maven→Gradle、连接器仓库独立 |

三个演进信号值得记住：

1. **去 ZooKeeper 是官方明确的方向**——5.0 已把 Oxia 列为新集群推荐项并支持在线迁移。这与 Kafka 3.x 去 ZK（KRaft）、RabbitMQ 去 Mnesia（Khepri）是同一时代命题。
2. **Scalable Topics 直击 Kafka 最大的痛点**：分区数要么提前规划、要么迁移拷数据。Pulsar 5.0 把"分区"变成了"运行时按负载自动拆合的 key 段"，还保住了 per-key 顺序——这是四方里独有的能力。
3. **V5 客户端的三个消费者（Stream / Queue / Checkpoint）**，等于官方承认了 Pulsar 同时承担"流"与"队列"两种角色，并把语义做成显式选择。

## 1.6 全文章节地图

```
第一章 总览          —— 存算分离的分层消息平台（你在这里）
第二章 架构与存储    —— 三层结构、ledger 写入、cursor、四方存储对照
第三章 消费模型      —— 四种订阅模式、ack 语义、DLQ/RLQ
第四章 能力矩阵      —— 14 项能力四方对照 + 总线六件套
第五章 平台能力      —— 多租户、分层存储、地理复制、事务、Schema、生态
第六章 优缺点        —— 每个优缺点的结构性来源
第七章 四方全面对比  —— 概念映射、一致性、性能成本、运维
第八章 选型          —— Pulsar 的目标函数、决策树、与既有结论的衔接
附录 A 关键配置      —— Pulsar 侧可靠性/延迟相关参数
附录 B 术语映射      —— Pulsar 概念 ↔ 三系统概念
```

## 本章小结

1. **Pulsar = 无状态 broker + 有状态 BookKeeper + 强一致元数据层**。数据在 bookie，服务在 broker，账本在元数据层。
2. 消息模型同时是"账本"（可重放）与"待办"（有游标、重投、死信），这是它与 Kafka/RabbitMQ 最本质的定位差异。
3. 六条设计哲学中，"存算分离"与"多数派写"是根，其余四条（多租户、订阅模式、分层插拔）都是枝叶。
4. 5.0 LTS 的三件事（Scalable Topics、V5 客户端、Oxia 推荐）分别在回答：分区数难题、流/队列双重身份、去 ZooKeeper。

---

# 二、架构与存储：三层结构与 ledger 分段

## 2.1 为什么 broker 可以无状态

【机制说明】Pulsar 里每个 topic（或分区分组，即 namespace bundle）由**恰好一个 broker 负责**（服务该 bundle），这一点和 Kafka 的"每分区一个 leader"形似。但关键差异是：

【源码证据】bundle 的解析与归属：`pulsar-broker/src/main/java/org/apache/pulsar/broker/namespace/NamespaceService.java:282`（`getBundleAsync(TopicName topic)`，把 topic 解析为所属 bundle）、`:317`（`getFullBundle`）、`OwnershipCache.java`（broker 对 bundle 的所有权缓存，含孤儿 ownedResource 检查）。负载均衡：`loadbalance/LoadManager.java` 与 `loadbalance/impl/ModularLoadManagerImpl.java`（bundle 分配决策）、`admin/impl/NamespacesBase.java` 中的 `unloadBundle`（管理 API 触发 bundle 卸载转移）。

- Kafka 的分区 leader **持有数据文件**，故障切换时新 leader 必须从 ISR 副本那里补齐日志（追赶窗口），leader 迁移（扩容/再平衡）要拷数据。
- Pulsar 的 broker **不持有数据**，topic = 元数据里的 ledger 序列。broker 挂掉后，负载管理器把 bundle 交给另一个 broker，新 broker 读元数据拿到"当前 ledger 及其最后写入点"，**开一个新 ledger 继续写**，读请求直接打给 bookie。全程没有数据搬运。

所以 Pulsar 的高可用是"**接管**"语义，Kafka 是"**选举 + 追赶**"语义。推论有三：

1. broker 扩缩容 = bundle 重新分配，分钟级甚至秒级，不搬数据；Kafka 扩容要规划分区再平衡（带宽、时长、in-sync 风险）。
2. broker 之间没有副本同步流量——副本冗余发生在写入时（扇出给多个 bookie），而不是事后追赶。
3. broker 数量与数据量解耦：小数据大并发可以多 broker，大数据小并发可以少 broker 多 bookie，**服务与存储独立规划容量**。

## 2.2 Ledger 与写入路径：一条消息的物理旅程

【机制说明】写入路径（ManagedLedger → BookKeeper）：

```
① producer → broker：消息进入 ManagedLedger
② ManagedLedger 把 entry 追加到"当前 ledger"（ledger 写满或触发条件则切换新 ledger）
③ BookKeeper 客户端按 ensemble 选择 E 个 bookie，把 entry 并行写入：
     · 每个 bookie 先写 journal（WAL，fsync 落盘，防崩溃）
     · 再写 entry log（多 ledger 混写的大文件，批量落盘）
④ Qa 个 bookie 确认后（ack quorum），写入返回成功
⑤ 定期：entry log compaction 回收被删除/过期 entry 的空间
```

三个参数决定可靠性与延迟（5.0.1 默认值见 `conf/broker.conf:1419/1422/1425`：`managedLedgerDefaultEnsembleSize=2`、`managedLedgerDefaultWriteQuorum=2`、`managedLedgerDefaultAckQuorum=2`，**注意默认值只有 2 副本、且 ack quorum=2**，生产普遍显式配置 3/3/2）：

【源码证据】ledger 滚动：`managed-ledger/src/main/java/org/apache/bookkeeper/mledger/impl/ManagedLedgerImpl.java:2390`（`rollCurrentLedgerIfFull()`，当前 ledger 写满/超时后滚动新 ledger）、`:548/:736/:1987`（三处 `currentLedger = lh` 的 ledger 创建/切换赋值点：初始创建、写满滚动、故障恢复后重建）。

| 参数 | 含义 | 权衡 |
|---|---|---|
| Ensemble（E） | ledger 横跨几个 bookie | 越大读越分散、容量越摊得开 |
| Write Quorum（Qw） | 写几个 bookie | 越大冗余越多、写延迟越高 |
| Ack Quorum（Qa） | 几个 bookie 确认才算成功 | **延迟的决定项**：Qa=2/3 要等 2 个 fsync；Qa=1 近似 Kafka acks=1 |

与 Kafka 的 ISR 模型逐点对比：

| | Kafka（ISR） | Pulsar（Quorum） |
|---|---|---|
| 写入拓扑 | leader 收写 → follower 异步拉 | broker 一次扇出写 E 个 bookie |
| 成功条件 | leader + ISR 中足够副本拉走 | Qa 个 bookie journal fsync 确认 |
| 副本落后 | 存在（ISR 收缩/扩张） | 不存在"落后副本"概念 |
| 不丢的保证 | acks=all + min.insync.replicas | Qa ≥ 2（配合 E=3） |
| 延迟特征 | 依赖页缓存 ack，fsync 不在关键路径 | **fsync 在关键路径上**（journal），P99 更高 |
| 故障切换 | 选主 + ISR 追赶 | 换 owner broker + ledger recovery，无数据移动 |

**写放大的估算**：Qw=3 时，一条 entry 在 3 个 bookie 各写 journal + entry log，加上 ledger 元数据变更与 compaction 重写，相对 Kafka 单副本顺序写大约是 **3~5 倍写放大**（副本 3 倍 + journal/compaction 开销）。这是 Pulsar 单位存储成本高于 Kafka 的结构性原因。

**读路径**：消费时按 entryId 从 bookie 读 entry log（多 ledger 混写，同一 ledger 的 entry 物理上可能交错分散）——这和 RocketMQ"先读 ConsumeQueue 再跳 CommitLog"的读放大类似。broker 用读缓存/read-ahead 缓解；这也是**为什么 Pulsar 的峰值吞吐通常低于 Kafka**（Kafka 是纯顺序读 + 零拷贝）。

## 2.3 Cursor：订阅位点的实现

【机制说明】每个订阅是一个 **ManagedCursor**：游标位置与 ack 状态持久化为 **BK 里一个专用的 cursor ledger**。这是"消费模型是待办、存储模型是账本"的物理实现：

【源码证据】`managed-ledger/src/main/java/org/apache/bookkeeper/mledger/impl/ManagedCursorImpl.java:124`（`class ManagedCursorImpl implements ManagedCursor`）、`:146`（`markDeletePosition`——游标的"已确认推进到哪"）、`:192`（`cursorLedger`——游标状态自己也存一条 BK ledger）、`:201`（`cursorLedgerStat` 元数据）、`:885-890`（`markDelete` 写入 MarkDeleteEntry）。逐条 ack 的中间状态由 `individuallyDeletedMessages` 维护并定期合并进 markDeletePosition。

- 游标 = "账本读到哪 + 哪些已被签收"。
- Exclusive/Failover/Key_Shared 模式支持**累积 ack**（cummulative ack，一次标记到某 entryId 为止全部完成）；Shared 模式**逐条 ack**（单项标记，占用 bitmap），broker 定期把单项 ack 合并进游标。
- cursor ledger 让"订阅状态"也享受 BookKeeper 的复制与持久性——**订阅不是客户端内存里的 offset，是服务端持久化对象**。这与 Kafka（位点存 `__consumer_offsets` 日志）实现路径不同但目的一致；与 RabbitMQ（ack 状态即队列删除动作）有本质区别。

## 2.4 四方存储布局对照

```
Kafka：分区 = 目录 + 段文件序列（数据与"谁服务"绑定）
  orders-0/0000...0000.log(.index/.timeindex)

RocketMQ：全局一条 CommitLog + 每队列定长索引
  commitlog/... + consumequeue/orders/0/...

RabbitMQ：每队列一套段文件（classic）或一组 Raft 日志（quorum）

Pulsar：topic = ledger 序列，每段 ledger 横跨 E 个 bookie
  ledger-5271 → {bookie-1, bookie-2, bookie-3}（journal + entry log）
  ledger-5272 → {bookie-2, bookie-4, bookie-3}
  （ledger 边界 = 扩展缝隙：写满切换，旧段不可变）
```

性能曲线对照（沿用《MQ选型对比.md》2.2 的口径，加 Pulsar 列）：

| | 写放大 | 读放大 | 多 topic/分区时的退化 | 典型瓶颈 |
|---|---|---|---|---|
| Kafka | 低 | 低（顺序读+零拷贝） | **明显**：分区数=文件句柄数=元数据量 | 分区数、页缓存 |
| RocketMQ | 低（混写一条日志） | 中（两次定位） | 很小 | 磁盘 IOPS |
| RabbitMQ | 中 | 中 | 取决于队列类型 | 单队列串行度、内存 |
| **Pulsar** | **高（Qw 倍 + journal/compaction）** | **中（entry log 交错读）** | **很小**：分区只是元数据记录，不占文件句柄 | fsync 延迟（Qa）、bookie 磁盘、元数据层 |

最有实用价值的结论换成了 Pulsar 版：**"几千个 topic、每个流量都不大"这种场景，Kafka 最差、RocketMQ 最稳、Pulsar 也稳但单位成本更高**。Pulsar 解决了 Kafka 的分区数问题，却没有解决 RocketMQ 的读放大问题——它只是把问题从"服务层"挪到了"存储层"。

## 2.5 复制与故障切换：四条高可用路径

| | 复制单位 | 确认条件 | 故障切换 | 数据丢失风险 |
|---|---|---|---|---|
| Kafka | 分区（leader+follower） | acks=all + min.insync.replicas | ISR 选主，秒级，可能追赶 | unclean election=false 时宁可不可用 |
| RocketMQ | Broker 主从 / Raft 组 | 同步复制或多数派 confirmOffset | 传统主从需人工/DLedger/Controller | 异步复制+主宕机丢最后一批 |
| RabbitMQ | 队列（quorum Raft / stream） | 多数派 commit | Raft 自动选主 | 多数派在线即不丢；classic 单点 |
| **Pulsar** | **ledger（E/Qw/Qa）** | **Qa 个 bookie fsync 确认** | **broker 接管（无数据移动）+ bookie 故障触发 ledger recovery** | **Qa=2/3 且单 bookie 挂：不丢**；Qa=1 时等同无冗余 |

Pulsar 高可用的两个独特点：

1. **故障切换分两层**：broker 挂了是"换调度员"（快，无数据）；bookie 挂了才需要"ledger recovery"（把数据补到剩余 bookie，由新的"当前 ledger"机制保证新旧不混）。分层的好处是常见故障（broker 发布、滚动升级）完全不触碰数据层。
2. **没有"副本追赶"这个状态**。ISR 模型里集群有一种中间态（副本落后、ISR 收缩），Pulsar 的写入即冗余，不存在这个态——少了一个监控指标，也少了一类事故。

## 2.6 分区的"成本悖论"与 Scalable Topics

分区在四方里承担双重角色：**并行单位** 与 **存储/元数据成本单位**，两者的耦合程度就是各自架构的痛点：

| | 并行单位 | 存储成本单位 | 耦合后果 |
|---|---|---|---|
| Kafka | 分区 | 分区（一组文件+句柄） | **完全耦合**：想加并发就得加分区，分区多了元数据、句柄、再平衡全遭殃 |
| RocketMQ | 队列 | 全局 CommitLog（共享） | 部分解耦：队列便宜，但单队列有序约束并行度 |
| RabbitMQ | 队列+消费者 | 每队列一套文件/进程/Raft | 解耦：队列便宜，但单队列吞吐低 |
| **Pulsar** | 分区（消费者数可超分区数，Shared 模式） | **ledger（自动滚动）** | **解耦**：分区是元数据记录，ledger 自动分段 |

Pulsar 4.x 里"分区"已经便宜到几乎可以忽略（加分区 = 改元数据），但仍要人工选分区数、扩分区仍有 key→分区映射漂移问题（历史顺序断裂）。**5.0 的 Scalable Topics 把最后一步也消掉了**：

- 新的 `topic://` 方案：topic 没有"分区数"这个属性，broker 按**实际负载把 key 空间拆成段**，热点段在线分裂、冷段合并，不停机、不破坏 per-key 顺序。

【源码证据】`pulsar-broker/src/main/java/org/apache/pulsar/broker/service/scalable/`（5.0 新增包：`AutoScaleConfig`/`AutoScalePolicyEvaluator`/`AutoScaleDecision`——负载评估与拆合决策，`EntryBucketSplits`/`ConsumerSession`——entry 桶拆分与消费会话）；管理面 `admin/v2/ScalableTopics.java` 与 `admin/v2/Segments.java`（段的查询/管理 API）。
- 对用户的心智变化：从"我要建 32 个分区"变成"我只要一个 topic，系统自己看着办"。这与 RocketMQ"队列便宜"殊途同归，但保留了 Kafka 式 key 分区的顺序语义。

## 本章小结

1. **broker 无状态的物理基础**：topic 只是元数据里的 ledger 序列，接管 = 读元数据 + 开新 ledger，无数据搬运。这是 Pulsar 一切弹性优势的根源。
2. **写入是多数派扇出**：fsync 在关键路径上（journal），延迟下界高于 Kafka；写放大 3~5 倍，读有交错放大——**存储层的账单，付的是服务层的自由**。
3. **订阅是持久化的游标**（cursor ledger），不是客户端内存里的 offset；Shared 模式支持逐条 ack。
4. **分区成本悖论被解开**：并行单位（分区/消费者）与存储成本单位（ledger）解耦；5.0 Scalable Topics 连"选分区数"这个动作都取消了。
5. 高可用是两层接力：broker 故障 = 接管（快），bookie 故障 = ledger recovery（真正的数据层动作）。

---

# 三、消费模型：四种订阅模式与消息确认

## 3.1 四种订阅模式：把"流还是队列"做成配置

一个 topic 可以挂任意多个**订阅**（subscription），订阅之间互不影响（各自独立的游标与堆积）；一个订阅内部的多个消费者按模式分发：

【源码证据】四种模式对应 `pulsar-broker/src/main/java/org/apache/pulsar/broker/service/persistent/` 下的三类分发器：`PersistentDispatcherSingleActiveConsumer.java`（Exclusive/Failover——单活跃消费者 + 备份）、`PersistentDispatcherMultipleConsumers.java`（Shared——轮转分发）、`PersistentStickyKeyDispatcherMultipleConsumers.java`（Key_Shared，`:67` 类声明，`:74` 持有 `StickyKeyConsumerSelector selector`）。Key 的哈希与段分配：`service/StickyKeyConsumerSelector.java:73-98`（`select(makeStickyKeyHash(stickyKey))`，Murmur3 32 位哈希）、三个实现 `HashRangeAutoSplitStickyKeyConsumerSelector` / `ConsistentHashingStickyKeyConsumerSelector` / `HashRangeExclusiveStickyKeyConsumerSelector`（对应 `KeySharedMode` 的 AUTO_SPLIT / AUTO_SPLIT_CONSISTENT_HASH / STICKY）。

| 模式 | 分发语义 | 顺序保证 | 消费者数量 | 典型用途 |
|---|---|---|---|---|
| **Exclusive** | 独占 | 全序 | 1 | 一条流水线一个读者 |
| **Failover** | 主备 | 全序 | 多个（按优先级选主） | 高可用的全序消费、流处理 |
| **Shared** | 轮转分发 | **无序** | 任意多个 | 工作队列、高并发无序处理 |
| **Key_Shared** | 按 key 哈希段分发 | **单 key 有序** | 任意多个 | **按业务实体有序，且不建分区** |

对照三方：

- 对 **Kafka**：订阅 ≈ consumer group。但 Kafka 的并行度被分区数封顶（消费者数 > 分区数就是闲置），Shared/Key_Shared 没有这个上限；代价是 Shared 模式无法全序。
- 对 **RocketMQ**：Exclusive/Failover ≈ 集群消费里的"顺序消费"，Shared ≈ 并发消费，Key_Shared ≈ "按业务 key 选队列"的手工方案——Pulsar 把这套手工规则内建了，**不需要为了顺序而规划队列数**。
- 对 **RabbitMQ**：Shared ≈ 工作队列（多消费者抢一个队列）；Exclusive ≈ 单消费者队列。RabbitMQ 的推模型 + credit 依然在"低延迟投递"上领先，但它是 per-queue 的语义，没有"多订阅共享同一份数据"的自由。

Key_Shared 是 Pulsar 最有辨识度的能力：**Kafka 要 per-key 顺序就必须先决定分区数（key→分区哈希），Pulsar 在任意 topic 上直接给 per-key 顺序**（hash range 分配 + dispatcher 保序），且 5.0 Scalable Topics 在运行时拆合并段也维持这个性质。这是"存储段与消费顺序解耦"的直接红利。

## 3.2 与三系统的消费模型对照（拉/长轮询/推）

| | Kafka | RocketMQ | RabbitMQ | Pulsar |
|---|---|---|---|---|
| 投递方式 | 纯拉 | 长轮询（伪 push） | broker 推 + credit | **broker 推（可配流控）** |
| 没数据时 | poll 等待（fetch.max.wait.ms） | 长轮询挂起 | 消费者注册后即等推 | 长轮询（`receive(timeout)` / 消息监听器） |
| 背压 | 客户端控制节奏 | 客户端控制 + broker 流控 | credit 耗尽自动停 | **per-consumer 接收队列 + permit（unacked 消息数上限）** |
| 消费并行度上限 | 分区数 | 队列数（顺序）| 无（队列+消费者） | 无（Shared/Key_Shared） |
| 重投机制 | 无（提交前崩溃会重读） | broker 重投 + 重试队列 | nack+requeue（无退避） | **nack + redelivery delay（可配退避策略，4.2 PIP-437 细化）+ ack 超时重投** |

Pulsar 的背压是"**permit（未确认消息数上限）**"：客户端告诉 broker"最多给我 N 条未 ack 的消息"，broker 超限就停发——语义上与 RabbitMQ 的 credit（prefetch）同源，比 Kafka 的"自己 poll 快点"更显式。

## 3.3 ack 的含义：四方第四次"同名不同义"

沿用《MQ选型对比.md》1.4 的方法，把 ack 放进四方对照：

| 阶段 | Kafka | RocketMQ | RabbitMQ | Pulsar |
|---|---|---|---|---|
| 生产者"成功" | acks 等级达成 | SendStatus OK（+刷盘/复制配置） | publisher confirm | **Qa 个 bookie 确认**（send callback） |
| 消费完成标志 | 提交 offset | 返回 CONSUME_SUCCESS | basic.ack | **ack（游标推进/单项标记）** |
| 完成后消息还在吗 | 在，等 retention | 在，等过期 | **不在，立即删** | **在，ledger 等 retention/offload** |
| 失败的表达 | 不提交即可（崩溃重读） | 重投/重试队列 | nack+requeue | **negative ack / ack 超时 → 重投（带延迟）** |
| 能否重放 | 能（offset 重置） | 有限（时间回溯） | 不能（stream 除外） | **能（游标重置 + readCompacted）** |

一句话合同：**Pulsar 承诺的是"账本不丢 + 游标独立"**——消息的生命周期由 retention 决定、与消费彻底无关；消费的"结局"由游标、重投、死信这套待办语义表达。它比 Kafka 多一层"待办"（重投/死信/ack 超时），比 RabbitMQ 多一层"账本"（重放/长保留）。

## 3.4 DLQ 与 RLQ：客户端实现的"重试-死信"闭环

【机制说明】Pulsar 客户端内置 DeadLetterPolicy：

- 消费失败（nack / ack 超时 / 重投次数耗尽 `maxRedeliverCount`）后，消息转入 **RLQ（retry letter topic，`<topic>-RETRY`）**，带 `RECONSUMETIMES` 属性，可配置重投延迟（退避）；
- 重试耗尽后进入 **DLQ（`<topic>-DLQ`）**。

与 RocketMQ 的对照很能说明"原生"的两种含金量：

- RocketMQ 的 `%RETRY%`/`%DLQ%` 在 **broker** 里：约定固定、开箱即用、不可改（见《MQ选型对比.md》3.3）。
- Pulsar 的 RLQ/DLQ 在**客户端库**里：延迟曲线、重试次数、死信策略都可编程，但**跨语言客户端能力不均**（Java 最全），且这套语义的有效性依赖客户端正确运行——broker 升级不会丢，客户端 bug 会。

## 本章小结

1. **四种订阅模式把"流 vs 队列"做成配置**：Exclusive/Failover 全序、Shared 无序高并发、Key_Shared 单 key 有序且不依赖分区规划。
2. **消费并行度不封顶**（Shared/Key_Shared），这是对 Kafka"分区数封顶"的结构性优势；背压用 permit 显式表达，与 RabbitMQ credit 同源。
3. **四方 ack 四种含义**：Pulsar 的 ack 是"游标推进"，其上叠加 nack/ack 超时/重投延迟这套"待办"语义。
4. **重试/死信闭环完整但在客户端**：能力可编程、语义完整，跨语言一致性弱于 Java；这是第五章"平台能力"里反复出现的模式——Pulsar 的原生大多长在客户端或插件层。

---

# 四、能力矩阵：14 项能力的四方对照

## 4.1 全量矩阵

沿用《MQ选型对比.md》3.1 的 14 项，加 Pulsar 列。图例：**原生** = 内建、配置即用；**部分** = 有原语但要组合或能力受限；**无** = 应用层自建。

| # | 能力 | Kafka | RocketMQ | RabbitMQ | **Pulsar** |
|---|---|---|---|---|---|
| 1 | 服务端路由（按规则分发多目标） | 无 | 部分（Tag） | **原生**（exchange） | 无（key→分区哈希；多目标靠多订阅） |
| 2 | 服务端内容过滤 | 无 | **原生**（Tag+SQL92） | 部分 | 无（客户端读完再过滤） |
| 3 | 延迟/定时消息 | 无 | **原生**（18 级/5.x 时间轮） | **原生**（4.4+） | **原生（消息级任意精度）**；默认 InMemory tracker 重启丢索引，5.0 新增可选的持久化 bucket tracker（见 4.3），默认未开启；海量定时不如时间轮 |
| 4 | 消费失败重试（托管退避） | 无 | **原生**（broker） | 部分（无退避） | **原生（客户端）**：nack+重投延迟+RLQ，退避可编程（4.2 PIP-437） |
| 5 | 死信队列 | 无 | **原生**（broker） | **原生**（DLX） | **原生（客户端）**：DeadLetterPolicy → DLQ |
| 6 | 事务消息（本地事务+回查） | 无 | **原生**（半消息+回查） | 无 | **无**（Pulsar 事务是流内 EOS，见 5.4） |
| 7 | 严格顺序 | 单分区内 | 单队列内 | 单队列+单消费者 | **单 key 有序（Key_Shared，不建分区）**；全序用 Exclusive/Failover |
| 8 | 广播 | 多消费组模拟 | **原生**（BROADCASTING） | **原生**（fanout） | **原生且最自由**：一个 topic 挂 N 个独立订阅 |
| 9 | 优先级队列 | 无 | 无 | **原生** | 无 |
| 10 | 单消息 TTL | 无 | 部分 | **原生** | 部分（TTL 是订阅/namespace 级，无单消息 TTL） |
| 11 | 历史重放 | **原生且最强** | 部分（受保留期） | 无（stream 除外） | **原生且强**：游标重置 + 长保留 + 分层存储 |
| 12 | 消息轨迹/审计 | 无 | **原生**（trace topic） | 插件 | 无内建（4.2 起原生 OpenTelemetry 链路追踪，但非单消息轨迹） |
| 13 | 多协议接入 | 自有协议 | Remoting+gRPC | **原生**（AMQP/MQTT/STOMP） | 部分（KoP/AoP/MoP/HoP 协议 handler，兼容层有语义差异） |
| 14 | 请求-响应 | 无 | **原生**（request()） | **原生且最成熟** | 无原生（reply topic 自拼） |

## 4.2 总线六件套：四方对照

| 需求 | Kafka | RocketMQ | RabbitMQ | **Pulsar** |
|---|---|---|---|---|
| 消费失败自动重试（带退避） | 自建 | **原生** | 半自建 | **原生**（客户端，可编程） |
| 死信队列 + 人工干预 | 自建 | **原生** | **原生** | **原生**（客户端） |
| 延迟消息 | 自建 | **原生** | **原生** | **原生（有保留意见）**：消息级任意精度；默认 tracker 重启丢索引，持久化 bucket tracker 需显式开启 |
| 事务消息（本地事务+最终一致） | 自建（outbox） | **原生** | 自建 | 自建（内部 EOS 不解决本地事务） |
| 顺序消息 | 单分区 | **原生** | 单消费者 | **原生**（Key_Shared，无分区规划） |
| 消息轨迹 | 自建 | **原生** | 插件 | 无 |
| **原生命中数** | **0/6** | **6/6** | **3.5/6** | **≈3.5/6**（重试+死信+顺序=3，延迟算半票） |

**比 Kafka 强、与 RabbitMQ 打平、弱于 RocketMQ**。更精确的说法：

- 对做业务总线的团队，Pulsar 明显优于 Kafka：六件套里 3.5 件内建，且 Key_Shared 顺序"免分区规划"是独门优势。
- 对比 RocketMQ：两处硬伤——**没有事务消息（半消息+回查）**、**没有消息轨迹**；一处软伤——延迟消息的持久性。
- RabbitMQ 与 Pulsar 的 3.5/6 结构不同：RabbitMQ 赢在延迟与 TTL/优先级，Pulsar 赢在重试退避可编程与顺序语义。

## 4.3 "原生"的含金量：Pulsar 的原生大多长在客户端

这是读 Pulsar 能力矩阵最重要的提醒。四方的能力落位有三层：broker 内建（RocketMQ 风格）、协议原语（RabbitMQ 风格）、客户端库（**Pulsar 风格**）。客户端实现的代价：

1. **跨语言不均**：Java 客户端功能最全，Go/Python/C++ 的重试/死信能力历史上滞后（以具体版本客户端文档为准）。
2. **保证强度低于 broker**：客户端 bug、版本漂移、异常路径都可能让"重试转死信"悄悄失效；broker 内建的语义在服务端兜底。
3. **排障面更大**：问题可能出在客户端库版本，也可能出在 broker 策略配置，两层都要看。

反过来说，客户端实现也更**可编程**：RocketMQ 改不了 18 级延迟（4.x），Pulsar 的退避曲线随便定。这是同一枚硬币的两面。

**一个例外值得单独说：延迟消息的 tracker 在 broker 侧，且 5.0 有了持久化选项**。延迟索引由 broker 的 `DelayedDeliveryTracker` 维护（`broker/delayed/` 包）：

- 默认 `InMemoryDelayedDeliveryTrackerFactory`（`conf/broker.conf:749`）——索引在内存，**broker 重启后未到期消息会立即投递**；
- 5.0 提供可选的 `BucketDelayedDeliveryTrackerFactory`（`broker/delayed/bucket/BucketDelayedDeliveryTracker.java` + `BookkeeperBucketSnapshotStorage.java`）：延迟索引分桶、**快照持久化到 BookKeeper，重启后异步恢复**（代码注释"Recover the bucket snapshots without blocking the caller"），解决"定时必达"问题，但需要显式配置且增加 BK 写入量。

## 本章小结

1. 14 项能力中，Pulsar 在**顺序（免分区）、广播（多订阅）、重放**三项上结构性领先；在**路由、内容过滤、优先级、轨迹、事务消息**五项上缺失或受限。
2. **总线六件套：RocketMQ 6/6 > RabbitMQ ≈ Pulsar ≈ 3.5/6 > Kafka 0/6**，但 Pulsar 与 RabbitMQ 的 3.5 件构成不同。
3. **Pulsar 的"原生"长在客户端库**：可编程但跨语言不均、保证强度低于 broker 内建。
4. 拿 Pulsar 当业务总线：比 Kafka 合适得多；与 RocketMQ 比，输在事务消息与轨迹两个金融/政企刚需。

---

# 五、平台能力：多租户、分层存储、地理复制、事务、Schema、生态

## 5.1 多租户：写在对象模型里的隔离

- **三层结构**：`tenant/namespace/topic`。namespace 是策略单位：配额（生产/分发速率、backlog 上限）、TTL、保留期、Schema 策略、地理复制范围、权限（JWT/OAuth2/Athenz 全套认证授权）都按 namespace 配。
- **namespace bundle**：每个 namespace 被切成若干 hash 段（bundle），bundle 是 broker 归属的最小单位——**租户隔离与负载均衡是同一套机制**。热点租户的 bundle 可以被分裂、迁移到独立 broker，甚至配置独立 bookie 隔离（isolation policy）。
- 对照三方：Kafka 多租户靠命名约定 + 配额 + 外部鉴权拼装；RabbitMQ 有 vhost（概念接近，但没有速率/存储配额的统一管理层）；RocketMQ 靠 topic 级配置，租户概念更弱。**只有 Pulsar 把"成百上千个业务团队共用一套集群"作为设计目标**——这也是它在大厂（Yahoo、腾讯、StreamNative 客户）落地的核心卖点。

## 5.2 分层存储：冷热分离的原生方案

- ManagedLedger 写满的 ledger（不可变段）可 **offload** 到对象存储（S3/GCS/Azure/HDFS），broker 上只留元数据，读时懒加载；保留期内消息可读、成本只有对象存储的钱。

【源码证据】`tiered-storage/` 目录下 `jcloud/`（jclouds 实现，覆盖 S3/GCS/Azure）与 `file-system/`；offload 的调度在 managed-ledger 侧（`OffloadLedger` 相关流程 + `broker/OffloaderPolicies` 配置族）。
- 这正是 Kafka 分层存储（KIP-405）与 RocketMQ 5.x 分层存储的对标能力。Pulsar 的差异在于**起点更早、结构更顺**：因为 topic 本来就是 ledger 序列，"把不可变段挪走"是天然操作；Kafka 要把分区日志改成"本地 recent 段 + 远端 sealed 段"两层结构，工程上绕得多。
- 结论：**TB~PB 级长保留场景（数仓回放、审计），Pulsar 的单位存储成本可以接近 Kafka 分层存储**——但在线热数据的写放大仍然更高。

## 5.3 地理复制：配置级的跨集群复制

- namespace 级配置 `replicationClusters`，消息异步复制到多个集群；相比 Kafka MirrorMaker-2（独立进程、双向拓扑要规划）和 RabbitMQ Federation/Shovel（队列级配置），Pulsar 的跨域复制是**平台内建**的。
- **Replicated subscriptions（PIP-37）**：订阅状态（游标）也随消息复制。应用在 A 集群消费到一半故障切到 B 集群时，**订阅位点跟着走**，不会重头消费——这是"跨地域容灾"场景里非常值钱的一块，四方独此一家。

【源码证据】`broker/service/persistent/ReplicatedSubscriptionsController.java`（跨集群快照控制）、`ReplicatedSubscriptionsSnapshotBuilder.java`（游标进度打包进快照）、`ReplicatedSubscriptionSnapshotCache.java`；消息复制本体在 `service/AbstractReplicator.java` / `persistent/Replicator.java`（按 replication cluster 异步重发）。
- 代价：异步复制本身有延迟与最终一致窗口；双向复制要自己处理 topic 命名/回环策略。

## 5.4 事务与 EOS：和 Kafka/RocketMQ 的事务是三个东西

| | Kafka 事务 | RocketMQ 事务消息 | Pulsar 事务 |
|---|---|---|---|
| 解决什么 | 读 Kafka→处理→写 Kafka 的原子性（流内 EOS） | **本地事务 + MQ 最终一致**（跨系统） | 消费+处理+生产跨 topic/分区的原子性（流内 EOS），事务消息可缓冲到提交才可见 |
| 实现形态 | 事务协调器 + 控制记录 | 半消息 + 本地事务 + 回查 | 事务协调器 + txn log/snapshot（BK）+ 缓冲写入，两段提交 |
| 覆盖外部系统 | 否 | **是（这是它的意义）** | 否 |
| 对业务总线的价值 | 低 | **高** | 低 |

结论：**Pulsar 有事务，但没有 RocketMQ 意义上的"事务消息"**。Pulsar 事务解决的是"消费 A、写 B、改游标"三件事的原子性，是 EOS 组件；跨"写库 + 发消息"的最终一致，Pulsar 和 Kafka 一样要 outbox/本地消息表。选型时"它有 transactions"不等于"它能做事务消息"。

【源码证据】`broker/transaction/` 下的完整分层：`coordinator/`（事务协调器；5.0 新增 `coordinator/v5/TransactionCoordinatorV5.java`）、`TransactionMetadataStoreService.java`（broker 根目录，事务元数据服务）、`buffer/impl/InMemTransactionBuffer.java` 与 `SingleSnapshotAbortedTxnProcessorImpl.java`（生产端事务缓冲：消息缓冲到提交才可见，abort 状态用快照存储避免全量重放）、`pendingack/`（消费端待确认状态的事务化）。两段提交语义由此拼出，全部围绕"Pulsar 流内"——没有 RocketMQ 半消息+回查对应的任何组件。

## 5.5 Schema：内建的注册中心

- Schema 存在元数据层、按 topic 版本化，支持 Avro/JSON/Protobuf/原始类型，兼容性策略（BACKWARD/FORWARD/FULL 等）在 broker 端校验——**发消息前就拒绝不兼容的消息**。- Kafka 要外挂 Schema Registry（Confluent 生态），RocketMQ 5.x 才补上 schema 注册（弱），RabbitMQ 没有。Pulsar 是四方里唯一把 schema 校验放进 broker 收写路径的。

## 5.6 Functions / IO 与协议适配：平台化的一面

- **Pulsar Functions**：内嵌轻量计算（Java/Python/Go），消费→处理→产出的 function 模型，状态可存 BK；相当于把 Kafka Streams 的最小子集做成平台服务。轻量场景省一套 Flink；重逻辑仍该用流计算引擎。
- **Pulsar IO**：Source/Sink 连接器（对标 Kafka Connect），5.0 起连接器仓库独立（PIP-465），迭代更快但成熟度仍不及 Connect 生态。
- **协议 handler**：KoP（Kafka 协议）、AoP（AMQP）、MoP（MQTT）、HoP（HTTP）可挂进 broker——注意这些 handler 以**独立仓库**维护（主仓库源码树中不含，5.0 连 IO 连接器也独立了，PIP-465）。价值是"客户端零改造迁移"；代价是**兼容层的语义差异**（如 KoP 上 Kafka 事务与 offset 语义的映射边界）——当成迁移跳板可以，当成永久双协议架构要谨慎。

## 本章小结

1. **多租户是 Pulsar 的王牌**：tenant/namespace/bundle 三层把隔离、配额、负载均衡、隔离策略做成一套机制，这是"大平台共用一套 MQ"场景的最优解。
2. **分层存储与地理复制是原生强项**：ledger 不可变段让 offload 顺理成章；replicated subscriptions 让跨地域容灾不丢游标——两项都是四方独有或最强的。
3. **事务 ≠ 事务消息**：Pulsar 事务是流内 EOS，RocketMQ 的半消息+回查它没有；业务总线的关键场景仍然要 outbox。
4. **Schema 在 broker 内校验**，是四方唯一；Functions/IO/协议 handler 构成"平台化"的生态面，但成熟度弱于 Kafka 生态。

---

# 六、Pulsar 的优缺点：每个缺点的结构性来源

## 6.1 优点

| 优点 | 结构性来源 | 什么时候最值钱 |
|---|---|---|
| 存算分离、双向独立扩缩 | broker 无状态，数据在 bookie | 流量与数据量不匹配、弹性伸缩、容器化/K8s 部署 |
| 故障切换无数据搬运 | 接管 = 元数据切换 + 开新 ledger | 频繁发布、broker 滚动升级、追求快速恢复 |
| 分区近乎免费、无再平衡 | 分区是元数据记录；ledger 自动分段 | 海量 topic/分区（万级以上）；5.0 Scalable Topics 后连"选分区数"都免了 |
| 四种订阅模式 | 消费语义与存储解耦 | 同一份数据既当流又当队列；多团队共用 |
| 多租户内建 | tenant/namespace/bundle | 大平台、多业务线、多环境共用一套集群 |
| 分层存储 + 地理复制原生 | ledger 不可变段；复制含游标 | 长保留大数据、跨地域容灾、合规多活 |
| 免分区规划的 per-key 顺序 | Key_Shared + hash range | 业务 key 有序但不想做分区规划 |
| Schema 在 broker 校验 | 元数据层注册 + 收写校验 | 消息契约严格、上下游版本演进频繁 |
| 吞吐下"堆积不降速" | ledger 追加 + 游标读，无"队列被积压拖死" | 削峰填谷，兼做大容量保留 |

## 6.2 缺点

| 缺点 | 结构性来源 | 什么时候致命 |
|---|---|---|
| **组件多、运维重** | broker+bookie+元数据层（ZK/Oxia）至少三类进程，容量、版本、调优各自独立 | 团队没有专职中间件运维；"先上 Pulsar 显先进"（见《MQ选型对比.md》5.3 反例） |
| **峰值吞吐不及 Kafka** | fsync 在关键路径（Qa）+ entry log 交错读 + 无零拷贝 | 超大单流量数据管道（日志/埋点主干） |
| **写放大 3~5 倍** | Qw 副本 + journal + compaction | 单位存储成本敏感、磁盘预算紧张 |
| **延迟消息重启丢索引（默认）** | 延迟 tracker 默认 InMemory（`conf/broker.conf:749`）；持久化 bucket tracker（快照存 BK、重启异步恢复）需显式配置 | 依赖"定时必达"的业务（订单超时关单）：要么显式开启 bucket tracker，要么选 RocketMQ 时间轮 |
| **无事务消息、无轨迹** | 事务设计定位是流内 EOS；轨迹无内建 | 金融/政企业务总线刚需 |
| **生态弱于 Kafka** | Connect/Streams 生态、社区规模、云托管成熟度 | 数据平台深度绑定 Kafka 生态 |
| **历史架构债** | 长期 ZooKeeper 依赖（5.0 才推荐 Oxia）、分区 topic 与分区数心智、多协议兼容层语义差 | 老版本集群升级路径复杂（3.0→4.0→5.0 只能逐 LTS） |
| **概念与心智负担** | tenant/namespace/bundle/ledger/cursor/订阅模式/协议 handler | 团队第一次接触，学习曲线陡；排障要跨三层 |

**一句话**：Pulsar 是四方里"**平台能力最强、单点机制最朴素**"的系统——它不在写入路径上炫技（每条 entry 就是朴素的多副本 fsync），而是把聪明花在结构上（分段、解耦、分层）。结构优势需要规模与组织去兑现；**规模不够、组织没有多团队共享需求时，账单先到、红利后到**。

## 6.3 三者共同的坑，Pulsar 一个不少

《MQ选型对比.md》4.4 列的六个共同坑，逐条对 Pulsar 复核：

1. **at-least-once，幂等业务自做**：成立。Pulsar 客户端有 producer name + sequence id 的**去重（dedup）**，但那是"生产端去重"（防止重试造成 broker 重复存储），消费端重复处理仍要业务幂等。
2. **无跨系统事务**：成立（见 5.4）。
3. **不能跨分区全局有序**：成立。Key_Shared 只是单 key 有序。
4. **schema 演进要纪律**：Pulsar 是四方里做得最好的（broker 校验），但兼容策略选择仍要人负责。
5. **不是真相源**：成立，ledger 也是日志不是状态。
6. **监控三件套**：成立（lag/backlog、延迟、失败率；Prometheus + OTel 支持完善）。

## 本章小结

1. Pulsar 的优点全是"结构性红利"（解耦带来的自由），缺点全是"这套结构的价格"（组件、写放大、生态）。
2. **红利的兑现条件**：规模（海量 topic/数据）、组织（多团队共用）、运维能力（三类组件）。三个条件缺一个，Pulsar 对你就是负资产。
3. 共同坑（幂等、跨系统事务、全局顺序、schema、真相源）在 Pulsar 上同样成立，换 Pulsar 不解决。
4. 相对 RocketMQ 的两个业务总线硬伤：事务消息与消息轨迹。

---

# 七、四方全面对比

## 7.1 概念映射总表：一张对齐四个系统

| 维度 | Kafka | RocketMQ | RabbitMQ | **Pulsar** |
|---|---|---|---|---|
| 系统本质 | 提交日志（账本） | 队列+历史 | 投递系统（待办） | **账本+待办（分层）** |
| 拓扑/路由单位 | topic-partition | topic/queue | exchange+binding+queue | topic/分区/订阅 |
| 存储单位 | 分区段文件 | 全局 CommitLog | 每队列段文件/Raft 日志 | **ledger（跨 bookie 的不可变段）** |
| 复制单位 | 分区（ISR） | broker 主从/Raft 组 | 队列（quorum/stream） | **ledger（E/Qw/Qa）** |
| 消费位点 | group offset（`__consumer_offsets`） | offset | ack 即删（无位点） | **cursor（BK 持久化游标）** |
| 消费组 | consumer group | 消费组（集群/广播） | 队列+消费者 | **订阅（四种模式）** |
| 并行度上限 | 分区数 | 队列数（顺序消费） | 无 | **无（Shared/Key_Shared）** |
| per-key 顺序 | 需先定分区数 | 按业务 key 选队列 | 单队列+单消费者 | **Key_Shared，免规划** |
| 多租户 | 命名约定+配额 | topic 配置 | vhost | **tenant/namespace/bundle 内建** |
| 删除时机 | retention | 过期（默认 72h） | ack 即删 | retention/offload |
| 元数据 | KRaft（Raft） | NameServer（AP） | Khepri（Raft） | **ZK→Oxia（Raft，5.0 推荐）** |

> 源码注：Oxia 的客户端实现随 Pulsar 主仓库发布——`pulsar-metadata/src/main/java/org/apache/pulsar/metadata/impl/oxia/OxiaMetadataStore.java:70`（`class OxiaMetadataStore extends AbstractMetadataStore`），ZK→Oxia 的在线迁移协调在同模块 `metadata/coordination/impl/MigrationCoordinator.java`；服务端（oxia server）是独立项目。
| 扩容动作 | 加 broker+分区再平衡（拷数据） | 加 broker/队列 | 加节点/队列 | **加 bookie/broker（无数据迁移）** |

## 7.2 一致性与可用性

| | 元数据一致性 | 数据一致性 | 故障切换 |
|---|---|---|---|
| Kafka | Raft 强一致 | ISR+acks+min.insync | 秒级选举+追赶 |
| RocketMQ | **最终一致（AP）** | 主从同步/Controller 多数派 | 需 Controller/DLedger 才自动 |
| RabbitMQ | Khepri（Raft） | 按队列类型（quorum/stream 多数派） | Raft 秒级 |
| **Pulsar** | **Raft 强一致（Oxia/ZK）** | **Qa 多数派 fsync** | **broker 接管（无数据移动）+ ledger recovery** |

结论：四方里 RocketMQ 是唯一 AP 元数据；Pulsar 与 Kafka/RabbitMQ 一样走 CP 元数据，但**数据面的多数派语义比 Kafka 的 ISR 更接近"同步复制"**（fsync 在关键路径），代价是延迟。

## 7.3 性能与成本量级（结构性估算，非 benchmark）

| 维度 | Kafka | RocketMQ | RabbitMQ | **Pulsar** |
|---|---|---|---|---|
| 单节点吞吐量级 | 几十万~百万条/秒 | 十万级 | 万~十万级 | 十万级（Qa=2 时延迟敏感；直写可更高） |
| 端到端 P99 延迟 | 低（页缓存 ack） | 中低（长轮询唤醒+分发） | **低（push+内存态）** | 中（Qa 次 fsync 在关键路径） |
| 堆积表现 | 稳 | 稳 | **弱**（分页/内存水位/阻塞） | **稳**（ledger+游标） |
| 万级 topic/分区 | **差**（句柄/元数据/再平衡） | 好 | 好（classic 队列便宜） | **好**（分区=元数据） |
| 长保留单位存储成本 | **最低**（顺序写+分层） | 中 | 高 | 中低（写放大 vs 原生 offload） |
| 扩容风险 | 分区迁移拷数据 | 低 | 低 | **最低（无数据迁移）** |

三句话概括：

1. **比峰值吞吐与单位存储成本，Kafka 仍是王**——Pulsar 没有在写入路径上超越它，只是解耦了容量与弹性。
2. **比延迟，RabbitMQ 仍是王**——Pulsar 的 push + permit 接近它，但 Qa fsync 拉开了下界。
3. **比"大而全"，Pulsar 与 RocketMQ 各占一头**：Pulsar 赢在规模弹性与平台能力，RocketMQ 赢在业务语义开箱即用。

## 7.4 运维复杂度与团队技能

| | 组件数 | 心智负担 | 排障难度 | Java 团队友好度 |
|---|---|---|---|---|
| Kafka | 1 类进程（KRaft 合并） | 中（分区规划/ISR） | 中 | 高（生态文档多） |
| RocketMQ | NameServer+Broker（2 类，都轻） | 低 | 低 | **最高**（国内资料多） |
| RabbitMQ | 1 类进程（Erlang） | 中（内存水位/quorum） | 中低（但 Erlang 门槛） | 中 |
| **Pulsar** | **3 类进程（broker/bookie/元数据层）** | **高**（三层容量规划） | **高**（跨三层排障） | 中（Java 实现，但资料少于 Kafka） |

运维结论：**Pulsar 的运维成本是 Kafka/RabbitMQ 的 1.5~2 倍**——三类组件各自要容量规划（broker 内存与连接、bookie 磁盘与 journal 盘、元数据层 quorum）、各自要版本升级（注意 3.0→4.0→5.0 只能逐 LTS 跳）。这是选 Pulsar 前必须诚实回答的问题：**有没有人手能把这三层都管起来？**

## 7.5 消息模型判断轴：四方站位

```
        账本（历史） ←——————————————————————————————→ 待办（任务）
           Kafka                 RocketMQ              RabbitMQ
                              Pulsar（账本+游标，居中偏账本）
        offset 是书签         保留期内可回溯          ack 即删除
        Pulsar：ledger 是账本，cursor 把"待办"叠加在账本上
```

再加一条"智能放在哪一端"的轴（沿用《MQ选型对比.md》1.2）：

| | broker 负责什么 | 客户端负责什么 |
|---|---|---|
| Kafka | 追加+副本+按位点读（哑存储） | 几乎一切 |
| RabbitMQ | 路由/确认/重投/DLX/流控（智能 broker） | 极简 |
| RocketMQ | 存储+重试+延迟+事务回查（折中偏 broker） | 拉取调度/流控 |
| **Pulsar** | 存储（BK）+游标+订阅分发+配额（服务端厚） | **重试/死信/延迟确认等"结局语义"（客户端厚）** |

Pulsar 的智能分布是"**两端都厚**"：服务端管"数据与位置"，客户端管"结局"。这解释了 4.3 的观察——它的原生能力多在客户端，也解释了为什么它跨语言一致性不如 RabbitMQ 的协议级保证。

## 本章小结

1. 概念映射表（7.1）是把四方文档互相对着读的钥匙：**ledger↔段文件、cursor↔offset、订阅↔消费组、namespace↔vhost**。
2. 一致性上 Pulsar = "CP 元数据 + 数据面多数派 fsync"；性能上吞吐输 Kafka、延迟输 RabbitMQ；规模弹性与运维成本均为四方之最。
3. 判断轴上 Pulsar 居中偏账本，智能分布"两端都厚"——服务端管数据，客户端管结局。
4. 运维是 Pulsar 最大的隐性成本：三类组件、逐 LTS 升级路径、跨三层排障。

---

# 八、选型：什么时候该上 Pulsar

## 8.1 Pulsar 的目标函数

Pulsar 为以下条件同时成立的环境而生：

1. **规模**：万级以上 topic/队列、TB~PB 级数据、需要长期保留与回放。
2. **组织**：多团队/多业务线共用一套 MQ（多租户是刚需，不是加分项）。
3. **弹性**：流量波动大、容器化/K8s、要频繁扩缩与滚动发布（无数据迁移的故障切换/扩容是刚需）。
4. **多地域**：跨机房/跨云容灾、地理复制（replicated subscriptions 用得上）。
5. **运维力量**：有专人能管 broker+bookie+元数据层三层。

对照《MQ选型对比.md》第八章的四类企业画像，Pulsar 对应的是**第五类画像：E. 平台型/超大组织**——自建消息平台团队服务成百上千业务方。Yahoo（孵化场景）、腾讯、SnCloud 等的落地都属于此类。

## 8.2 四方决策树

```
问题 1：这条链路处理的是"数据流"还是"业务事件"？
│
├── 数据流（日志/埋点/CDC/流计算）
│   ├── 规模超大、生态深度依赖 Kafka（Flink/Spark/Connect）
│   │   └──► Kafka
│   └── 规模超大、topic 数万级、要长保留+多团队+多地域
│       └──► Pulsar（分层存储 + 多租户 + 无分区诅咒）
│
└── 业务事件 / 命令
    ├── 要六件套（重试/死信/延迟/事务消息/顺序/轨迹）
    │   ├── 金融/政企、要事务消息与轨迹 → RocketMQ
    │   └── 中小规模、要多协议/低延迟/复杂路由 → RabbitMQ（quorum）
    ├── 规模超大 + 多团队共用 + 要平台化隔离
    │   └──► Pulsar（重试/死信/顺序有客户端原生，六件套缺事务消息与轨迹）
    └── 小规模、没有专职运维
        └──► RabbitMQ / 云托管（不要上 Pulsar）

问题 2（Pulsar 专属闸门）：运维力量能管三层组件吗？
├── 能，且有平台团队 → Pulsar 值得进入候选
└── 不能 → 回到 RocketMQ / Kafka / RabbitMQ
```

## 8.3 场景对照：Pulsar 的位置

| 场景 | 首选 | Pulsar 的位置 |
|---|---|---|
| 订单 30 分钟未支付自动关闭 | RocketMQ | 可用；默认 InMemory 延迟索引重启丢失，显式开启 5.0 bucket tracker 后可与时间轮一较高下 |
| 支付成功→通知下游（跨服务最终一致） | RocketMQ | Pulsar 无事务消息，走 outbox；不如 RocketMQ 省事 |
| 下游故障退避重试+死信 | RocketMQ | 可用（客户端 RLQ/DLQ，退避更灵活） |
| 用户行为埋点→数仓 | Kafka | Pulsar 可替代（分层存储+回放），生态对接多一步 |
| 数据库 binlog→搜索/缓存 | Kafka | Pulsar 可做但不经济（生态弱） |
| IoT/MQTT 接入 | RabbitMQ / 专用 EMQX | MoP 可用，海量连接场景无优势 |
| 老系统 AMQP/JMS 接入 | RabbitMQ | AoP 兼容层可用，语义差异要验证 |
| **万级 topic、多团队共用一套 MQ** | **Pulsar** | **目标场景：多租户+分区免费+统一配额** |
| **跨地域容灾/多活，订阅位点跟着切** | **Pulsar** | **replicated subscriptions 独家** |
| TB~PB 长保留+审计回放 | Kafka（分层） | Pulsar 平价替代（offload 原生） |
| 同步调用（RPC over MQ） | gRPC；RabbitMQ | 不选 Pulsar（无原生 reply 通道） |
| 每服务一个队列、小流量 | RabbitMQ/RocketMQ | 可用但杀鸡用牛刀 |

## 8.4 与《MQ选型对比.md》结论的衔接

三系统既有结论在加入 Pulsar 后**全部维持，只有边界更清晰**：

1. **"业务总线默认 RocketMQ（78 分）"不变**。Pulsar 六件套 ≈3.5/6，且缺事务消息与轨迹——对以业务事件为主的企业总线，它排在 RocketMQ 之后。
2. **"数据总线 Kafka"不变，但边界条件增加**：当数据平台的 topic 规模到万级、保留到月级、且多团队共用时，**Pulsar 成为 Kafka 的正面竞争者**（无分区诅咒 + 原生分层存储 + 多租户），代价是生态与吞吐。
3. **"多协议/低延迟/复杂拓扑选 RabbitMQ"不变**。Pulsar 的协议 handler 是迁移工具不是替代品。
4. **《MQ选型对比.md》5.3 反例"为了先进选 Pulsar"升级为正式判据**：上 Pulsar 前必须通过 8.1 的五个条件，尤其"运维力量"这道闸门。
5. 推荐的目标架构增加一条演进路径：**业务总线（RocketMQ）+ 数据总线（Kafka）是 99% 企业的终点；当数据总线的 topic 规模/租户压力逼近 Kafka 极限时，评估用 Pulsar 替换数据总线**，而不是提前引入。

## 8.5 上 Pulsar 前要回答的五个问题

| # | 问题 | 不过关的替代方案 |
|---|---|---|
| 1 | topic/数据规模是否真的到了 Kafka 痛点区（数千分区以上、长保留、多租户）？ | 没到就留在 Kafka/RocketMQ |
| 2 | 是否有多团队共用与隔离刚需（配额、权限、热租户隔离）？ | 单团队自用 = 白付多租户复杂度 |
| 3 | 有没有人能把 broker/bookie/元数据层三层都管起来（容量、升级、排障）？ | 没有就选单组件系统 |
| 4 | 业务总线需求是否只是"顺带"？事务消息/轨迹是不是硬需求？ | 是硬需求就配 RocketMQ，Pulsar 只做数据面 |
| 5 | 元数据层选 Oxia 还是 ZK？（新集群 5.0 起推荐 Oxia，但团队经验存量在 ZK） | 没有把握就 ZK 起步、规划在线迁移 |

## 本章小结

1. **Pulsar 的目标函数 = 规模 + 组织 + 弹性 + 多地域 + 运维力量，五条同时成立才值得上**。
2. 四方决策树里 Pulsar 有两把钥匙：数据流场景的"万级 topic/多团队"分支，与"运维力量"专属闸门。
3. 既有三系统选型结论全部维持；Pulsar 的真正战场是**数据总线的规模化替代**与**平台型组织统一消息基础设施**。
4. 最实用的记忆点：**RocketMQ 赢业务语义，Kafka 赢吞吐生态，RabbitMQ 赢延迟路由，Pulsar 赢结构与弹性——四个"赢"没有重合，选型先对目标函数，再对号入座。**

---

## 附录 A：Pulsar 关键配置（可靠性/延迟视角，默认值以所用版本为准）

| 配置 | 典型值/默认 | 说明 |
|---|---|---|
| `managedLedgerDefaultEnsembleSize` / `WriteQuorum` / `AckQuorum` | 2/2/2 → 生产建议 3/3/2 | 延迟与不丢的核心权衡（Qa） |
| `ensemblePlacementPolicy` | ZoneAware / RackAware | ledger 跨机架/跨可用区分布 |
| `ackTimeout`（客户端） | 0（关闭） | 消费 ack 超时重投；开启后按需设置（注意长耗时业务） |
| `negativeAckRedeliveryDelay`（客户端） | 1min 量级 | nack 后多久重投 |
| `deadLetterPolicy.maxRedeliverCount`（客户端） | 默认无（需显式） | 重投多少次进 DLQ |
| 订阅模式 | Exclusive | 按业务选 Failover/Shared/Key_Shared |
| `dispatchThrottlingRatePerTopic`（namespace 策略） | 关闭 | 分发限速，防慢消费者拖垮 |
| backlogQuota（namespace 策略） | 默认关闭 | 堆积上限与超限动作（阻塞生产/逐出） |
| TTL / retention | namespace/topic 级 | TTL 是"未消费多久过期"；retention 是"消费完还留多久"——**两者都要显式配** |
| `autoTopicCreation` | 开启（分区默认值随版本） | 生产端误拼 topic 名会静默建 topic，建议关闭或收紧 |
| 延迟消息 | `deliverAfter` / `deliverAt`（消息级） | 默认 tracker 为 InMemory（`broker.conf:749`）；要"定时必达"需配置 `delayedDeliveryTrackerFactoryClassName=...BucketDelayedDeliveryTrackerFactory`（快照持久化到 BK，重启异步恢复） |
| 元数据存储 | ZK（历史）/ **Oxia（5.0 推荐）** | Oxia 支持从 ZK 在线迁移（PIP-454/469） |
| 升级路径 | 逐 LTS：3.0 → 4.0 → 5.0 | 不支持跨 LTS 直跳；先 bookie 后 broker 再 proxy |

## 附录 B：术语映射速查

| Pulsar | Kafka | RocketMQ | RabbitMQ | 一句话解释 |
|---|---|---|---|---|
| Ledger | 段文件（segment） | CommitLog（时间窗） | 队列段文件 | 一段不可变日志，横跨多个 bookie |
| ManagedLedger | 分区日志整体 | topic 的存储视图 | 队列 | ledger 有序序列，即 topic 的存储层实现 |
| Cursor | group offset | offset | （无，ack 即删） | 订阅的持久化位点与 ack 状态 |
| Subscription | consumer group | 消费组 | 队列消费者集合 | 一根独立游标 + 一种分发模式 |
| Key_Shared | —（需分区规划） | 按 key 选队列 | — | 免分区规划的 per-key 顺序 |
| Namespace bundle | — | — | — | broker 归属与负载均衡的最小单位 |
| Offload | KIP-405 分层存储 | 5.x 分层存储 | — | 冷 ledger 下沉对象存储 |
| Replicated subscription | —（MM2 不复制位点语义） | — | — | 跨集群容灾时游标跟着切 |
| KoP/AoP/MoP | （本体） | — | （本体） | 协议适配层：用其他协议客户端连 Pulsar |
| Oxia | KRaft（对标角色） | NameServer（对标角色） | Khepri（对标角色） | 5.0 起推荐的 Raft 元数据存储 |

## 结语

Pulsar 用"多一整层结构"换来了四方里最大的弹性与平台能力，也背上了四方里最重的运维账单。它不是"更好的 Kafka"，也不是"带账本的 RabbitMQ"——**它是为"一套 MQ 服务整个组织"这个目标函数造的系统**。

如果只记一句话：**规模、组织、弹性、多地域、运维力量，五个条件凑齐之前，Pulsar 的红利是纸面的，账单是现实的；凑齐之后，它是四方里唯一能同时给你"账本可重放、待办有结局、分区随便加、broker 随便搬"的系统。**
