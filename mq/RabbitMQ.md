# RabbitMQ 深度解析：架构、原理与关键设计

> **本文基于的源码**：`D:\tmp\rabbitmq-src`，`rabbitmq/rabbitmq-server` master 分支浅克隆快照，**Git commit `d55aa89`（2026-12-04）**。该快照位于 4.4.x 之后的主线开发版：`deps/rabbit/src/rabbit_core_ff.erl:270` 已登记 `rabbitmq_4.4.0` 特性开关，`git ls-remote` 显示当时最新正式发布为 **v4.4.1（2026-11-16）**。文中所有【源码证据】的文件路径与行号，均是对这份快照逐行读取所得；RabbitMQ 用 Erlang 编写，路径形如 `deps/rabbit/src/rabbit_fifo.erl:284`。
>
> **版本取舍说明**：RabbitMQ 的骨架——AMQP 0-9-1 的 channel/exchange/queue 语义、每队列一个 Erlang 进程、credit flow 背压、boot step 插件化——自 3.x 以来稳定，第二、三、四、五、十、十一章对 3.13 读者同样适用。4.x 的三次结构性重构单独成章：**AMQP 1.0 内核化与队列类型抽象**（第二章）、**Khepri 取代 Mnesia**（第八章）、**经典队列 CQv2 与仲裁队列 Raft 化**（第五、六章）。凡与网上大量 3.x 旧资料不一致之处，文中以"⚠️ 与旧资料不符"显式标注。
>
> **阅读约定**：与《RocketMQ 深度源码解析》《Kafka 深度源码解析》一致——每章"先白话、后源码"，【源码证据】给出 `文件:行号` 与关键片段。Erlang 代码的读法只需记住三件事：`-record` 是结构体、`#state{field = V}` 是带字段名的构造/更新、`gen_server` 的 `handle_call/handle_cast` 就是"收消息写状态"。文中不假设读者写过 Erlang。

## 如何读这份文档

**第一遍（建立地图，1~2 小时）**：只读第一章每节的白话段、各章"本章小结"、第九章（可靠性）与第十二章（贯通视图）。读完后应能回答四个问题：

1. 一条消息从 `basic.publish` 到被 ack，在 broker 内经过了哪几个进程？
2. 为什么 RabbitMQ 单队列吞吐上不去，却能在数万队列下保持稳定延迟？
3. 队列积压到几百万条时，内存为什么没有爆？是谁在踩刹车？
4. classic / quorum / stream 三种队列，各自把"持久化"交给了谁？

**第二遍（深入实现）**：按 第三章（路由）→ 第五章（经典队列存储）→ 第六章（Raft 队列）→ 第二章（协议）→ 第九章（可靠性）的顺序读。第五章与第六章是全文的重心：它们代表了 RabbitMQ 两种完全不同的"消息如何落地"的哲学，读懂这两章，其余章节都是外围。

**只想解决线上问题**：直接跳到 9.9（配置清单）、10.5（内存/磁盘告警）、11.4（指标与告警）、11.5（故障模式）。

---

# 一、总览：RabbitMQ 的定位、设计哲学与整体架构

## 1.1 一句话定位

**RabbitMQ 是一个以"智能 broker + 每队列一个 Erlang 进程"为核心的通用消息中间件**：路由（exchange/binding）、过滤、确认、重投、死信这些"消息该去哪、该不该再发"的判断全部由 broker 完成，客户端只负责"发到哪个 exchange"和"从哪个队列收"。消息的持久化则按队列类型分派给三套完全不同的引擎——经典队列的段文件、仲裁队列的 Raft 日志、流队列的 osiris 日志。

这句话里有两个词决定了它和 Kafka、RocketMQ 的全部差异：

- **智能 broker**：Kafka 的 topic-partition 是"哑存储"，消费者组自己协商谁读哪个分区、自己维护 offset；RabbitMQ 的队列是"会思考的邮箱"，它知道谁在消费、每条消息投递了几次、该不该进死信队列。代价是 broker 要维护更多状态，收益是客户端极其简单、协议语义丰富。
- **每个队列都是独立的执行单元**：classic 队列是一个 Erlang 进程，quorum 队列是一组 Raft 进程，stream 是一组 osiris 进程。队列内天然串行（classic 靠单进程邮箱，quorum 靠 Raft 日志顺序）、队列间天然隔离（一个队列崩溃不拖垮别的队列）、背压天然逐级传导（上游拿不到信用就停）。代价同样明确：单队列吞吐受单执行单元上限约束，队列数量直接决定进程/日志组数量。

官方文档把 RabbitMQ 描述为"最广泛部署的开源消息 broker"，强调其"成熟、多协议、易运维"。但真正让它在企业里活下来的，是**它把"消息中间件"做成了一个可编程的路由与投递框架**：exchange 类型可插拔、队列类型可插拔、认证后端可插拔、存储后端可插拔，几乎所有"我们业务特殊"的需求都能在不改内核的前提下挂上去。

## 1.2 设计哲学：读源码前先记住六句话

1. **队列是待办清单，不是历史账本**。消息被 ack 后即从队列删除，队列长度反映"还没干完的活"，不是"发生过的历史"。这一条决定了 RabbitMQ 的一切：没有 offset 概念（消费位点就是"消息还在不在队列里"）、积压即内存压力、重放历史要靠 stream 而不是 classic/quorum。Kafka 反过来——日志是账本，消费位点只是书签。
2. **一个队列一个执行单元，串行即正确**。classic 队列的 `rabbit_amqqueue_process` 是 `gen_server2`，一条消息的入队、投递、ack、过期、死信全部在这一个进程的邮箱里排队执行；quorum 队列把同样的状态机放进 Raft 日志，用"日志顺序"代替"进程邮箱顺序"。两种实现殊途同归：**队列内不存在两个并发修改同一状态的操作**，所以没有锁、计数准确、顺序可预测。这也是"单队列吞吐上不去"的根本原因——串行是有代价的，RabbitMQ 选择用"多队列"而不是"单队列并发"来扩展。
3. **背压不是限流，是信用链**。从 TCP 收包、连接进程、channel、limiter、队列、到共享消息存储，每一段都靠"先给额度、用完再还"的 credit 协议串起来（默认 `{400, 200}`）。任何一段变慢，上游立刻失去额度而停止，而不是把数据堆在内存里等着 OOM。这是 RabbitMQ 在积压场景下"慢但不死"的根本原因。
4. **元数据与数据面彻底分离**。队列/交换机/绑定/用户这些"配置"存在 Khepri（Raft 复制的树形库），消息存在各队列自己的段文件或 Raft 日志里。元数据集群的规模只与"对象数量"有关，与"消息吞吐"无关；反过来，队列数据不经过元数据层，不会把 Raft 日志撑爆。
5. **一切皆插件，启动即依赖图**。核心只是一个 boot step 调度器：每个模块用 `-rabbit_boot_step({Name, [{requires, X}, {enables, Y}, {mfa, ...}]})` 声明自己在启动图中的位置，`rabbit_boot_steps` 做拓扑排序后依次执行（`rabbit_boot_steps.erl:56-104`）。exchange 类型、队列类型、认证、 shovel、federation、MQTT 全是这张图上的节点。
6. **协议是外壳，队列类型是内核**。4.0 之后，AMQP 0-9-1、AMQP 1.0、MQTT、STOMP 共享同一套"队列类型 API"（`rabbit_queue_type` 的 `consume/deliver/settle/credit`），协议层只负责把各自的帧翻译成这套调用。这就是为什么同一个 quorum 队列可以同时被 Java 的 0-9-1 客户端和 Go 的 1.0 客户端消费。

## 1.3 运行时分层全景

把 RabbitMQ 拆成六层，比按 Maven/Erlang 应用拆更有解释力：

```
┌──────────────────────────── 接入层（网络与连接）─────────────────────────────┐
│ ranch acceptor（每 listener 10 个）→ rabbit_connection_sup（每连接一棵监督树） │
│ → rabbit_reader（0-9-1）/ rabbit_amqp_reader（1.0）/ MQTT、STOMP、stream reader│
│ 职责：握手、SASL 认证、帧解析、心跳、连接级流控、channel 生命周期            │
├──────────────────────────── 协议/会话层 ─────────────────────────────────────┤
│ 0-9-1：rabbit_channel（每 channel 一进程，方法分派、confirm、tx、QoS）        │
│ 1.0  ：rabbit_amqp_session（每 session 一进程，link credit、settlement、filter）│
│ 公共：mc（消息容器）、rabbit_limiter（每 channel 一个配额仲裁进程）           │
├──────────────────────────── 语义层（路由与队列抽象）─────────────────────────┤
│ rabbit_exchange + rabbit_db_binding / rabbit_db_topic_exchange（路由匹配）    │
│ rabbit_queue_type（classic / quorum / stream 三种实现的行为统一入口）        │
│ rabbit_amqqueue（队列声明、查找、策略应用）、rabbit_policy（批量参数）        │
├──────────────────────────── 队列执行层（每队列一进程）───────────────────────┤
│ rabbit_amqqueue_process（classic 队列进程：邮箱、消费者、ack、TTL、死信）     │
│ rabbit_fifo + ra（quorum：Raft 状态机）   osiris writer/replica（stream）     │
├──────────────────────────── 存储层（三套引擎）───────────────────────────────┤
│ classic：rabbit_classic_queue_index_v2（.qi 索引）+ store_v2（.qs 段）        │
│          + rabbit_msg_store（每 vhost 共享大消息存储，.sqs/.rdq）             │
│ quorum ：ra_log_wal + ra_log_segment + ra_snapshot（每队列一个 Raft 组）      │
│ stream ：osiris_log 段文件 + osiris_tracking（位点）+ retention               │
├──────────────────────────── 元数据与控制面 ──────────────────────────────────┤
│ Khepri（Raft 树形 KV，rabbit_khepri）+ ETS projection（热路径读）             │
│ rabbit_feature_flags（滚动升级开关）、rabbit_alarm（内存/磁盘告警）           │
│ rabbitmqctl / HTTP API / Prometheus / 事件（rabbit_event）                    │
└──────────────────────────────────────────────────────────────────────────────┘
```

这六层里，**只有"队列执行层"是有状态的**，其余各层要么无状态（接入、协议），要么只读元数据缓存（路由）。所以 RabbitMQ 的水平扩展方式很直接：队列分布在哪个节点，吞吐就在哪个节点；加节点只能分摊"新队列"，不能给已有队列加速（除非用 quorum/stream 的多副本读或重新平衡）。

## 1.4 进程树：一条连接与一个队列各自长什么样

Erlang 的"进程"是理解 RabbitMQ 运行时的最小单位。两类进程树必须记住：

**（1）连接树**——由 ranch 为每条 TCP 连接启动：

```
ranch acceptor (listener)
└── rabbit_connection_sup           (per connection, transient, significant)
    ├── rabbit_reader               (0-9-1 连接进程；或 amqp_reader / mqtt / stomp)
    │   └── channel_sup_sup
    │       └── rabbit_channel_sup
    │           ├── rabbit_channel  (每 channel 一个 gen_server2)
    │           └── rabbit_limiter  (每 channel 一个，投递配额仲裁)
    ├── rabbit_connection_helper_sup (心跳、queue collector、统计定时器)
    └── (AMQP 1.0) session_sup → rabbit_amqp_session
```

证据：`rabbit_connection_sup.erl:10-45` 的模块注释明确列出它监督 `rabbit_reader` 与"辅助进程监督者"，并解释了为什么 channel 必须挂在 reader 之下（reader 先于 channel 终止，才能优雅关闭），以及为什么心跳/queue collector 要放在中间层（避免关停时与 reader 互为兄弟造成死锁）。这是一个典型的 OTP 监督树设计权衡，值得单独看一眼。

**（2）队列树**——每个队列一个进程，挂在全局监督者下：

```
rabbit_sup                       (one_for_all, intensity 0, period 1)
├── rabbit_amqqueue_sup_sup
│   └── rabbit_amqqueue_sup      (每 vhost 一个)
│       └── rabbit_amqqueue_process   (每队列一个；classic)
├── rabbit_quorum_queue_sup / ra_system_sup   (quorum：每成员一个 ra_server_proc)
├── rabbit_stream_coordinator / osiris_writer + osiris_replica (stream)
└── rabbit_msg_store_sup → rabbit_msg_store (每 vhost 持久/瞬态各一个)
```

`rabbit_sup` 的 `init` 是 `{one_for_all, 0, 1}`（`rabbit_sup.erl:121`）——**任何子进程异常退出，整个 RabbitMQ 应用重启**。这与"每队列隔离"看似矛盾，其实分工明确：单个**队列进程**崩溃由 `rabbit_amqqueue_sup` 按 `transient` 策略单独重启（队列数据在磁盘/其他副本上，可恢复）；而**基础设施进程**（如元数据存储、消息存储监督者）崩溃意味着节点状态不可信，宁可整体重启。这也是为什么运维上"RabbitMQ 进程突然重启"往往不是队列的问题，而是某个核心监督者挂了。

## 1.5 关键问题 → RabbitMQ 方案映射（全文导览）

| 企业开发的关键问题 | RabbitMQ 的方案 | 详见 |
|---|---|---|
| 客户端怎么把消息投给多个业务 | exchange + binding，broker 端路由；四种内置类型 + 插件类型 | 第三章 |
| topic 通配路由会不会很慢 | binding 投影到 ETS；topic 用双表 trie，走 `O(深度×3)`；`#` 最多 2 个 | 3.3 |
| 一条消息怎么保证不丢 | durable queue + persistent message + publisher confirm +（quorum）多数派落盘 + 消费端手动 ack | 第九章 |
| 消费者挂了消息会不会丢 | unacked 消息留在队列，连接断开后自动 requeue，`redelivered=true` | 4.5、9.5 |
| 消费太慢会不会把 broker 压垮 | 四层背压：credit flow、limiter/prefetch、队列 unsent 上限、内存/磁盘告警 | 第十章 |
| 队列积压几百万条会 OOM 吗 | 消息落段文件，内存只留索引与热数据；`vm_memory_high_watermark=0.6` 触发分页与阻塞 | 5.7、10.5 |
| 单机队列太多会不会撑不住 | 每队列一进程；进程数 ≈ 队列数，靠 Erlang 轻量进程撑到数十万 | 1.4、11.4 |
| 主机挂了队列还能用吗 | classic 不可用（数据在本机）；quorum 走 Raft 重新选主；stream 走 osiris 副本 | 第六章、第八章 |
| 怎么做到"至少一次" | 手动 ack + 失败 nack/reject requeue + quorum delivery-limit 兜底 | 9.5、9.6 |
| 怎么避免重复消费 | broker 不提供去重；应用侧幂等键 + 去重表；AMQP 1.0 `message-id` 可作键 | 9.8 |
| 毒消息一直重投怎么办 | `x-delivery-limit`（默认 20）→ 死信交换机 → DLX 队列 | 6.6、9.6 |
| 想重放历史消息 | 用 stream（日志型队列），按 offset/timestamp 重读 | 第七章 |
| 消息过期、队列过期 | `x-message-ttl`、`x-expires`、`x-max-length`、overflow 策略 | 4.6 |
| 多消费者怎么分摊 | 同一队列多消费者竞争（round-robin + prefetch）；SAC 保证单活 | 4.5 |
| 怎么在不重启的情况下改参数 | policy（按名字正则批量套用）；runtime parameter；feature flag | 11.2、8.6 |
| 怎么滚动升级不中断 | feature flags：节点全支持后自动启用；4.x 内小版本可混跑 | 8.6 |

## 1.6 版本演进：3.x → 4.4 的三次结构性重构

写作时（2026 年 12 月）的版本格局：3.13 已是上一代 LTS 线；4.x 为活跃主线，**4.1.0（2025-04-15）→ 4.2.0（2025-10-27）→ 4.3.0（2026-04-23）→ 4.4.0（2026-10-19）→ 4.4.1（2026-11-16）**（日期取自 GitHub Releases API 实测）。

| 版本 | 时间 | 一句话主题 |
|---|---|---|
| 3.13 | 2024-02 | 经典队列 v2 成为新队列默认；Khepri 技术预览；AMQP 1.0 以插件形式提供 |
| 4.0 | 2024-09 | **AMQP 1.0 进入内核**；镜像队列移除；quorum queue v4 命令；消息容器磁盘格式 v1；classic 支持 leader locator |
| 4.1 | 2025-04 | quorum 读路径下放到 channel（吞吐/并行提升）；AMQP 1.0 过滤器表达式初版；`rabbitmqadmin` v2；认证前 `frame_max` 4096→8192 |
| 4.2 | 2025-10 | **新集群默认 Khepri**；stream 支持 SQL 式过滤；AMQP 1.0 Direct Reply-To；消息拦截器；local shovel |
| 4.3 | 2026-04 | 元数据收敛到 Khepri；CQv1 移除、`cluster_partition_handling` 失效；quorum 状态机 v8（严格优先级、延迟重试、快照节流、内存减半）；`delivery-limit` 改按 `delivery-count` 计 |
| 4.4（本文基线） | 2026-10 | quorum 支持 `x-opt-delivery-time` 延迟消息；共享消息存储 v2 格式 `.sqs`；STOMP 成为独立协议；AMQP 1.0 容器 ID 独占连接 |

### 1.6.1 三次结构性重构（源码实证）

**第一次：协议与队列解耦（4.0）**。`rabbit_queue_type` 定义了一套"状态化投递"API（`consume/3`、`deliver/4`、`settle/5`、`credit/6`），classic/quorum/stream 各自实现；AMQP 1.0 的 session 直接调用它，0-9-1 的 channel 也调用它。4.0 的特性开关描述把这次重构的四件事写得很清楚：*credit API v2、cancel API v2、更紧凑的 quorum 命令（v4）、AMQP 1.0 磁盘消息容器格式 v1、classic 队列的 leader locator*（`rabbit_core_ff.erl:191-207`）。

**第二次：元数据从 Mnesia 迁到 Khepri（4.2 默认，4.3 收敛）**。Khepri 是"树形 KV + Raft"，把"表 + 行"换成"路径 + 节点"，天然支持前缀遍历与 watch。迁移通过特性开关 `khepri_db` 完成（`rabbit_core_ff.erl:147-166`），其 `enable` 回调会做一次性的 `mnesia_to_khepri` 数据搬迁。本快照里 `metadata_store` 已没有"Mnesia/Khepri 二选一"的配置，只剩 `metadata_store.khepri.*`（`priv/schema/rabbit.schema:427`），Mnesia 代码仅存于迁移器（`rabbit_db_*_m2k_converter`）与兼容壳（`rabbit_mnesia.erl`，仅 175 行）。

**第三次：经典队列的存储重写（CQv2，最终只剩 v2）**。本快照中 `x-queue-version` 只接受 `2`，其他值直接报 `unsupported queue version`（`rabbit_amqqueue.erl:1272-1283`）。CQv1 的"alpha/beta/gamma/delta 五段式队列 + 每 vhost 共享索引"彻底消失，取而代之的是"每队列独立段文件 + 共享大消息存储"（第五章）。

> ⚠️ 与旧资料不符：网上大量文章仍在讲 `ha-mode`、`ha-sync-mode`、镜像队列、`x-queue-version=1`、`cluster_partition_handling`。这些在 4.x 主线已移除或不再生效；`rabbit_classic_queue:capabilities/0` 明确把 `ha-mode`、`ha-params`、`ha-sync-mode`、`queue-mode` 列为"不支持的策略"（`rabbit_classic_queue.erl:641-660`）。

## 1.7 全文章节地图

- **第二章 协议层**：AMQP 0-9-1 的帧与 channel 进程模型、AMQP 1.0 的 session/link/credit、双协议如何共用一套队列 API。
- **第三章 路由层**：exchange 与 binding 的存储、topic trie 的 ETS 投影实现、direct/fanout 的 O(1) 匹配、不可路由消息的处置。
- **第四章 队列模型**：三种队列的能力矩阵、消息容器 `mc`、消息状态机、消费语义（ack/prefetch/SAC/优先级）、TTL/死信/溢出。
- **第五章 经典队列存储**：队列进程与 backing queue、CQv2 索引与段文件、共享消息存储与 GC、刷盘与确认、恢复流程、分页。
- **第六章 仲裁队列与 Raft**：ra 的日志/快照/成员变更、`rabbit_fifo` 状态机、快照策略、死信分离机器、少数派不可写。
- **第七章 Stream**：osiris 的段日志与副本、位点跟踪、super stream、过滤、与 Kafka 的对照。
- **第八章 元数据与集群**：Khepri 树与 projection、feature flag 滚动升级、队列归属与分区语义。
- **第九章 可靠性（重点）**：三段合同、confirm 的 per-queue 语义、持久化三层、重投与死信、顺序边界、幂等模板、配置清单。
- **第十章 流控与背压**：四层背压逐层拆解，解释"为什么积压不会 OOM"。
- **第十一章 扩展与运维**：boot step 与插件注册表、policy、管理面、指标、故障模式。
- **第十二章 贯通视图与附录**：一条消息的一生、选型决策树、参数速查、源码导航、与 Kafka/RocketMQ/Pulsar 对比。

---

# 二、协议层：AMQP 0-9-1 与 AMQP 1.0 如何共用一套内核

> 本章对应源码：`deps/rabbit_common/src/rabbit_binary_{generator,parser}.erl`、`deps/rabbit/src/rabbit_reader.erl`、`rabbit_channel.erl`、`rabbit_amqp_reader.erl`、`rabbit_amqp_session.erl`、`mc.erl`、`rabbit_queue_type.erl`。

## 2.1 先说白话：协议在 RabbitMQ 里到底管什么

很多资料把 AMQP 讲成"一套 API 规范"，这在客户端视角没错，但在 broker 视角，协议只干三件事：

1. **把字节流切成有意义的命令**（帧解析）；
2. **维护"会话"的状态机**（谁在哪个 channel 上开了什么消费者、欠了多少条未确认）；
3. **把命令翻译成对队列的调用**（publish → 路由 → 入队；ack → 从 unacked 移除）。

RabbitMQ 的架构之所以在 4.0 做了一次大手术，就是因为第 3 件事过去被两套协议各写了一遍：0-9-1 的 `rabbit_channel` 直接调 `rabbit_amqqueue`，AMQP 1.0 的插件又写了一套。两套语义稍有偏差，就会出现"同一个队列，0-9-1 客户端看到 10 条，1.0 客户端看到 9 条"这类见鬼的 bug。4.0 之后，第 3 件事收敛成 `rabbit_queue_type` 一套 API，协议层退化为"翻译器"。

## 2.2 AMQP 0-9-1 的数据模型

```
Connection（一条 TCP，一个 rabbit_reader 进程，心跳 60s）
└── Channel 1..N（逻辑复用，channel_max 默认 256；每 channel 一个 rabbit_channel 进程）
    ├── exchange.declare / queue.declare / queue.bind   （声明拓扑）
    ├── basic.publish  →  exchange  →  binding  →  queue
    ├── basic.consume / basic.get                        （订阅/拉取）
    └── basic.ack / basic.nack / basic.reject            （确认）
```

四个核心概念：

- **virtual host（vhost）**：命名空间与权限边界。exchange、queue、binding、policy 都归属于某个 vhost；连接在握手时选定 vhost，之后所有名字都在该 vhost 内解析。
- **exchange**：只做路由，不存消息。收到消息后按类型与 binding 计算目标队列列表，然后**把消息复制给每个目标队列**（AMQP 0-9-1 语义是"每个队列一份"）。
- **queue**：唯一存消息的地方。有 durable（元数据持久化）、exclusive（仅创建连接可见）、auto-delete（最后一个消费者断开后删除）三个正交属性。
- **binding**：exchange → queue（或 exchange → exchange）的一条路由规则，带一个 routing key 和可选的 arguments。

**channel 是并发与隔离的单位**：同一个 channel 上的命令严格有序；不同 channel 之间没有顺序保证。因此"顺序消费"的正确做法是单队列 + 单消费者（或 SAC），而不是"单 channel 多消费者"。

## 2.3 帧格式：一条消息在网络上的样子

AMQP 0-9-1 的帧结构极简（`rabbit_binary_generator.erl:33-70`）：

```
 0      1         3         7                        size+7    size+8
 +------+---------+---------+ +-------------+       +-----------+
 | type | channel |  size   | |   payload   |       | 0xCE(end) |
 +------+---------+---------+ +-------------+       +-----------+
   octet    short     long        size octets          octet
```

- `type`：1=method，2=content header，3=content body，8=heartbeat；
- `channel`：0 表示连接级（connection.* 方法），1..channel_max 表示 channel 级；
- `size` 上限由握手协商的 `frame_max` 决定，服务端默认 **131072**（`deps/rabbit/Makefile:23`）。

一条 `basic.publish` 在线上是 **三类帧的组合**：

```
METHOD  basic.publish(exchange, routing_key, mandatory, immediate)
HEADER  class=60, weight=0, body_size=N, property_flags, properties...
BODY    ...（按 frame_max 切成多个 body 帧）
```

这一设计的关键后果：**协议层天然支持"边收边处理"**。reader 收到 HEADER 后知道 `body_size`，随后按 `frame_max` 分片接收 body，拼够长度就交给 channel；因此一条大消息在解析期会在内存中占用与 body 等量的空间——这也是为什么 `max_message_size` 必须有硬上限（默认 16 MiB，`Makefile:109`），超过直接以 `frame_error` 断开。真正的"落盘"发生在队列层，而不是协议层。

心跳帧是零载荷的 type=8 帧，双向发送，默认 60 秒（`Makefile:29`）。心跳不是"保活探测"，而是"我还在处理"的信号：如果两倍心跳周期内没收到任何帧，连接被判死。这就是为什么长时间 GC 或阻塞的客户端会被 broker 踢掉。

## 2.4 连接进程：rabbit_reader 的职责清单

`rabbit_reader` 是每条 0-9-1 连接的"主进程"，也是 Erlang 特殊进程（不是 gen_server，自己实现 `mainloop/4`）。源码开头的注释把职责列得很清楚（`rabbit_reader.erl:16-33`）：

```
 * Performing protocol handshake
 * Parsing incoming data and dispatching protocol methods
 * Authenticating clients (with the help of authentication backends)
 * Enforcing TCP backpressure (throttling clients)
 * Enforcing connection limits, e.g. channel_max
 * Channel management
 * Setting up heartbeater and alarm notifications
 * Emitting connection and network activity metric events
 * Gracefully handling client disconnects, channel termination, etc
```

三个值得注意的实现细节：

**（1）接收循环是"攒批 + 惰性解析"**。`recvloop` 先 `recv` 一块数据，累加到缓冲区后交给 `rabbit_command_assembler` 解析出完整的 method/header/body 单元，再分派。这样避免每个小帧一次系统调用。

**（2）协议协商在同一个端口完成**。`rabbit_reader` 的 `#v1{}` 记录里有一个 `helper_sup` 字段，注释写明它可能是"AMQP 0-9-1 与 1.0 两个辅助监督者（版本协商前），或协商后的单个"（`rabbit_reader.erl:74-80`）。也就是说，5672 端口先读协议头：`AMQP\x00\x00\x09\x01` 走 0-9-1，`AMQP\x00\x01\x00\x00` 走 1.0，之后才创建对应协议的会话进程。这让客户端不需要为不同协议配不同端口。

**（3）连接级背压是"停读"而不是"丢包"**。当内存告警或某个 channel 被阻塞时，reader 可以停止从 socket 读取（`{block, Reason}` 状态），TCP 窗口自然收缩，发送方被内核阻塞。同时如果客户端声明了 `connection.blocked` capability，broker 会主动发 `connection.blocked` 通知（`rabbit_reader.erl:727-740`）。这是"礼貌的背压"：客户端库可以据此暂停发布，而不是干等超时。

## 2.5 channel 进程：语义真正发生的地方

`rabbit_channel`（3083 行）是 0-9-1 语义的核心。它维护：

- `queue_states`：本 channel 与各队列之间"消费者/信用"的本地状态（`rabbit_queue_type:state()`）；
- `unconfirmed`：`rabbit_confirms` 结构，记录每个发布序号还被哪些队列欠着确认；
- `tx`：事务模式（`tx.select`）；
- `confirm_enabled`：发布确认模式（`confirm.select`）；
- `consumers`：本 channel 上所有消费者（tag → 队列/参数）。

发布路径的关键顺序在 `deliver_to_queues/3`（`rabbit_channel.erl:2255-2275`）：

```erlang
case rabbit_queue_type:deliver(Qs, Message, Options, QueueStates0) of
    {ok, QueueStates, Actions} ->
        %% NB: the order here is important since basic.returns must be
        %% sent before confirms.
        ok = process_routing_mandatory(Mandatory, RoutedToQueues, Message, XName, State0),
        MsgSeqNo = maps:get(correlation, Options, undefined),
        State1 = process_routing_confirm(MsgSeqNo, QueueNames, XName, State0),
        %% Actions must be processed after registering confirms as actions may
        %% contain rejections of publishes
        State = handle_queue_actions(Actions, State1#ch{queue_states = QueueStates}),
```

这段代码浓缩了三个设计决定：

1. **先路由、再登记确认**。`process_routing_confirm` 把"这条消息欠哪些队列一个确认"记下来；后续每个队列完成持久化会回一个 `{confirm, SeqNo, QPid}` 事件，全部到齐才给客户端发 `basic.ack`。
2. **`basic.return` 必须先于 `basic.ack`**。注释直说"顺序很重要"——mandatory 消息不可路由时，客户端要先收到退回，再收到确认，否则客户端状态机会错乱。
3. **队列可以"拒绝"发布**。`Actions` 里可能带 `{rejected, ...}`（例如 quorum 队列超长且 overflow=reject-publish），此时 channel 会对该序号发 `basic.nack`。所以 **publisher confirm 不只有 ack，还有 nack**。

## 2.6 AMQP 1.0：从插件到内核

AMQP 1.0 与 0-9-1 不是"版本升级"，而是**两种不同的协议**：1.0 没有 exchange/queue 的概念，只有 **node（source/target）+ link + session**；消息是自描述的（header/properties/application-properties/message-annotations/body/footer），投递状态用 **delivery state**（accepted/rejected/released/modified）表达。

RabbitMQ 的映射方式：

| AMQP 1.0 概念 | RabbitMQ 中的对应物 |
|---|---|
| connection | `rabbit_amqp_reader` 进程 |
| session | `rabbit_amqp_session` 进程（每 session 一个） |
| link（sender/receiver） | 一个消费者或一个发布者；receiver 对应"从队列/stream 读"，sender 对应"发到 exchange/queue" |
| link credit | 消费者信用，直接映射到队列的 `credit/6` |
| delivery state | ack/nack/reject/requeue 的语义包装 |
| message annotations | `mc` 容器里的 annotations（可跨协议保留） |
| filter（properties/application-properties/SQL） | stream 的服务端过滤（4.1/4.2） |

`rabbit_amqp_session` 有 4422 行，是本快照中最大的单个模块。它的复杂度主要来自 **link credit 与 session flow control 的交互**，源码里有一段非常坦诚的设计注释（`rabbit_amqp_session.erl:41-60`）：

```
%% This is the link credit that we grant to sending clients.
%% ... Default soft limits / credits in deps/rabbit/Makefile are:
%% 32 for quorum queues
%% 256 for streams
%% 400 for classic queues
%% ...
%% We choose a default of 170 because 170 x 1.5 = 255 which is still below
%% DEFAULT_MAX_QUEUE_CREDIT of 256.
%% We use "x 1.5" ... because we grant 170 new credit half way through leading to
%% maximum 85 + 170 = 255 unconfirmed in-flight messages ...
%% By staying below DEFAULT_MAX_QUEUE_CREDIT, we avoid situations where a single
%% client is able to enqueue faster to a quorum queue than to consume from it.
```

这段话解释了一个容易被忽略的设计目标：**AMQP 1.0 的入站信用必须小于目标队列的出站信用**，否则一个 1.0 发布者可以瞬间把 quorum 队列灌满，而队列每条消息都要 fsync，最终形成"入队比消费快"的雪崩。170 这个看似随意的数字，是 256 × (1/1.5) 倒推出来的。

三个硬编码上限（同一处）：

- `DEFAULT_MAX_LINK_CREDIT = 170`：给发送方 link 的信用；
- `DEFAULT_MAX_QUEUE_CREDIT = 256`：session 进程最多向队列预取多少条未确认消息；
- `DEFAULT_MAX_INCOMING_WINDOW = 400`：session 级入站窗口（1.0 规范里的 flow control）。

## 2.7 双协议统一的关键：mc 消息容器

如果没有 `mc`，AMQP 1.0 的消息要在入队时转成 0-9-1 的 `#content{}`，出队时再转回去，字段必然丢。RabbitMQ 的做法是：**内部统一用 AMQP 1.0 的消息格式存储**，`mc` 是这层抽象的门面（`mc.erl:8-70`）。

```erlang
-record(mc, {protocol :: protocol(),        %% mc_amqp | mc_amqpl
             data :: proto_state(),          %% 协议相关的原始数据
             annotations = #{} :: annotations()}).  %% broker 自己加的注解
```

- `mc_amqp`：AMQP 1.0 原生格式（section 列表）；
- `mc_amqpl`：AMQP 0-9-1 的 content 格式，用 `mc_compat` 桥接；
- 公共 API：`routing_keys/1`、`exchange/1`、`is_persistent/1`、`ttl/1`、`record_death/3`（记录死信历史）、`convert/2`（跨协议转换）。

`record_death/3` 值得单独提：每次死信都会往 `x-death` 注解里追加一条记录（原因、原队列、时间、次数），且 `is_death_cycle/2` 会检测"死信循环"（A 死信到 B，B 又死信回 A），避免无限循环。这是 0-9-1 时代就有的 `x-death` 头在 1.0 容器里的延续。

## 2.8 队列类型 API：协议层与存储层的契约

`rabbit_queue_type` 是本快照中最重要的"接口层"。它把不同队列的差异收敛成一组函数（`rabbit_queue_type.erl:33-72`）：

```erlang
%% stateful client API（有状态投递，AMQP 1.0 主用）
new/2, consume/3, cancel/3, handle_down/4, handle_event/3,
deliver/4, settle/5, credit/6, assign_deferred/4, dequeue/5, fold_state/3
```

- `deliver/4`：把一批消息投给队列（"发布"）；
- `consume/3`：在队列上建立消费者；
- `settle/5`：确认/拒绝/释放（对应 0-9-1 的 ack/nack/reject 与 1.0 的 accepted/rejected/released/modified）；
- `credit/6`：调整消费者信用（1.0 的 link credit、0-9-1 的 prefetch 都归一到此）；
- `capabilities/0`：声明本队列类型支持哪些策略与参数（第三章会用到）。

两个细节说明这套抽象做得多细：

1. **能力矩阵是运行时数据**。`rabbit_classic_queue:capabilities/0` 返回 `#{unsupported_policies => [...]}`，策略引擎据此拒绝把 `delivery-limit` 套到 classic 队列上，而不是"套上去但静默无效"。
2. **兼容性靠特性开关**。`rabbit_classic_queue:settle/5` 里判断 `rabbit_feature_flags:is_enabled('rabbitmq_4.3.0')`，决定走新命令还是兼容路径（`rabbit_classic_queue.erl:341-345`）。这是 4.x 滚动升级的标准写法：新旧节点混跑时，同一份代码按特性开关走不同分支。

## 2.9 其他协议：为什么 MQTT/STOMP 各有一套 reader

MQTT、STOMP、stream 协议都不是 AMQP 的子集，各自有独立的 reader 与语义映射：

- **MQTT**：topic → exchange（`amq.topic` 或配置的 exchange），QoS 0/1/2 映射到不同的确认强度；遗嘱消息、保留消息、会话持久化都有专门实现。
- **STOMP**：4.4 起成为独立协议（不再构建在 0-9-1 之上），`destination` 直接映射到队列或 exchange。
- **stream 协议**：二进制协议，专为高吞吐追加/读取设计，consumer group 与 offset 语义独立于 AMQP。

它们共享的是**队列类型层**与**元数据层**，不共享协议解析。这是"协议是外壳"的直接体现。

## 本章小结

- AMQP 0-9-1 的核心是 **connection/channel 两级复用**：channel 是并发单位，也是语义边界；每 channel 一个进程，保证 channel 内命令有序。
- 帧格式决定了 RabbitMQ 能流式处理大消息：method/header/body 分离，`frame_max` 默认 128 KiB，`max_message_size` 默认 16 MiB 是硬上限。
- 发布路径的三个顺序（路由 → 登记 confirm → 处理队列动作，且 return 先于 ack）解释了 publisher confirm 的真实语义：**confirm 是"所有目标队列都接手了"，不是"broker 收到了"**。
- AMQP 1.0 在 4.0 进入内核，通过 session/link/credit 表达流控；link credit 170 的设计目标是与队列信用 256 对齐，防止单客户端灌爆队列。
- `mc` 让两种协议共享同一种内部消息格式，`rabbit_queue_type` 让两种协议共享同一套队列操作。这两层抽象是 4.x 最重要的架构资产。

---

# 三、路由层：Exchange、Binding 与匹配算法

> 本章对应源码：`deps/rabbit/src/rabbit_exchange*.erl`、`rabbit_db_binding.erl`、`rabbit_db_topic_exchange.erl`、`rabbit_router.erl`。

## 3.1 先说白话：路由为什么必须发生在 broker

在 Kafka 里，"一条消息去哪个分区"由生产者算，消费者组自己协商读哪个分区；broker 不知道"谁关心什么"。RabbitMQ 反过来：生产者只说"发到 `order.events` 这个 exchange，routing key 是 `order.created.cn`"，broker 查 binding 表，算出"要投给 queue A、B、C"。消费者只需要声明"我要 queue A"。

这个选择带来三个直接后果：

1. **拓扑变更不需要改客户端**。运维上加一个队列、绑一条规则，新消费者立刻能收到消息；Kafka 里则要新建 topic 或改分区策略。
2. **路由表是热数据**。每次发布都要查 binding，所以 binding 必须常驻内存、查询必须是 O(1) 级别——这决定了第三章后半部分的所有实现细节。
3. **扇出在 broker 内放大**。一条消息绑了 100 个队列，broker 要写 100 份（classic）或 100 次 Raft append（quorum）。路由的代价不在匹配，而在"复制"。

## 3.2 四种内置 exchange

| 类型 | 匹配规则 | 复杂度 | 典型用途 |
|---|---|---|---|
| `direct` | routing key 完全相等 | O(1)/key（ETS 精确查找） | 按业务事件名分发 |
| `fanout` | 忽略 key，投给所有绑定队列 | O(1) + O(目标数) | 广播、通知 |
| `topic` | 按 `.` 分段，`*` 匹配一段，`#` 匹配零或多段 | O(深度×3 + 命中数) | 按层级订阅（`order.*.cn`） |
| `headers` | 按消息 headers 的键值匹配（`x-match=all/any`） | O(绑定数) | 多维属性路由（少用，性能差） |

插件还可注册新类型：`x-consistent-hash`（一致性哈希，用于分区）、`x-delayed-message`（延迟投递）、`x-random`、`x-modulus-hash`、`x-jms-topic` 等。exchange 类型通过 `rabbit_registry` 注册（`rabbit_exchange_type_direct.erl:19-24` 的 boot step），核心代码完全不感知具体类型。

**exchange 本身不存消息**，它只实现 `route/3` 回调：

```erlang
%% rabbit_exchange_type_direct.erl:37-39
route(#exchange{name = Name}, Msg, _Opts) ->
    Routes = mc:routing_keys(Msg),
    rabbit_db_binding:match_routing_key(Name, Routes).
```

注意 `mc:routing_keys(Msg)` 返回的是**列表**：AMQP 1.0 的一条消息可以带多个 routing key（`x-cc`/`x-bcc` 或 1.0 的 `to` + 注解），0-9-1 则永远只有一个。这是 4.x 路由层为双协议做的一处适配。

## 3.3 binding 存在哪：Khepri 树 + ETS 投影

binding 是"配置"，必须持久化、必须集群一致，所以它存在 **Khepri**（第八章详述）里，路径是：

```
/rabbitmq/vhosts/<vhost>/exchanges/<exchange>/bindings/<kind>/<destination>/<routing_key>
```

（`?RABBITMQ_KHEPRI_ROUTE_PATH`，`include/rabbit_khepri.hrl:67-69`。注意它挂在源 exchange 下，**删 exchange 会连带删掉所有绑定**，不需要应用层清理。）

但**路由是热路径**，不可能每次发布都去 Raft 读一次。RabbitMQ 的解法是 **projection（投影）**：Khepri 在应用树变更的同时，把数据同步写进本地的 ETS 表；读路径只查 ETS，Khepri 只在缓存未命中或事务内读时兜底。

`rabbit_db_binding` 里定义了三张投影（`rabbit_db_binding.erl:50-52`）：

```erlang
-define(KHEPRI_BINDINGS_PROJECTION, rabbit_khepri_binding).
-define(KHEPRI_ROUTE_BY_SOURCE_KEY_PROJECTION, rabbit_khepri_route_by_source_key).
-define(KHEPRI_ROUTE_BY_SOURCE_PROJECTION, rabbit_khepri_route_by_source).
```

对应两种查询：

```erlang
%% direct：按 {exchange, routing_key} 精确查
match_routing_key(Src, RoutingKeys) ->
    lists:foldl(fun(RK, Acc) ->
        try Dst = ets:lookup_element(?KHEPRI_ROUTE_BY_SOURCE_KEY_PROJECTION,
                                     {Src, RK}, #index_route.destination),
            Dst ++ Acc
        catch _:_:_ -> Acc end
    end, [], RoutingKeys).

%% fanout：按 exchange 查全部目标（'_' 是通配）
match_routing_key(Src, ['_']) ->
    ets:lookup_element(?KHEPRI_ROUTE_BY_SOURCE_PROJECTION, Src,
                       #route_by_source.destination, [])
```

（`rabbit_db_binding.erl:662-679`，为便于阅读做了简化。）

这两条路径都是 **ETS 精确查找**，与 binding 总数无关。所以 direct 与 fanout 的路由成本是 O(1)（加上目标队列数的复制成本），不会因为 binding 有十万条而变慢。

## 3.4 topic 路由：双 ETS 表的 trie

topic 是唯一需要"逐段匹配"的类型，也是 4.x 路由层改动最大的地方。旧实现（v3）基于"按前缀逐条比对"，binding 数量一多，单次路由就要遍历大量无关绑定。新实现（v4/v5 投影）是**两张 ETS 表上的 trie**（`rabbit_db_topic_exchange.erl:96-118` 的注释）：

```
1. Trie edges table (set): {Key, ChildNodeId, ChildCount}
   Key = {XSrc, ParentNodeId, Word}
   Navigation: ets:lookup_element/4 for O(1) edge traversal.

2. Leaf bindings table (ordered_set): {{NodeId, BindingKey, Dest}}
   Collection: ets:next/2 probes for fanout 0-2 (fast path), then
   ets:select/2 with a partially bound key for fanout > 2 ...

Routing walks the trie (branching on literal word, "*", "#") then collects
destinations from the bindings table at each matching leaf.
This is O(depth * 3) for the trie walk, plus O(log N) per leaf for fanout 0-2,
or O(log N + F) per leaf for leaf fanout F > 2.
```

三个设计点值得展开：

**（1）为什么是 `深度 × 3`**。每个路由 key 词（word）在 trie 节点上最多匹配三条边：字面量、`*`、`#`。所以匹配成本只与 routing key 的段数有关，与 binding 总数无关。`order.created.cn` 是 3 段，最多 9 次 ETS 查找。

**（2）`#` 的爆炸问题被两层限制掐住**。`#` 可以匹配"零或多段"，两个 `#` 就会让状态空间组合爆炸。RabbitMQ 的处理很硬核：

- **绑定声明时就限制 `#` 最多 2 个**（`rabbit_exchange_type_topic.erl:27-30`，`MAX_HASH_WILDCARDS = 2`），超过直接 `binding_invalid`。注释解释了原因：MQTTv5 的 topic filter 最多允许一个 `#`，多出来的纯属给匹配器添乱。
- **匹配时对"走过 2 个 `#` 之后的状态"做记忆化**（`trie_match/8` 的 `Seen` 集合），避免对同一 `{node, 剩余词}` 重复展开。

**（3）v3 到 v5 是"投影版本"，不是"数据版本"**。`rabbit_khepri:get_effective_topic_binding_projection_version/0` 返回 3/4/5，分别对应不同的 trie 布局（v4 根节点是 `root`，v5 根节点是 `{root, XSrc}`，为了支持按 exchange 隔离）。版本由特性开关 `topic_binding_projection_v4/v5` 控制（`rabbit_core_ff.erl:236-266`），升级过程中旧投影继续可用，迁移完成后切新投影。这是"在线改数据结构"的标准手法。

## 3.5 不可路由的消息去哪了

一次发布算出目标队列为空，有三种归宿：

1. **静默丢弃**（默认）：计数 `messages_unroutable_dropped`，消息消失。
2. **`mandatory=true` + `basic.return`**：把消息退回给发布者（含 reply_code/reply_text），再发 confirm。这是 RPC 模式（Direct Reply-To）依赖的机制。
3. **alternate-exchange（AE）**：exchange 声明时指定 `alternate-exchange`，不可路由的消息转投 AE，常用来做"未匹配消息"的兜底队列。

`deliver_to_queues` 的第一个子句专门优化了"无绑定"场景（`rabbit_channel.erl:2237-2245`）：如果 `mandatory=false` 且目标为空，直接记指标返回，不进入任何队列调用。这条快路径对"大量发布到无消费者 exchange"的场景很关键。

## 3.6 路由的成本模型：匹配很便宜，复制很贵

把第三章的数字放在一起，可以得到一个反直觉的结论：

| 环节 | 成本 | 说明 |
|---|---|---|
| binding 查找（direct/fanout） | O(1) ETS | 与 binding 数无关 |
| topic 匹配 | O(段数×3 + 命中数) | 与 binding 总数无关，与 `#` 个数强相关 |
| 消息复制到 N 个 classic 队列 | O(N) 次写入 + N 份磁盘写 | 真正的大头 |
| 复制到 N 个 quorum 队列 | O(N) 次 Raft append（每次多数派 fsync） | 成本最高 |
| 复制到 N 个 stream | O(N) 次 osiris append（可批量） | 相对便宜 |

所以"一条消息发给 50 个队列"的真正代价，不在路由表查找，而在 **50 次持久化**。这也是为什么"用 fanout 广播给几百个队列"在 RabbitMQ 里是反模式：应该用一个队列 + 多个消费者，或者用 stream + 多 consumer group。

另一个常被忽略的成本是 **binding 数量对元数据的影响**：每条 binding 是 Khepri 树上的一个节点，会参与 Raft 复制与快照。几十万条 binding 会让元数据存储的写入与恢复变慢（虽然不影响路由查找）。实践中建议把 binding 控制在"万"级别，超出时考虑用 routing key 前缀 + 单个 topic binding 收敛。

## 本章小结

- 路由发生在 broker 的 channel 进程内，exchange 只实现 `route/3`，四种内置类型 + 插件类型通过 `rabbit_registry` 注册。
- binding 存在 Khepri，但读路径走 ETS 投影：direct 用 `{exchange, key}` 精确查，fanout 用 exchange 查全量，都是 O(1)。
- topic 用双 ETS 表 trie：走 `O(段数×3)`，`#` 最多 2 个且带状态记忆化，binding 总量不影响单次匹配。
- 不可路由消息有三条出路：丢弃、`mandatory` 退回、alternate-exchange 兜底；`basic.return` 必须先于 `basic.ack`。
- 路由的真实成本是"复制到 N 个队列"，不是"匹配"。广播型拓扑应优先考虑 stream 或多消费者，而不是 fanout 到大量队列。

---

# 四、队列模型：三种队列、一种消息状态机

> 本章对应源码：`deps/rabbit/src/rabbit_queue_type.erl`、`rabbit_amqqueue.erl`、`rabbit_classic_queue.erl`、`rabbit_quorum_queue.erl`、`rabbit_stream_queue.erl`、`rabbit_queue_consumers.erl`、`mc.erl`。

## 4.1 三种队列：同一套语义，三种落地方式

RabbitMQ 4.x 提供三种队列类型，声明时用 `x-queue-type` 指定：

```java
channel.queueDeclare("orders", true, false, false,
    Map.of("x-queue-type", "quorum"));
```

它们共享 AMQP 语义（ack、prefetch、TTL、死信），但持久化与复制模型完全不同：

| 维度 | classic | quorum | stream |
|---|---|---|---|
| 默认类型 | ✅（未指定时） | 需显式声明 | 需显式声明 |
| 持久化 | 每队列段文件 + 可选共享存储 | Raft 日志（每队列一个 Raft 组） | osiris 段日志 |
| 复制 | 无（单节点） | Raft 多数派 | osiris 副本（多数派确认） |
| 消费模型 | 破坏性消费（ack 即删） | 破坏性消费 | 非破坏性（offset 可重读） |
| 消息保留 | 消费即删 / TTL / max-length | 消费即删 / TTL / max-length | 按 retention（max-age/max-length-bytes） |
| 单队列吞吐 | 高（单机磁盘） | 中（每次 append 要多数派 fsync） | 很高（批量追加、顺序读） |
| 队列数上限 | 很高（每队列一进程，可数十万） | 较低（每队列一组 Raft 进程 + 日志） | 低（每 stream 一组副本） |
| 顺序性 | 单消费者有序 | 单消费者有序 | 按 offset 严格有序 |
| 典型场景 | 普通业务队列、RPC、大量低流量队列 | 需要高可用的关键业务 | 事件溯源、重放、大吞吐 |

能力矩阵不是文档写死的，而是代码里声明的（`capabilities/0` 的 `unsupported_policies`）：

- classic 不支持 `delivery-limit`、`dead-letter-strategy`、`max-in-memory-length/bytes`、`max-age`、`stream-max-segment-size-bytes`、`ha-*`、`queue-mode`（`rabbit_classic_queue.erl:641-660`）；
- quorum 不支持 `max-priority`、`queue-mode`、`ha-*`、`max-age`、`stream-*`（`rabbit_quorum_queue.erl:896-915`）；
- stream 不支持 `expires`、`message-ttl`、`dead-letter-exchange`、`max-length`、`max-priority`、`overflow`、`delivery-limit`、`ha-*`（`rabbit_stream_queue.erl:1528-1545`）。

这种"能力声明在代码里"的设计，让策略引擎可以在 `rabbitmqctl set_policy` 时就拒绝不兼容的组合，而不是等到运行时才发现"这个参数对这个队列无效"。

## 4.2 队列的元数据：一个 amqqueue 记录装下了什么

队列在元数据层是一条 `#amqqueue{}` 记录（`deps/rabbit/include/amqqueue.hrl` / `amqqueue_v2.hrl`，共 21 个字段）。与本文相关的字段如下（其余如 `slave_pids`、`gm_pids` 是镜像队列时代的遗留字段，保留是为了元数据兼容）：

```erlang
-record(amqqueue, {
    name,              %% #resource{virtual_host, queue, name}
    durable, auto_delete, exclusive_owner,
    arguments,         %% x-queue-type / x-max-length / x-dead-letter-exchange ...
    pid,               %% classic: 队列进程 pid；quorum: {RaName, LeaderNode}；stream: leader 的 osiris writer pid
    type,              %% rabbit_classic_queue | rabbit_quorum_queue | rabbit_stream_queue
    type_state,        %% 各类型私有状态（quorum 的成员列表、stream 的副本配置）
    policy, operator_policy, effective_policy_definition,
    decorators         %% federation/shovel 等装饰器
}).
```

三个设计点：

1. **`pid` 是多态的**。classic 队列的 `pid` 是本地队列进程；quorum 队列的 `pid` 是 `{RaName, LeaderNode}`（队列是一个 Raft 组，leader 在别的节点也能声明）；stream 的 `pid` 是 leader 节点上 osiris writer 的 pid。这解释了为什么 quorum/stream 队列可以在任意节点声明，而 classic 队列只能声明在接收请求的那个节点。
2. **`type_state` 是类型私有数据**，元数据层不解释它。quorum 在里面存成员 UID 列表，stream 在里面存 `nodes`/`leader_node`/`replica_nodes`。新增队列类型只需要扩展这个字段，不用改元数据表结构。
3. **`decorators`** 让 federation/shovel 能把"这个队列被谁消费"挂到队列记录上，而不需要额外表。

队列声明路径：`rabbit_amqqueue:with_or_die/2` → `rabbit_queue_type:declare/2` → 具体类型的 `declare/2` → 写元数据 + 启动进程/集群。声明是**幂等**的：已存在且参数等价则返回 `ok`，参数不等价则 `precondition_failed`（AMQP 的 `406`）。

## 4.3 消息在内部长什么样：mc 容器

消息进入 broker 后统一变成 `mc` 容器（第二章 2.7 节）。它的逻辑结构对应 AMQP 1.0 的 section：

```
header           : durable, priority, ttl, first-acquirer, delivery-count
delivery-annotations : 投递相关（redelivered 等）
message-annotations  : broker 加的注解（x-exchange, x-routing-keys, x-death, x-delay...）
properties       : message-id, correlation-id, timestamp, reply-to, content-type...
application-properties : 用户 headers（0-9-1 的 headers 表）
body             : 二进制（可以是 amqp-value / data / sequence）
footer           : 不常用
```

两个容易踩坑的点：

- **0-9-1 的 `headers` 表** 在内部映射到 `application-properties`，所以 `x-death`、`x-delay` 这类"框架头"和用户头混在一起；判断时要按前缀区分。
- **`delivery-count`** 是 1.0 的标准字段，0-9-1 没有。RabbitMQ 在 classic 队列里用 `#msg_status.delivery_count` 模拟（`rabbit_variable_queue.erl:211-222` 的注释："the latter keeps exact number of requeues per message ... meant to populate the AMQP 1.0 delivery-count header"）。quorum 队列则把它作为状态机的一部分精确维护。

## 4.4 消息状态机：ready → unacked → gone

一条消息在队列里的生命周期只有四个状态：

```
                 publish
                    │
                    ▼
              ┌──────────┐   deliver    ┌──────────┐   ack     ┌────────┐
              │  ready   │─────────────▶│ unacked  │──────────▶│ deleted│
              └──────────┘              └──────────┘           └────────┘
                    ▲                        │
                    │      nack/reject       │
                    └──────(requeue=true)────┘
                                             │
                                    reject(requeue=false)
                                    / TTL 过期 / 超长被挤掉
                                             ▼
                                      ┌────────────┐
                                      │ dead-letter │
                                      └────────────┘
```

- **ready**：可被投递。计数就是 `messages_ready`。
- **unacked**：已投给消费者、等待 ack。计数是 `messages_unacknowledged`。**连接断开时，该连接上所有 unacked 消息自动 requeue**（`redelivered=true`）。
- **deleted**：ack 后从队列移除；classic 队列里只是把索引项标记为删除，空间在段文件整段回收时释放（第五章）。
- **dead-letter**：满足死信条件时，被重新发布到 DLX（可能带 `x-death` 记录），原消息删除。

关键不变量：**`messages = messages_ready + messages_unacknowledged`**。管理界面上的这三个数来自队列进程的实时状态，不是采样估算。

## 4.5 消费语义：prefetch、ack、SAC 与优先级

**（1）prefetch（`basic.qos`）是消费者级的信用额度**。`basic.qos(prefetch_count=N)` 表示"这个 channel 上，每个消费者最多同时持有 N 条未 ack 的消息"。它不是限速，而是**窗口**：ack 一条，窗口滑一格，队列才能再投一条。

`global=true` 的语义在 4.x 已被弃用（`global_qos` 是 denied_by_default 的弃用特性），因为它让"channel 级配额"与"consumer 级配额"叠加，行为难以预测。**建议永远用 `global=false`**。

**（2）ack/nack/reject 的差别**：

| 方法 | 语义 | 是否支持批量 | 是否可 requeue |
|---|---|---|---|
| `basic.ack` | 确认成功 | 是（`multiple=true`） | — |
| `basic.nack` | 拒绝，可批量 | 是 | 是（`requeue` 参数） |
| `basic.reject` | 拒绝，单条 | 否 | 是 |

`nack(requeue=true)` 与 `reject(requeue=true)` 都会把消息放回队列头部（**不是尾部**），因此会破坏"先进先出"的相对顺序；quorum 队列 4.3 起 `delivery-limit` 按 `delivery-count` 计，**`basic.nack` 不再计入投递次数**，这一点在升级时极易踩坑（1.6.1 已标注）。

**（3）Single Active Consumer（SAC）**：队列参数 `x-single-active-consumer=true` 时，同一时刻只有一个消费者在收消息，其余处于待命；当前消费者断开或取消后，自动切换。它解决的是"多消费者无法保证顺序"的问题，代价是没有并行度。

**（4）消费者优先级**：`x-priority` 参数让高优先级消费者先拿消息（同一队列内），常用于"主备消费者"模式。实现上 `rabbit_queue_consumers` 按优先级维护消费者集合，只有最高优先级的活跃消费者参与投递。

**（5）独占与 auto-delete**：`exclusive=true` 的队列只对声明它的连接可见，连接断开即删除；`auto-delete=true` 的队列在最后一个消费者取消后删除。两者组合是"临时回复队列"的标准做法（Direct Reply-To 就是系统提供的免声明回复队列）。

## 4.6 TTL、长度限制、溢出与死信

这四组机制经常一起用，但语义完全不同：

| 机制 | 作用对象 | 触发条件 | 结果 |
|---|---|---|---|
| `x-message-ttl` | 消息 | 消息在队列中存活超过 TTL | 过期删除（可死信） |
| `x-expires` | 队列 | 队列未被使用超过时长 | 队列被删除 |
| `x-max-length` / `x-max-length-bytes` | 队列 | 长度/字节超限 | 按 `x-overflow` 处理 |
| `x-overflow` | 队列 | 超限时 | `drop-head`（默认，丢最老）/ `reject-publish`（拒新）/ `reject-publish-dlx` |
| `x-dead-letter-exchange` | 队列 | 消息被拒绝/过期/超长/超投递次数 | 转发到 DLX |

**TTL 的实现有两条路径**：队列头部的消息过期由队列进程定时扫描（`rabbit_amqqueue_process` 的 `expire` 消息），非头部消息过期是**惰性**的——直到它到达头部才判断。所以"设置了 TTL 但队列很长"时，中间的消息不会准时消失，这是设计上的取舍（避免每个消息一个定时器）。

**死信的四种触发**（`rabbit_dead_letter`）：`rejected`（reject/nack 且 requeue=false）、`expired`（TTL）、`maxlen`（被挤出）、`delivery_limit`（quorum 超过投递次数）。死信时会在 `x-death` 里追加一条 `{reason, queue, time, count}`，`count` 是同一原因重复的次数。

**`delivery-limit` 是 quorum 队列的"毒消息保险丝"**：默认 20（`rabbit_quorum_queue.erl:156`），一条消息被投递 20 次仍未 ack，就强制死信（或丢弃）。classic 队列没有这个机制，所以 classic 队列里的毒消息会无限重投——这是选择 classic 时必须知道的差别。

## 本章小结

- 三种队列共享 AMQP 语义，但持久化/复制模型完全不同；能力矩阵由各类型的 `capabilities/0` 声明，策略引擎据此校验。
- `#amqqueue{}` 的 `pid` 与 `type_state` 是多态的，这是"同一份元数据描述三种队列"的关键。
- 消息在内部统一为 `mc` 容器（AMQP 1.0 格式），0-9-1 的 headers 映射到 application-properties，`delivery-count` 是跨协议的关键字段。
- 消息只有 ready/unacked/deleted/dead-letter 四态，`messages = ready + unacked` 是硬不变量。
- prefetch 是窗口不是限速；`nack(requeue=true)` 会插回队头破坏顺序；SAC 用并行度换顺序；`delivery-limit` 只属于 quorum。

---

# 五、经典队列存储：CQv2 的段文件、索引与共享存储

> 本章对应源码：`deps/rabbit/src/rabbit_variable_queue.erl`（2124 行）、`rabbit_classic_queue_index_v2.erl`（1196 行）、`rabbit_classic_queue_store_v2.erl`（585 行）、`rabbit_msg_store.erl`（2828 行）、`rabbit_msg_store_gc.erl`。

## 5.1 先说白话：为什么经典队列要有两个存储

一条消息要落盘，需要记两样东西：**消息内容**（body + properties）和**它在队列中的位置**（顺序、是否已投递、是否已确认）。朴素做法是把两者写在一起，但会遇到两个问题：

1. **小消息太多**：每条消息几十字节，元数据比内容还大，逐条写文件浪费空间与 IO；
2. **同一条消息进多个队列**：fanout 到 10 个队列，内容要存 10 份，磁盘爆炸。

CQv2 的答案是**分离 + 分级**：

```
消息 < queue_index_embed_msgs_below（默认 4096 B）
    → 内容写进「每队列自己的段文件」(.qs)，索引写进「每队列的索引段」(.qi)
消息 ≥ 4096 B
    → 内容写进「每 vhost 共享的大消息存储」(.sqs/.rdq)，按 msg_id 引用计数去重
    → 索引仍然只记 msg_id + 位置
```

这个 4096 字节的阈值就是 `queue_index_embed_msgs_below`（`deps/rabbit/Makefile:32`），源码注释把两种路径写得很清楚（`rabbit_variable_queue.erl:48-60`）：

```
%% - size < qi_msgs_embed_below: the metadata is stored in
%%   rabbit_classic_queue_index_v2, while the content is stored in the
%%   per-queue rabbit_classic_queue_store_v2
%% - size >= qi_msgs_embed_below: the metadata is stored in
%%   rabbit_classic_queue_index_v2, while the content is stored in the
%%   per-vhost shared rabbit_msg_store
```

## 5.2 队列进程与 backing queue：状态机在哪

classic 队列的运行时是 `rabbit_amqqueue_process`（gen_server2），它持有：

- `consumers`：`rabbit_queue_consumers` 状态（谁在消费、prefetch、unacked）；
- `backing_queue`：固定为 `rabbit_variable_queue`（`Makefile:20` 的 `backing_queue_module`）；
- `backing_queue_state`：`#vqstate{}`，消息队列本体；
- `active_consumer`：独占消费者或 SAC 的当前活跃者。

`rabbit_variable_queue` 的 `#vqstate{}` 里，消息被拆成两段（`rabbit_variable_queue.erl:130-160`）：

```erlang
-record(vqstate, {
    q_head,             %% 队头：索引信息在内存，消息体可能已加载
    q_tail,             %% 队尾：完全在磁盘
    next_seq_id,        %% 下一条消息的序号（单调递增）
    redeliver_seq_id,   %% 小于此序号的消息都"至少投递过一次"
    delivery_count,     %% SeqId → 重投次数（用于 1.0 delivery-count）
    ram_pending_ack,    %% 已投未确认、消息体在内存
    disk_pending_ack,   %% 已投未确认、消息体在磁盘
    index_state,        %% rabbit_classic_queue_index_v2 状态
    store_state,        %% rabbit_classic_queue_store_v2 状态
    msg_store_clients,  %% 共享消息存储的客户端引用
    ...
}).
```

**`q_head` / `q_tail` 的分界是"索引是否已加载进内存"**。队头部分的消息元数据（seq_id、是否持久、投递次数）全部在内存，消息体按需读取；队尾部分只在磁盘，连索引都要读段文件。这个分界随消费推进而移动：消费快了，队头缩小；发布快了，队尾增长。

`#msg_status{}` 是每条消息的"索引项"（`rabbit_variable_queue.erl:211-222`）：

```erlang
-record(msg_status, {seq_id, msg_id, msg,
                     is_persistent, is_delivered,
                     msg_location,   %% memory | rabbit_msg_store | {store_v2, Offset, Size}
                     index_on_disk, persist_to, msg_props}).
```

注意 `msg` 字段可以为 `undefined`——表示"消息体不在内存"，需要时按 `msg_location` 去读。这是 RabbitMQ 内存占用的核心控制点：**内存里只保留索引和热消息体**。

## 5.3 索引（.qi）：32 字节一条，4096 条一段

`rabbit_classic_queue_index_v2` 是"队列位置的账本"。它的磁盘布局（`rabbit_classic_queue_index_v2.erl:33-40`）：

```erlang
-define(QUEUE_NAME_STUB_FILE, ".queue_name").
-define(SEGMENT_EXTENSION, ".qi").
-define(MAGIC, 16#52435149).      %% "RCQI"
-define(VERSION, 2).
-define(HEADER_SIZE, 64).         %% 段文件头 64 字节
-define(ENTRY_SIZE,  32).         %% 每条索引 32 字节
```

段文件结构：

```
┌──────────────── 64B header ────────────────┬──── 32B entry ────┬──── 32B entry ────┬ ...
│ MAGIC(4) VERSION(1) FromSeqId(8) ToSeqId(8)│ msg_id            │ msg_id            │
│ reserved(43)                               │ seq_id            │ seq_id            │
│                                            │ location          │ location          │
│                                            │ props             │ props             │
│                                            │ is_persistent     │ is_persistent     │
└────────────────────────────────────────────┴───────────────────┴───────────────────┘
```

四个关键数字：

- **4096 条/段**（`segment_entry_count/0`，`rabbit_classic_queue_index_v2.erl:1136-1137`，可用 `classic_queue_index_v2_segment_entry_count` 调整，启动时写入 `persistent_term`，见 `rabbit.erl:1711-1714`）；
- **32 字节/条**，定长，所以"第 N 条"可以直接算出偏移，不需要 B 树；
- **最多同时打开 4 个段文件**（`reduce_fd_usage/2`，注释说明"通常 1~2 个，读一个写一个；上限 4 是为了落后很多的消费者不至于耗尽 FD"）；
- **段号 = `SeqId div 4096`**，段内偏移 = `SeqId rem 4096`，**无索引结构，纯算术定位**。

写入不是逐条 fsync，而是先进 `write_buffer`（一个 map：`SeqId => entry | ack`），达到阈值时批量落盘（`maybe_flush_buffer/2`）。批量写时有个优化：**先尝试只写 ack**，如果 ack 数量足以把 buffer 降到舒适区，就不写完整 entry——这样"消费快、发布慢"的队列可以用更少的 IO 推进（`rabbit_classic_queue_index_v2.erl:64-75` 的注释）。

删除也是"标记 + 整段回收"：ack 只是在 buffer 里记一个 `ack` 标记；当一段里的条目全部被 ack，整个段文件删除。**不做原地空洞回收**，这是段式存储的典型取舍（写放大低、空间回收粗粒度）。

## 5.4 队列本地存储（.qs）：与索引 1:1 的段

小消息的内容存在每队列自己的 `.qs` 文件里。它的设计与索引**刻意对齐**（`rabbit_classic_queue_store_v2.erl:8-44` 的注释）：

```
%% When a message needs to be written to disk, it is appended to
%% its corresponding segment file. An offset is returned ...
%% The corresponding segment file is found by looking at the SeqId, just like
%% the index. There's a 1:1 abstract mapping between index segment files and
%% store segment files.
%% Messages are only ever written once to the store. Messages are not
%% reference counted, and are not shared between queues.
%% Messages cannot be removed from the message store individually.
%% Instead, when the index deletes one of its segment files, it tells the queue
%% to also delete the corresponding segment files in the store.
```

这段注释把 CQv2 的核心取舍讲透了：

1. **1:1 段映射**：索引段 N 对应存储段 N，段号同样由 `SeqId div 4096` 算出。好处是"按 seq_id 找消息"只需两次算术 + 一次 pread。
2. **不做引用计数、不跨队列共享**：小消息只属于一个队列，复制到 N 个队列就是 N 份。换来的是"删除可以整段进行"，没有引用计数的并发问题。
3. **不能单条删除**：消息被 ack 后，空间要等整个段被回收才释放。所以一个长期"进一条出一条"的队列，磁盘占用可能远大于消息总大小——这是 CQv2 最容易被误判的运维现象。
4. **刷盘顺序**：先 `store:sync` 再 `index:sync`，且只在索引有未完成 confirm 时才刷（注释第 31-35 行）。保证"索引说消息在，消息就一定在"。

段内格式（`rabbit_classic_queue_store_v2.erl:51-56`）：

```erlang
-define(SEGMENT_EXTENSION, ".qs").
-define(MAGIC, 16#52435153).      %% "RCQS"
-define(VERSION, 2).
-define(HEADER_SIZE,       64).   %% 段头
-define(ENTRY_HEADER_SIZE,  8).   %% 每条：Size(4) + CRC32(4)
```

写入时 `Size = erlang:external_size(Msg)`，偏移按"上一条的偏移 + 8 + Size"递增；读的时候按索引里的 `{Offset, Size}` 直接 `pread`。校验和是可选的（`classic_queue_store_v2_check_crc32`，默认 true）。写入缓冲上限 `classic_queue_store_v2_max_cache_size` 默认 **512000 字节**（`rabbit_classic_queue_store_v2.erl:575`）。

## 5.5 共享大消息存储（.sqs/.rdq）：引用计数与 GC

大于 4096 字节的消息进入 `rabbit_msg_store`——**每 vhost 两个实例**：一个持久（persistent），一个瞬态（transient，重启即清空）。它解决两个问题：大消息不重复存、多个队列共享同一份内容。

核心结构（`rabbit_msg_store.erl:39`）：

```erlang
-record(msg_location, {msg_id, ref_count, file, offset, total_size}).
```

- **`ref_count`**：同一条消息被 N 个队列引用就是 N，最后一个引用释放时才真正删除。这是与 CQv2 本地存储最大的不同。
- **文件是追加写的**（默认 16 MiB/文件，`msg_store_file_size_limit`，`Makefile:30`），删除只标记，空间靠 **GC/compaction** 回收。
- **`file_summary.ets`** 记录每个文件里"有效消息数/总消息数/有效字节"，GC 据此挑选碎片率高的文件，把存活消息拷到新文件，再删旧文件。`clean.dot` 标记"上次是干净关闭"，用于加速恢复。
- **记录类型**（`rabbit_msg_store.erl:50-54`）：`0=reserved`、`1=small hole`、`2=hole`、`3=message`。保留 0 是为了让"全零区域"永远不会被误认为有效记录（崩溃恢复时的安全性设计）。
- **v2 格式**：4.4 起新文件用 `.sqs`（magic `RSQS`，64 字节头），旧文件仍是 `.rdq`。**存在 v2 文件的节点不能降级到 4.3 及更早**（1.6 版本表已提）。

一个精巧的优化是 **flying messages**（`rabbit_msg_store.erl:56-70`）：写入与删除可能乱序到达（客户端先写后删，但服务器可能先处理删除）。用一个 ETS 记录"正在飞的消息"状态（1=客户端写、3=写完成、7=写完成且客户端已请求删除），如果删除先到，就跳过写、直接回 confirm；后续的写到达时也跳过。这避免了"写了一条永远不会被读的消息"。

## 5.6 刷盘与确认：confirm 到底在等什么

classic 队列的 confirm 链路是：

```
publish → channel 登记 confirm（rabbit_confirms）
        → queue 进程：写 store（内存 buffer）→ 写 index（内存 buffer）
        → 定时 sync（200ms，`?SYNC_INTERVAL`）
            先 store:sync（fsync .qs 段）
            再 index:sync（fsync .qi 段，返回本次落盘的 confirms 集合）
        → queue 进程把 confirms 集合回给 channel
        → channel 检查"该 seq_no 的所有目标队列都确认了吗"
        → 是 → basic.ack；否 → 继续等
```

三个关键事实：

1. **confirm 最多延迟约 200ms**（sync 间隔），不是每条消息一次 fsync。这是"批量确认"的吞吐来源，也是"publisher confirm 模式下延迟略高于无 confirm"的原因。
2. **confirm 是 per-queue 的**。`rabbit_confirms` 的结构是 `#{seq_no => {exchange, #{queue => ok}}}`（`rabbit_confirms.erl:16-21`），每个队列确认后从集合里删一个，集合空才 ack。所以"发到一个绑了 10 个队列的 exchange"，confirm 要等 10 个队列都落盘。
3. **非持久消息不参与 fsync**。`persistent=false` 的消息只写内存 buffer（或瞬态 store），confirm 在写入内存后即可返回。这就是"durable queue + persistent message + confirm"三件套必须同时满足才不丢的原因（第九章）。

## 5.7 恢复：clean shutdown 与 dirty recovery

RabbitMQ 的恢复速度取决于"上次是否干净关闭"：

- **干净关闭**：队列在 `terminate` 时把 `#vqstate{}` 的关键字段（`next_seq_id`、`persistent_count`、`transient_threshold`、索引段信息）序列化到队列目录的 terms 文件。重启时直接读 terms，不需要扫段文件（`rabbit_variable_queue.erl:78-92` 注释）。
- **脏关闭**（kill -9、断电）：只能从索引段重建。逐段扫描 `.qi`，恢复每个 `SeqId` 的元数据；消息体按需从 `.qs` 或共享 store 读。这时会丢弃"索引存在但内容不存在"的条目（崩溃时可能只写了一半）。
- **瞬态消息**：脏恢复时无法判断哪些瞬态消息还在，用一个 `transient_threshold` 标记"重启时刻的 next_seq_id"，之后读到小于该阈值的瞬态消息就丢弃——**惰性清理**，避免启动时全表扫描（`rabbit_variable_queue.erl:96-110`）。

恢复的正确性依赖两个不变量：索引段里的条目一定指向"已 fsync 的内容"；段文件的 header 里记录了 `FromSeqId/ToSeqId`，可以校验段是否完整。

## 5.8 分页与内存控制：谁在踩刹车

classic 队列不会让消息无限堆在内存里，机制有三层：

1. **消息体默认不驻留**。只有"即将投递"的队头消息会被读进内存；`msg` 字段为 `undefined` 的消息只有索引。
2. **共享 store 的 credit flow**。队列向 `rabbit_msg_store` 写消息要消耗信用，store 处理不过来时，队列进程被阻塞，进而阻塞 channel，最终阻塞 publisher（`rabbit_amqqueue_process.erl:1820-1831` 的注释）。
3. **内存水位触发分页**。`vm_memory_high_watermark` 默认 0.6（`Makefile:17`），超过后 RabbitMQ 会：
   - 把所有队列的消息尽量页出到磁盘（paging），只保留索引；
   - 阻塞所有发布连接（`connection.blocked`）；
   - 等内存回落到水位以下再解除。

这里有一个容易误解的点：**paging 不是"把消息换出到 swap"，而是"让队列把内存里的消息体写到段文件并释放"**。对 classic 来说，消息本来就要落盘（持久消息），paging 只是提前释放内存；对非持久消息，paging 会让它临时落盘，消费时再读回来——这会让"非持久消息"在内存压力下也产生磁盘 IO，是延迟抖动的常见来源。

## 本章小结

- CQv2 的核心是"**索引 / 内容分离 + 小消息本地存、大消息共享存**"：4096 字节是分界线，索引 32 字节定长、4096 条一段、纯算术定位。
- 本地 `.qs` 段与 `.qi` 段 1:1 对应，不引用计数、不单条删除，空间按整段回收——这解释了"磁盘占用远大于消息总量"的现象。
- 共享 `rabbit_msg_store` 用引用计数去重，靠 `file_summary.ets` + GC 压缩回收空间；flying messages 优化避免无效写入。
- confirm 的语义是"**所有目标队列都已 sync**"，批量间隔 200ms；非持久消息不等 fsync。
- 恢复速度取决于上次是否干净关闭；瞬态消息靠 `transient_threshold` 惰性清理。
- 内存安全靠三层：消息体默认不驻留、store credit flow、`vm_memory_high_watermark=0.6` 触发 paging 与全集群发布阻塞。

---

# 六、仲裁队列：Raft 状态机与 rabbit_fifo

> 本章对应源码：`D:\tmp\ra-src`（ra 库）、`deps/rabbit/src/rabbit_fifo.erl`（4833 行）、`rabbit_fifo.hrl`、`rabbit_fifo_dlx.erl`、`rabbit_quorum_queue.erl`（3860 行）、`rabbit_quorum_memory_manager.erl`。

## 6.1 先说白话：镜像队列为什么被淘汰

3.x 时代的"高可用队列"是**镜像队列（mirrored queue）**：一个主队列 + 若干从队列，主队列把每条消息广播给从队列，从队列照做。它有三个致命问题：

1. **不是共识，只是复制**。主队列先给生产者回 confirm，再异步复制；主挂掉时，从队列可能还没收到那条消息，于是"确认过的消息丢了"。这就是著名的"镜像队列不保证不丢"。
2. **同步镜像会阻塞**。`ha-sync-mode=automatic` 时新加入的从队列要全量同步，几百万条消息的队列会让主队列卡住几分钟。
3. **网络分区即脑裂**。分区两侧各自认为自己是主，都接受写入，恢复后只能丢弃一侧的数据。

4.0 直接移除了镜像队列，答案是把每个队列做成一个 **Raft 组**：写入必须多数派落盘才算成功，主节点挂了由 Raft 重新选举，分区时少数派直接拒绝写入。这就是 quorum queue（仲裁队列）。

## 6.2 ra：一个"每队列一个 Raft 组"的库

RabbitMQ 没有自己实现 Raft，而是用同团队的 **ra** 库（`D:\tmp\ra-src`）。它的核心抽象是：

- **ra_system**：一个 Ra 实例的运行时（WAL、段日志、快照目录）；
- **ra_server**：一个 Raft 组成员，跑在 `ra_server_proc` 里；
- **ra_machine**：用户提供的状态机，实现 `apply/3`（命令 → 新状态 + 效果）与 `snapshot/1`；
- **ra_log**：日志，由 `ra_log_wal`（预写日志，批量 fsync）+ `ra_log_segment`（段文件）+ `ra_log_snapshot`（快照）组成；
- **ra_leaderboard**：每个队列的"成员与领导"视图，供客户端查询。

一个 quorum 队列 = 一个 ra cluster，cluster 名是 `RaName`（由队列名散列得到）；队列记录里的 `pid` 是 `{RaName, LeaderNode}`，前者用于定位 Raft 组，后者用于把请求转发给 leader。成员数默认 **3**（`rabbit_quorum_queue.erl:3216-3221`，`quorum_cluster_size` 可配，或队列参数 `x-quorum-initial-group-size`）。

写入路径：

```
publish → rabbit_quorum_queue:deliver → rabbit_fifo_client:enqueue
        → ra:process_command(LeaderPid, Cmd)
        → leader 追加到本地 WAL（ra_log_wal 批量写）
        → 并行复制到 followers（AppendEntries）
        → 多数派 fsync 后 commit
        → apply 到 rabbit_fifo 状态机
        → 返回 enqueue 结果给 channel → publisher confirm
```

关键点：**confirm 发生在"多数派 commit"之后，而不是"apply"之后**。Raft 的 commit index 前进即意味着日志在多数派持久化，状态机稍后应用不影响安全性（崩溃恢复会重放）。

## 6.3 rabbit_fifo：把队列语义写成一个确定性状态机

`rabbit_fifo` 是 quorum 队列的 `ra_machine`。它的约束是 Raft 的铁律：**`apply/3` 必须是确定性的**——不能依赖本地时钟、随机数、进程字典这类"每个节点不一样"的来源。时间从 `Meta` 里取（`#{system_time := Ts}`），副作用（发消息、监控进程、写日志）不能直接执行，而是作为 effects 返回给 ra 去执行；配置（max-length、TTL 等）在状态机初始化时注入 `#cfg{}`，之后只读。所有"队列该干什么"的判断，必须只依赖"当前状态 + 命令"。

命令集（`rabbit_fifo.erl:284-360` 的 `apply_/3` 子句）覆盖了队列的全部语义：

| 命令 | 作用 |
|---|---|
| `#enqueue{}` / `#?ENQ_V2{}` | 入队（带 seq、消息、大小；v2 带 batch 与 reply mode） |
| `#settle{}` | 消费者确认一批消息（ack） |
| `#discard{}` | 丢弃（reject requeue=false） |
| `#return{}` | 退回（requeue=true） |
| `#modify{}` | 修改投递结果（1.0 的 modified：delivery-failed / undeliverable-here） |
| `#credit{}` | 调整消费者信用 |
| `#checkout{}` | 预取一批消息给消费者 |
| `#register_enqueuer{}` | 注册发布者（用于 overflow=reject-publish 时回推） |

状态结构（`rabbit_fifo.hrl:234-273`）：

```erlang
-record(cfg, {name, resource, dead_letter_handler,
              overflow_strategy = drop_head,     %% drop_head | reject_publish
              max_length, max_bytes,
              consumer_strategy = competing,     %% competing | single_active
              delivery_limit,                    %% 默认 20
              expires, msg_ttl,
              consumer_disconnected_timeout = 60_000,
              delayed_retry = disabled}).

-record(messages, {messages = rabbit_fifo_pq:new(),   %% 优先级队列
                   messages_total = 0,
                   returns = lqueue:new()}).          %% 退回消息的索引队列
```

两个值得单独说的设计：

**（1）`rabbit_fifo_pq`：32 优先级的 O(1) 取队首**。它不是"每个优先级一个队列"那么简单——用一个 **bitmap + De Bruijn 序列**找"当前最高优先级的非空队列"（`rabbit_fifo_pq.erl:24-36`）：

```erlang
%% supports 32 priorities, needs to be a power of 2 to support the De Bruijn
%% lookup method. 64 would push the bitmap into an erlang big number so we
%% have to settle for 32
-record(pq, {buckets = #{} :: #{priority() => queue()},
             len = 0,
             bitmap = 0 :: integer()}).
```

32 位整数做 bitmap，`find_first_set` 用 De Bruijn 乘法在常数时间内定位最低置位——这比"从 0 到 31 循环找第一个非空"快得多，且完全确定性（Raft 状态机里不能有随机性）。这是 4.3 引入"严格优先级"的实现基础。

**（2）死信被挪到独立的状态机**。`rabbit_fifo_dlx` 是一个**单独的 ra machine**，只负责"暂存要被死信的消息"，由 `rabbit_fifo_dlx_worker` 异步搬运到真正的 DLX。为什么？因为死信消息可能带很大的 body，如果留在主队列状态机里，会让快照体积膨胀、恢复变慢、内存翻倍。把"待死信"隔离出去，主状态机只保留"队列还活着的消息"，快照与恢复成本可控（`rabbit_fifo_dlx.erl:1-40`）。

## 6.4 快照与截断：Raft 日志不可能无限增长

Raft 的日志会一直增长，必须靠**快照**截断。quorum 队列的快照策略不是"每 N 条一次"，而是**按"可回收字节"触发**（`rabbit_fifo.erl:1352-1365`）：

```erlang
{_, SnapMinReclaimable} = persistent_term:get(quorum_queue_snapshot_config,
                                              {?CHECK_MIN_INTERVAL_MS,
                                               ?SNAP_MIN_RECLAIMABLE_B}),
Range = max(1, SnapMinReclaimable - ?SNAP_MIN_RECLAIMABLE_LOW_B),
MinReclaimable = ?SNAP_MIN_RECLAIMABLE_LOW_B + rand:uniform(Range),
```

- 每条命令都会估算"这条命令产生多少可回收垃圾"（`estimate_reclaimable_size/1`），累加到 `reclaimable_bytes`；
- 当可回收字节超过阈值，且距上次检查超过最小间隔，就触发快照；
- 阈值带**随机抖动**（`rand:uniform`），避免所有队列在同一时刻一起快照造成 IO 尖峰。

快照完成后，`ra` 会把快照 index 之前的日志段删除（truncation）。这解释了为什么 quorum 队列的磁盘占用会在"大量消费 + 快照"后突然下降，而不是随消费线性下降。

**注意 `rand:uniform` 出现在状态机里**——这看似违反确定性，但它在 `init_aux`（辅助进程，不参与 Raft 复制）里执行，只影响"何时触发快照"，不影响状态机状态。Raft 的确定性约束只针对 `apply/3`。

## 6.5 成员、领导与"少数派不可写"

- **成员管理**：`rabbit_quorum_queue` 维护"元数据里的成员 UID 列表"与"Ra 实际成员"两个视图，`rabbit_quorum_queue_periodic_membership_reconciliation` 周期性对账（4.3 新增 `track_qq_members_uids` 特性开关，`rabbit_core_ff.erl:229-234`）。这样"节点被强制移出集群后，队列成员列表里残留的 UID"能被自动清理。
- **领导位置**：`x-queue-leader-locator` 支持 `client-local`（尽量把主放在声明者所在节点）、`balanced`、`least-leaders`。默认策略在 `rabbit_queue_location` 里实现，配合 `rabbit_queue_type:rebalance_module/1` 支持手动/自动再平衡。
- **少数派不可写**：Raft 的硬保证。3 副本队列挂掉 2 个，剩下 1 个既不能选主也不能写，生产者会收到 `nack`/超时。此时队列在管理界面显示 `down`，但数据不会丢——恢复多数派后自动恢复。这与 classic 队列"节点挂了队列就没了"形成鲜明对比。

**代价**：quorum 队列的可用性依赖"多数派在线"。3 节点集群挂 2 个，所有 quorum 队列停摆；5 节点可容忍 2 个。所以 quorum 队列的集群规划原则是"奇数节点、跨机架/可用区分布"，而不是"节点越多越好"（节点越多，写入需要等的副本越多，延迟越高）。

## 6.6 内存控制：quorum 队列如何不撑爆 JVM 之外的 Erlang VM

quorum 队列有两个额外的内存闸门：

1. **`max-in-memory-length` / `max-in-memory-bytes`**（策略）：限制"内存中保留多少条/多少字节"，超出的消息只留 Raft 日志索引，不驻留内存。这是 quorum 版的"分页"。
2. **内存告警触发 WAL roll over**：`rabbit_quorum_memory_manager` 监听 `rabbit_alarm` 的 `{resource_limit, memory, Node}` 事件，触发 `ra` 强制滚动 WAL 段（`rabbit_quorum_memory_manager.erl:25-45`）。WAL 段滚动后，旧段可以被快照截断，从而释放磁盘与内存中的日志缓存。它有一个 20 秒的最小间隔（`min_wal_roll_over_interval`），避免告警风暴时反复滚动。

## 6.7 4.3 的状态机 v8：一次大幅度的内存优化

4.3.0 把 `rabbit_fifo` 升到 v8，官方 release notes 列了五项：严格优先级、延迟重试、消费者超时、恢复快照与快照节流、**内存开销减半**。源码里的体现是消息引用从"完整 tuple"改成"紧凑打包整数"（`rabbit_fifo.erl` 里大量 `?C_MSG/1`、`get_msg_idx/1` 宏），以及 `rabbit_fifo_pq` 的 bitmap 化。

这带来一个运维上的好消息和一个坏消息：好消息是同样内存能装更多积压；坏消息是**状态机版本升级需要一次全量快照 + 重放**，大队列升级时会有明显的恢复时间。升级前的容量评估要把这部分算进去。

## 本章小结

- quorum 队列 = 每队列一个 Raft 组（默认 3 副本），写入必须多数派 commit 才 confirm，因此**不丢**；分区时少数派拒绝写入，因此**不脑裂**。
- `rabbit_fifo` 是确定性状态机：入队/确认/退回/信用/预取都是命令；`rabbit_fifo_pq` 用 bitmap + De Bruijn 实现 32 优先级 O(1) 取队首。
- 死信被隔离到独立的 `rabbit_fifo_dlx` 状态机，避免大 body 拖垮主状态机的快照与内存。
- 快照按"可回收字节 + 抖动"触发，触发后截断日志段——这是 quorum 磁盘占用呈阶梯下降的原因。
- 成员 UID 对账、leader locator、多数派可用性是运维 quorum 的三个关键词；内存靠 `max-in-memory-*` 与告警时 WAL 滚动兜底。

---

# 七、Stream：把 RabbitMQ 变成日志系统

> 本章对应源码：`D:\tmp\osiris-src`（osiris 库）、`deps/rabbit/src/rabbit_stream_queue.erl`（1774 行）、`rabbit_stream_coordinator.erl`、`rabbit_stream_sac_coordinator.erl`。

## 7.1 先说白话：为什么需要第四种队列

classic 与 quorum 都是"破坏性消费"：消息被 ack 就删了。这在任务队列场景是对的，但在三类场景下是错的：

1. **重放**：新服务上线要重新处理过去 7 天的订单事件——消息已经删了，没法重放。
2. **多消费者独立进度**：审计服务要全量、风控服务只要最近 1 小时、报表服务每天跑一次全量——一个队列只能有一个消费进度（除非复制多份）。
3. **超大吞吐**：任务队列的每条消息都要一次确认往返，吞吐受限；日志型可以批量追加、顺序读。

stream 就是 RabbitMQ 对这三个需求的回答：**消息按 offset 追加、保留一段时间、多个消费者各自记位点、可重复读**。它的定位与 Kafka 的 topic 几乎一致，但复用了 RabbitMQ 的 exchange/queue 声明模型与 AMQP 协议。

## 7.2 osiris：一个为"追加 + 复制 + 读"优化的日志库

stream 的存储引擎是 **osiris**。它的进程模型：

```
osiris_writer (gen_batch_server, 每 stream 一个，在 leader 节点)
├── osiris_log：段文件 + 稀疏索引 + Bloom filter
├── osiris_tracking：消费位点（可持久化到日志尾部）
├── replica_state：每个 follower 的 tail_info（复制进度）
└── data_listeners / offset_listeners：读者与位点监听者

osiris_replica (每 follower 节点一个)
└── osiris_replica_reader（从 leader 拉取 chunk 并落盘）
```

核心设计：

- **段文件默认 500 MB**（`osiris_log.erl:83`，`DEFAULT_MAX_SEGMENT_SIZE_B = 500 * 1000 * 1000`），段内是"chunk"（一批记录），chunk 带 CRC 与 offset 范围。
- **稀疏索引**：不是每条记录一个索引项，而是**每个 chunk 一个 29 字节索引项**（`osiris_log.erl:356` 的注释："Each index record in the index file maps to a chunk in the segment file"）。读的时候先二分定位 chunk，再在 chunk 内顺序找。索引常驻内存，段文件按需打开。
- **复制走 sendfile**：follower 上的 `osiris_replica_reader` 主动连回 leader，用 `file:sendfile` 把段数据直接推给 socket（`osiris_replica_reader.erl:9-13`），避免用户态拷贝。
- **Bloom filter**（`osiris_bloom.erl`）：每个段一个 16~255 字节的 Bloom filter，用于"这个段里有没有匹配过滤条件的消息"——stream 过滤（7.5）靠它跳过整段，避免读盘。默认 16 字节，可按 `stream-filter-size-bytes` 调大以降低误判率。
- **epoch**：每次 leader 变更 epoch +1。follower 用 `{epoch, offset}` 判断自己的日志是否与 leader 分叉；分叉时截断到共同前缀（`osiris_log.erl:588-618` 的恢复逻辑）。
- **commit 语义**：writer 把数据写入本地段后，等待多数副本的 `tail_info` 追上，才推进 `committed_offset`。消费者只能读到 committed 之后的数据——所以 stream 的"已写入"与"可读"之间有一个复制延迟（通常毫秒级）。

## 7.3 消费位点：osiris_tracking

stream 的消费者不 ack 单条消息，而是**报告位点**。位点存在 `osiris_tracking`（`osiris_tracking.erl:14-38`）：

```erlang
-define(TRK_TYPE_SEQUENCE, 0).   %% 逻辑序列号
-define(TRK_TYPE_OFFSET, 1).     %% 绝对 offset
-define(TRK_TYPE_TIMESTAMP, 2).  %% 时间戳
-define(MAX_SEQUENCES, 255).     %% 每个 stream 最多 255 个 tracking id
```

- 三种位点类型：`sequence`（逻辑序号，随写入递增）、`offset`（绝对位点）、`timestamp`（时间点），对应"按消费进度、按位置、按时间"三种语义；
- **最多 255 个 tracking id**（`MAX_SEQUENCES`），即一个 stream 最多跟踪 255 个独立消费组/消费者位点。超过会失败——这是设计上的硬限制，规划 consumer group 数量时要注意；
- 位点可以周期性地"追加到日志尾部"（`append_trailer/3`），这样位点本身也被复制，消费者换节点后能从日志恢复位点，不依赖外部存储。

AMQP 0-9-1 客户端消费 stream 时用 `x-stream-offset` 参数指定起点：`first`、`last`、`next`、具体 offset、或时间戳；AMQP 1.0 用 `filter` 里的 `x-stream-offset`。这与 Kafka 的 `auto.offset.reset` 是同一类语义。

## 7.4 super stream：分区与消费组协调

单个 stream 的吞吐受单 writer 限制。**super stream** 是"逻辑 stream = N 个分区 stream"，声明时指定分区数，消息按 routing key 哈希到某个分区：

```
super stream "orders"（3 个分区）
├── orders-0  (stream, 独立 osiris 组)
├── orders-1
└── orders-2
```

三个组件协作：

- **`rabbit_stream_coordinator`**：本身是一个 ra machine，管理"super stream 的成员/分区/副本"这些元数据（`rabbit_stream_coordinator.erl:9-40`）。它是"用 Raft 管 Raft 组"的典型。
- **分区选择**：发布时按消息的 routing key（或显式 `x-stream-partition-order`）哈希取模。
- **`rabbit_stream_sac_coordinator`**：另一个 ra machine，负责 super stream 的**单活消费者组**——同一 group 内只有一个消费者实例在消费某个分区，实例挂了自动切换。这就是 Kafka 的 consumer group rebalance，只不过用 Raft 而不是组协调器实现。

## 7.5 服务端过滤：让消费者只拿想要的消息

stream 的核心痛点是"消息多、消费者只关心一小部分"。4.1 引入 AMQP 1.0 的 `properties` / `application-properties` 过滤表达式，4.2 扩展为 SQL 式子集（比较、逻辑、算术、`LIKE`、`IN`、`IS NULL`、`UTC()`）。过滤发生在 **broker 端**：

1. 消费者在 attach link 时带 filter；
2. broker 用 Bloom filter 快速排除"整段都不匹配"的段；
3. 段内逐条求值，只把匹配的消息发给消费者；
4. 连续 200 条不匹配（`?UNMATCHED_THRESHOLD = 200`，`rabbit_stream_queue.erl:83`）时暂停读取，避免"读得比网络快"导致内存堆积。

过滤的代价是 CPU：复杂表达式会在每次读时求值。工程上应把高频过滤字段放在 `application-properties` 或 message annotations（过滤器直接对这两处取值），不要把结构化信息塞进 body——body 只能整体读出后再解析，等于没有过滤。写入时 osiris 会把每条消息的"过滤值"插进所属段的 Bloom filter（`osiris_log.erl:2545-2552`），读的时候先用它排除整段，这是过滤能省 IO 的关键。

## 7.6 stream 与 Kafka 的对照

| 维度 | RabbitMQ stream | Kafka |
|---|---|---|
| 存储单位 | stream（可 super stream 分区） | topic-partition |
| 复制 | osiris，多数派 commit | ISR，多数派 commit |
| 消费位点 | 服务端 tracking（255 个 id/stream） | 消费者组 offset（存 `__consumer_offsets`） |
| 重放 | 支持（offset/timestamp） | 支持 |
| 过滤 | broker 端 SQL 式表达式 + Bloom | 客户端过滤（Kafka 4.x 有部分服务端过滤） |
| 协议 | AMQP 0-9-1 / 1.0 / stream 二进制协议 | 自有二进制协议 |
| 与队列共存 | 同一 broker 内 classic/quorum/stream 并存 | 只有日志模型 |
| 生态 | 与 RabbitMQ 的 exchange/binding/管理面共用 | 独立生态（Connect/Streams/KSQL） |

一句话总结：**stream 让 RabbitMQ 具备了 Kafka 的核心能力，但没有放弃"队列"这个更简单的模型**。同一个 broker 里，任务队列用 quorum、事件流用 stream、海量低流量队列用 classic——这是 RabbitMQ 相对 Kafka 的差异化优势，也是它运维复杂度的来源。

## 本章小结

- stream 是"非破坏性消费 + 位点 + 保留"的日志型队列，解决重放、多消费者独立进度、大吞吐三类需求。
- osiris 用 500 MB 段 + 稀疏索引 + Bloom filter + epoch 截断实现"追加、复制、按 offset 读"；commit 在多数派复制后推进。
- 位点跟踪最多 255 个 tracking id/stream，支持 sequence/offset/timestamp 三种语义，并可持久化到日志尾部。
- super stream = 分区 + 两个 ra 协调器（成员管理、SAC 消费组），是"用 Raft 管 Raft"的实践。
- 服务端过滤靠 Bloom 跳段 + 逐条求值 + 200 条不匹配暂停，把网络与客户端 CPU 成本转移到 broker。

---

# 八、元数据、集群与高可用：从 Mnesia 到 Khepri

> 本章对应源码：`deps/rabbit/src/rabbit_khepri.erl`（2698 行）、`rabbit_db_*.erl`（20 余个）、`rabbit_core_ff.erl`、`rabbit_node_monitor.erl`、`rabbit_db_cluster.erl`、`rabbit_maintenance.erl`。

## 8.1 先说白话：元数据为什么要单独存

RabbitMQ 的"元数据"包括：vhost、用户与权限、exchange、queue 定义、binding、policy、runtime parameter、节点信息、维护模式状态。这些东西的共同点是：**量不大、必须集群一致、必须持久、读多写少**。

消息数据则相反：量大、只属于某个队列、不需要全局一致。所以 RabbitMQ 从 3.x 起就把两者分开：元数据存数据库（Mnesia），消息存队列自己的目录。这个分界线一直没变，变的是"数据库"本身——4.2 起换成 **Khepri**（树形 KV + Raft）。

## 8.2 Khepri：树 + Raft + 投影

Khepri 的数据模型是**路径树**，类似文件系统：

```
/rabbitmq
├── vhosts/<vhost>/
│   ├── exchanges/<name>/
│   │   └── bindings/<kind>/<destination>/<routing_key>
│   ├── queues/<name>
│   ├── policies/<name>
│   └── runtime_params/<component>/<name>
├── users/<username>
├── nodes/<node>/node_metadata
├── runtime_params/<key>
└── node_maintenance/<node>
```

（路径宏集中在 `include/rabbit_khepri.hrl:21-73`：队列是 `[rabbitmq, vhosts, VHost, queues, Name]`，绑定是 `[rabbitmq, vhosts, VHost, exchanges, Exchange, bindings, Kind, Dst, Key]`——绑定挂在源 exchange 之下，所以"删 exchange 即删其全部绑定"是树结构天然保证的。）

路径宏集中在 `include/rabbit_khepri.hrl:21-53`，例如 `?RABBITMQ_KHEPRI_VHOST_PATH(Name)` 展开为 `[rabbitmq, vhosts, Name]`。这套"路径即命名空间"的设计带来两个好处：

1. **前缀查询天然高效**：查"某个 vhost 下所有队列"就是遍历 `[rabbitmq, vhosts, VHost, queues]` 子树，不需要全表扫描 + 过滤。
2. **级联删除**：删 vhost 时，`keep_while` 条件可以让"绑定随目标队列删除而删除"这类约束由存储层保证（4.3 的 `tie_binding_to_dest_with_keep_while_cond` 特性开关就是干这个的，`rabbit_core_ff.erl:236-245`）。

**但 Khepri 是 Raft 复制的**：每次写都要多数派 commit，读也要走一致性路径（或读本地 leader）。如果每次路由都查 Khepri，吞吐会惨不忍睹。所以 RabbitMQ 用了 **projection（投影）**：

- Khepri 在应用树变更时，同步更新本地 ETS 表；
- 读路径优先查 ETS（无锁、O(1)），只有"事务内读"或"投影未命中"才回落到 Khepri；
- 投影是"最终一致"的，但更新是"同一事务内触发"，所以读到的数据不会落后于已提交的写。

这就是第三章 topic trie 与 direct 路由都快的原因：**热路径根本不碰 Raft**。

Khepri 的两个可调参数（`rabbit.schema:427-431`）：

- `metadata_store.khepri.default_timeout`：默认 30 秒（`rabbit_khepri.erl:301`）；
- `metadata_store.khepri.snapshot_interval`：默认每 50000 次写一次快照（`rabbit_khepri.erl:302`），用于截断 Raft 日志。

## 8.3 rabbit_db_* 抽象层：一次"在线换数据库"的工程示范

直接让所有业务代码调 Khepri 是危险的：迁移过程中，一部分数据在 Mnesia、一部分在 Khepri，读必须"两个都查"。RabbitMQ 的做法是加一层 `rabbit_db_*`：

- `rabbit_db_queue` / `rabbit_db_exchange` / `rabbit_db_binding` / `rabbit_db_vhost` / `rabbit_db_user` / `rabbit_db_policy` ……
- 每个模块内部按"当前元数据存储状态"选择实现；
- `rabbit_khepri:handle_fallback/1` 接收两个匿名函数（Mnesia 版、Khepri 版），迁移中自动处理"表不存在"异常并重试（`rabbit_khepri.erl:12-88` 的长注释把三种状态与用法讲得很细）。

本快照里，`metadata_store` 已没有"Mnesia/Khepri 二选一"的配置，只剩 `metadata_store.khepri.*`；`rabbit_mnesia.erl` 缩到 175 行，只保留"是否运行、目录、等待"这类兼容函数；Mnesia 的实体代码仅存在于 `rabbit_db_*_m2k_converter`（迁移器）。换句话说：**Khepri 已是唯一选择，Mnesia 只是历史数据的来源**。

> ⚠️ 与旧资料不符：3.x 时代的 `cluster_partition_handling = pause_minority | autoheal | ignore` 在 4.x 下仍在 schema 里被接受（`rabbit.schema:1207`），但元数据已由 Raft 管理，分区语义由 Raft 的多数派规则决定，这个配置不再起 Mnesia 时代的作用。

## 8.4 集群：加入、成员与"一致成员"

集群操作的核心 API 在 `rabbit_db_cluster`：

```erlang
join/2, do_join/2, forget_member/2, change_node_type/1,
is_clustered/0, members/0, consistent_members/0,
check_compatibility/1, check_consistency/0, cli_cluster_status/0
```

三个概念要分清：

- **members**：本节点知道的集群成员（可能包含"已挂但未确认死亡"的节点）；
- **consistent_members**：所有成员都同意的成员列表（Khepri 视角下就是 Raft 配置）；
- **node_type**：`disc`（磁盘节点）或 `ram`（内存节点）。4.x 已弃用 ram 节点（`rabbit_mnesia.erl:38-44` 的 `ram_node_type` 标注为 `removal`）。

加入流程（`rabbit_db_cluster:join/2`）：

1. 检查目标节点可达、版本兼容、特性开关兼容（`ensure_feature_flags_are_in_sync/2`）；
2. 把本节点加入 Raft 集群（Khepri 的 `add_member`）；
3. 同步元数据（Khepri 日志复制）；
4. 通知各子系统（`rabbit_node_monitor:notify_joined_cluster/0`）。

**滚动升级的前提**是"特性开关同步"：新节点加入前，必须确认集群里所有节点都支持新版本引入的必需开关，否则拒绝加入（`rabbit_db_cluster.erl:44-52`）。

## 8.5 队列归属与 leader locator

三种队列的"归属"完全不同：

| 类型 | 数据在哪 | 谁决定位置 | 节点故障时 |
|---|---|---|---|
| classic | 声明它的节点 | 客户端（声明发到哪个节点） | 队列不可用（数据在本机，除非节点恢复） |
| quorum | Raft 组的多数派节点 | `x-queue-leader-locator` + 成员选择 | 自动选主，多数派在线即可用 |
| stream | osiris 副本节点 | `initial-cluster-size` + 位置策略 | 自动选主，多数派在线即可用 |

`x-queue-leader-locator` 的取值：

- `client-local`：尽量把 leader 放在声明队列的客户端所连节点（降低发布延迟）；
- `balanced`：按各节点 leader 数量均衡；
- `least-leaders`：选 leader 最少的节点。

位置选择由 `rabbit_queue_location` 实现，`rabbit_queue_type:rebalance_module/1` 暴露"是否支持再平衡"。运维上，quorum 队列的 leader 分布不均会导致"某台机器 CPU 打满、其他机器闲着"，这时要用 `rabbitmq-queues rebalance quorum` 手动再平衡。

## 8.6 网络分区：Raft 语义下的"少数派停摆"

Mnesia 时代，分区是一个"需要人选策略"的问题（pause_minority 停少数派、autoheal 合并、ignore 放任）。Khepri 时代，这个问题被 Raft 的规则取代：

- 分区后，**多数派一侧**继续工作（元数据可读写、quorum 队列可读写）；
- **少数派一侧**无法完成 Raft commit：元数据写失败、quorum 队列写入超时/nack、已存在的 classic 队列仍可读写（因为数据不依赖元数据集群，但声明新队列会失败）；
- 分区恢复后，少数派通过 Raft 日志追赶自动收敛，**不需要人工干预**，也不会出现"两边都接受写入"的脑裂。

`rabbit_node_monitor` 负责"发现节点 down/up"：它监控 `net_kernel` 的 `nodedown`，并周期性 ping（`?RABBIT_DOWN_PING_INTERVAL = 1000`，`rabbit_node_monitor.erl:38`），避免 Erlang 分布式的"假死"误判。节点 down 后，它通知各子系统（quorum 队列触发重新选主、classic 队列清理远端消费者、federation/shovel 重连）。

**维护模式**（`rabbit_maintenance`）是分区/升级的配套工具：`rabbitmq-upgrade drain` 会把节点上的 quorum/stream leader 迁走、关闭客户端连接、停止接受新连接，让节点"干净地退出"，避免滚动升级时的惊群。它依赖 Khepri 的 `node_maintenance` 路径记录状态（`rabbit_khepri.hrl:24-26`）。

## 8.7 特性开关：4.x 滚动升级的基石

`rabbit_feature_flags` 是一套"数据库 schema 版本"机制，但比一般的 migration 更细：

- 每个开关有 `name`、`desc`、`stability`（`required` / `stable` / `experimental`）、`depends_on`、`callbacks`（enable / post_enable）；
- `required` 开关在"集群所有节点都支持"时**自动启用**，无需人工操作（4.1 的改进）；
- 启用是**单调**的：一旦启用不可回退（回退要靠降级整个集群）；
- 启用回调可以做事：`khepri_db` 的回调执行 Mnesia → Khepri 数据迁移（`rabbit_core_ff.erl:147-166`），`topic_binding_projection_v4` 的回调切换路由投影。

这解释了一个常见困惑：**为什么升级完新版本，某些功能还是不生效？** 因为对应的 `required` 开关可能还在等"所有节点都升到新版本"。`rabbitmqctl enable_feature_flag all` 可以手动推进，但前提是所有节点都已升级，否则会拒绝。

## 本章小结

- 元数据与消息数据分离是 RabbitMQ 的一贯设计；4.x 把元数据存储从 Mnesia 换成 Khepri（树形 KV + Raft），本快照已只剩 Khepri 配置与迁移代码。
- Khepri 的路径树 + 前缀查询 + `keep_while` 级联删除，配合 ETS **投影**，让热路径不碰 Raft。
- `rabbit_db_*` 抽象层是"在线换数据库"的工程示范：迁移期间双读、迁移后单读。
- 三种队列的归属不同：classic 绑节点、quorum/stream 绑 Raft 组；leader locator 决定主副本位置。
- 分区语义由 Raft 接管：多数派可用、少数派停摆、恢复自动收敛；`cluster_partition_handling` 不再是关键配置。
- 特性开关是滚动升级的契约：required 开关自动启用、单调不可回退、回调可做数据迁移。

---

# 九、可靠性：不丢、不重、有序的三段合同

> 本章对应源码：`rabbit_channel.erl`（confirm 路径）、`rabbit_confirms.erl`、`rabbit_queue_consumers.erl`、`rabbit_dead_letter.erl`、`rabbit_quorum_queue.erl`（delivery-limit）。

## 9.1 先说白话：可靠性是"三段合同"，不是"一个开关"

很多团队问"RabbitMQ 怎么保证消息不丢"，期望一个配置项。实际上可靠性是**三段独立合同**，任何一段偷懒都会漏水：

```
Producer ──①发布合同──▶ Broker（队列）──②存储合同──▶ 磁盘/多数派
                              │
                              └──③消费合同──▶ Consumer（ack 才删）
```

- **① 发布合同**：生产者要拿到 confirm（或事务提交成功），才知道"broker 接手了"；
- **② 存储合同**：队列要保证"confirm 过的消息"在崩溃/主备切换后还在（持久化 + fsync 或 Raft 多数派）；
- **③ 消费合同**：消费者要"处理完才 ack"，broker 在 ack 之前不删消息。

三段都成立，才是"至少一次"（at-least-once）。**RabbitMQ 不提供 exactly-once**——重复可能来自"处理成功但 ack 丢失"、"网络超时导致重发"，只能靠消费端幂等解决（9.8）。

## 9.2 发布合同：publisher confirm 的真实语义

开启方式：

```java
channel.confirmSelect();                       // 进入 confirm 模式
channel.addConfirmListener(ackCallback, nackCallback);
channel.basicPublish(exchange, key, props, body);
// 异步：ack/nack 回调；同步：waitForConfirms(timeout)
```

语义细节（`rabbit_channel.erl` + `rabbit_confirms.erl`）：

1. **每个 channel 一个单调递增的 `delivery-tag`**（从 1 开始），confirm 按 tag 返回，`multiple=true` 表示"到此为止全部确认"。
2. **confirm 是 per-queue 的聚合**。`rabbit_confirms` 的结构是 `#{SeqNo => {Exchange, #{Queue => ok}}}`，每个目标队列确认后删一个，集合空才向客户端发 ack（`rabbit_confirms.erl:16-21`、`rabbit_classic_queue.erl:380-390`）。
3. **可能收到 nack**。当队列拒绝接收（quorum 队列 `overflow=reject-publish` 且已满、队列被删除、内部错误），channel 会对该 tag 发 `basic.nack`。**只处理 ack 不处理 nack 的客户端会静默丢消息**。
4. **confirm 不保证"已落盘"**，除非消息是 persistent 且队列是 durable（classic 走 fsync，quorum 走多数派 commit）。非持久消息的 confirm 只代表"进了队列内存"。
5. **confirm 有吞吐成本**：classic 队列最多等 200ms 的批量 sync；quorum 每条消息都要进 Raft 日志并等待多数派 commit（ra 会批量提交，但确认语义仍是"多数派已持久化"）。所以高吞吐场景要用**异步 confirm + 批量窗口**，不要 `waitForConfirms` 每条等一次。

## 9.3 存储合同：三件套缺一不可

| 措施 | 作用 | 不做会怎样 |
|---|---|---|
| 队列 `durable=true` | 队列元数据持久化 | 重启后队列消失，消息全丢 |
| 消息 `delivery_mode=2`（persistent） | 消息标记为持久 | 重启后消息丢（即使队列还在） |
| publisher confirm | 确认 broker 已接手 | 网络中断时不知道是否送达 |
| quorum 队列（多数派） | 节点故障不丢 | 单节点磁盘坏 = 数据没了 |
| 消费端手动 ack | 处理完才删 | 消费进程崩溃 = 消息已删但没处理 |

**常见误区**：只设 `durable=true` 不设 persistent，或只设 persistent 不开 confirm。前者重启丢消息，后者网络抖动时生产者以为发了、实际没到。

classic 与 quorum 的"落盘"程度不同：

- classic：持久消息的 confirm 在 `sync`（约 200ms 一批）fsync 后返回；非持久消息不等 fsync。**单节点**，磁盘坏即丢。
- quorum：每条 enqueue 都要多数派 commit，confirm 在 commit 后返回；**多数派**，可容忍少数节点故障。
- stream：多数派 commit 后才推进 `committed_offset`，消费者只能读到 committed 数据。

## 9.4 不可路由：mandatory、AE 与 return

发布到 exchange 但没有任何 binding 匹配时：

- 默认丢弃，只记 `messages_unroutable_dropped` 指标；
- `mandatory=true` 时，broker 发 `basic.return`（含 `reply_code=312 NO_ROUTE`），**先于** confirm；
- exchange 配了 `alternate-exchange` 时，转投 AE，AE 再按自己的 binding 路由。

工程建议：**生产环境永远开 mandatory 或 AE**。"消息发了但没人收到"是 RabbitMQ 最隐蔽的故障之一，因为它不报错、不重试、只在一个指标里悄悄加一。

## 9.5 消费合同：ack、redelivered 与 consumer timeout

- **手动 ack**：`autoAck=false`，处理成功后 `basic.ack`；失败 `basic.nack(requeue=true)` 或 `basic.reject(requeue=false)`。
- **redelivered 标志**：消息被重新投递时 `redelivered=true`。它只表示"这条消息至少投递过一次"，首次投递失败后重投也会置位，**不能作为"重复消息"的判据**，更不能拿去重。
- **连接断开自动 requeue**：该连接上所有 unacked 消息回到队列，`redelivered=true`。这是"消费者崩溃不丢消息"的机制。
- **consumer timeout**（quorum）：`x-consumer-timeout` 指定"消费者多久没 ack 就认为它死了"，超时后消息退回队列。注意 4.3 起这种退回**不计入** `delivery-limit`（与 `basic.nack` 一致），所以毒消息不会因为超时被自动死信。classic 队列不评估 consumer timeout。
- **`basic.get` 是同步拉取**，不受 prefetch 限制，性能差，只适合管理/调试。

**prefetch 与可靠性的关系**：prefetch 越大，吞吐越高，但"消费者崩溃时一次性退回的消息"越多，重复处理的范围越大。经验值：处理快的消费（<10ms）用 50~200，处理慢的（>1s）用 1~10。

## 9.6 死信与毒消息：delivery-limit 是保险丝

死信的四种原因（4.6 已列）。quorum 队列多一层保护：**`x-delivery-limit`（默认 20）**。超过后消息被强制死信或丢弃，避免"一条坏消息无限重投拖垮整个队列"。

配置示例：

```java
Map<String, Object> args = new HashMap<>();
args.put("x-queue-type", "quorum");
args.put("x-delivery-limit", 5);
args.put("x-dead-letter-exchange", "dlx");
args.put("x-dead-letter-routing-key", "orders.failed");
channel.queueDeclare("orders", true, false, false, args);
```

死信消息带 `x-death` 数组，记录每次死信的原因、原队列、时间、次数。消费 DLX 时要检查 `x-death[0].reason` 与 `count`，避免"死信队列自己再死信"的循环（`mc:is_death_cycle/2` 会检测）。

**4.3 的破坏性变更**：`delivery-limit` 从"按 acquired-count"改为"按 delivery-count"，`basic.nack(requeue=true)` 不再计入。源码里能直接看到差别（`rabbit_channel.erl:1364-1373` 与 `1645-1653`）：

```erlang
%% basic.nack(requeue=true)  → Op = requeue          （不计 delivery_failed）
%% basic.reject(requeue=true) → Op = settle(true, false) （delivery_failed = true）
```

所以原来依赖 `nack` 触发死信的 0-9-1 消费者，升级后可能无限重投。**迁移方案**：改用 `basic.reject(requeue=true)`；或在消息头里自增尝试次数，超过阈值后主动 `reject(requeue=false)` 送死信。

## 9.7 顺序性：边界在哪

RabbitMQ 不承诺"全局有序"，只承诺**单队列 + 单消费者**下的 FIFO。破坏顺序的常见操作：

| 操作 | 是否破坏顺序 | 说明 |
|---|---|---|
| 多消费者消费同一队列 | 是 | 竞争消费，处理完成顺序不确定 |
| `nack/reject(requeue=true)` | 是 | 消息插回队头，后续消息先被处理 |
| 重试队列 + 延迟 | 是 | 重试消息晚于新消息 |
| 优先级队列 | 是 | 高优先级插队 |
| quorum 的 `dead-letter-strategy=at-least-once` | 可能 | 死信重投可能重复 |
| stream + 单 consumer | 否 | 按 offset 严格有序 |

要顺序又要有吞吐，标准做法是**按业务键分区**：同一订单的消息进同一队列（或 stream 的同一分区），不同订单并行。RabbitMQ 没有 Kafka 的 partition 概念（classic/quorum），需要应用层用"多队列 + 一致性哈希 exchange"或 stream 的 super stream 实现。

## 9.8 幂等：broker 不解决的最后一公里

即使三段合同都成立，重复仍可能发生：

- 消费者处理成功，ack 时网络断，broker 重投；
- 生产者 confirm 超时后重发；
- quorum leader 切换时，客户端重试。

解决方案在应用侧：

1. **业务唯一键 + 去重表**：消费前 `INSERT ... ON CONFLICT DO NOTHING`，插入成功才处理；
2. **状态机幂等**：`UPDATE orders SET status='paid' WHERE id=? AND status='pending'`，影响行数为 0 则跳过；
3. **消息 ID 去重**：用 `message-id`（1.0）或 `MessageProperties.messageId`（0-9-1）做 Redis SETNX，带 TTL；
4. **版本号/乐观锁**：消息带 `version`，小于当前版本则丢弃。

不要用 `redelivered` 标志做去重：它只表示"至少投递过一次"，首次投递失败后重投也会置位，且不跨队列/重启保持。

## 9.9 配置清单与事故复盘模板

**生产环境最小可靠配置**：

```
# broker 侧
vm_memory_high_watermark.relative = 0.6
disk_free_limit.absolute = 5GB
queue_master_locator = min-masters        # classic 队列 leader 选择（4.x 仍适用）
default_queue_type = quorum               # 关键业务默认 quorum（可选）

# 队列声明
durable = true
x-queue-type = quorum
x-delivery-limit = 5
x-dead-letter-exchange = dlx
x-dead-letter-routing-key = <queue>.failed

# 生产者
publisher confirms = on（异步 + 回调处理 nack）
mandatory = true（或配置 AE）
retry = 有限次 + 指数退避 + 本地落库兜底

# 消费者
autoAck = false
prefetch = 10~200（按处理耗时）
ack 时机 = 业务处理成功之后
幂等 = 唯一键/状态机
```

**事故复盘五问**（建议做成模板）：

1. 丢的消息处于哪一段合同？（发布未 confirm / 队列未持久化 / 消费提前 ack）
2. 当时的队列类型与持久化配置是什么？节点/磁盘/网络有没有异常？
3. confirm 回调里是否处理了 nack？是否有超时重发导致的重复？
4. 死信队列是否配置？`x-death` 里有没有线索？
5. 消费端是否幂等？重复消息造成了什么业务后果？

## 本章小结

- 可靠性是"发布 / 存储 / 消费"三段合同，缺一不可；RabbitMQ 只承诺 at-least-once。
- publisher confirm 是 per-queue 聚合，可能返回 nack；非持久消息的 confirm 不代表落盘。
- 持久化三件套：durable queue + persistent message + confirm；高可用再加 quorum 的多数派。
- `mandatory`/AE 解决"不可路由静默丢弃"；`delivery-limit` 是 quorum 的毒消息保险丝。
- 顺序只在"单队列 + 单消费者"下成立；`requeue`、优先级、重试都会破坏顺序。
- 幂等必须在应用侧做，broker 的 `redelivered` 标志不能当去重依据。

---

# 十、流控与背压：为什么积压几百万条也不会 OOM

> 本章对应源码：`deps/rabbit_common/src/credit_flow.erl`、`deps/rabbit/src/rabbit_limiter.erl`、`rabbit_queue_consumers.erl`、`rabbit_alarm.erl`、`rabbit_reader.erl`。

## 10.1 先说白话：背压是"四道闸门"，不是"一个队列上限"

把 RabbitMQ 想象成一条从 socket 到磁盘的流水线。任何一段处理不过来，都必须让上游停下来，否则数据只能堆在内存里。RabbitMQ 在四个位置设了闸门：

```
① TCP 窗口          ② credit flow            ③ limiter           ④ 资源告警
socket ──▶ reader ──▶ channel ──▶ queue_proc ──▶ msg_store/段文件
          ▲  停读      ▲  阻塞      ▲  阻塞        ▲  慢
          └──────────────┴─────────────┴─────────────┘
                额度反向传导：谁慢，谁的上游先停
```

这四道闸门的粒度、触发条件、可观测性都不同，理解它们的区别是排查"消息发不进去/消费变慢"的关键。

## 10.2 第二道：credit flow（进程间信用）

`credit_flow` 的模块注释把整条链讲得非常清楚（`credit_flow.erl:9-28`）：

```
%% Credit flow is controlled by a credit specification - a
%% {InitialCredit, MoreCreditAfter} tuple. For the message sender,
%% credit starts at InitialCredit and is decremented with every
%% message sent. The message receiver grants more credit to the sender
%% by sending it a {bump_credit, ...} control message after receiving
%% MoreCreditAfter messages.
%%
%% Credit flows left to right when process send messages down the
%% chain, starting at the rabbit_reader, ending at the msg_store:
%%  reader -> channel -> queue_process -> msg_store.
%%
%% If the message store has a back log, then it will block the
%% queue_process, which will block the channel, and finally the reader
%% will be blocked, throttling down publishers.
```

默认额度是 `{400, 200}`（`deps/rabbit/Makefile:78`）：初始 400 条，每收 200 条补一次。含义是"一个进程最多领先下游 400 条消息"。

一个精妙的设计是**"阻塞的传递性"**：如果一个进程既是发送者又是接收者，当它自己被下游阻塞时，它**不再给上游发信用**——所以只有"从 socket 读数据"的 reader 需要显式检查 `blocked/0`。这让背压像多米诺骨牌一样自动传导，而不需要每个进程都写"我要不要停"的逻辑。

## 10.3 第三道：limiter（channel 级投递配额）

`rabbit_limiter` 是**每个 channel 一个进程**，负责"这个 channel 上的所有队列，一共能同时投多少条未 ack 的消息"。它把 AMQP 0-9-1 的 `basic.qos prefetch`、RabbitMQ 的 consumer prefetch 扩展、AMQP 1.0 的 link credit **统一成一个"volume"计数**（`rabbit_limiter.erl:9-100`）：

- channel 告诉 limiter "prefetch 上限是多少"（`limit_prefetch/3`）；
- 队列每次想投递，先问 `can_send/3`：volume 是否超限、消费者是否还有信用；
- 投递成功后 volume+1；消费者 ack 后 `ack_from_queue/3` 让 volume-1，并唤醒被阻塞的队列；
- 队列在投递时捕获"当前信用"，如果 limiter 变为 active，channel 会调用 `activate_limit_all/2` 通知所有队列。

为什么 limiter 要独立成进程？注释给了两个理由：**关注点分离**（channel 本身可能忙于发布，不该再承担配额仲裁）、**效率**（队列可以本地缓存信用状态，limiter 不活跃时完全不交互）。代价是"limiter 从 active 变 inactive 后不会反向通知队列"——注释坦言这是一个已知的、很少触发的优化缺口。

## 10.4 第四道：队列与存储

- **队列内部**：classic 队列给每个消费者一个"未发送消息上限"，默认 **200**（`rabbit_queue_consumers.erl:25-26` 的 `?DEFAULT_UNSENT_MESSAGE_LIMIT`）。即使消费者网络很慢，队列也不会把几万条消息一次性塞进它的 mailbox。
- **共享存储**：队列向 `rabbit_msg_store` 写消息要消耗信用；store 处理不过来时阻塞队列进程，进而沿 credit 链向上传导。
- **paging**：内存超过 `vm_memory_high_watermark`（默认 0.6）时，队列把内存中的消息体尽量写到段文件并释放（第五章 5.8）。

## 10.5 第一道与总闸：TCP 停读与资源告警

`rabbit_alarm` 只有一类告警：**节点级资源告警（内存、磁盘）**，且**集群传播**——任何一个节点告警，整个集群停止发布（`rabbit_alarm.erl:9-20` 的注释）。这个设计很激进但合理：集群里只要有一个节点快写满磁盘，继续往它上面路由消息就是灾难，不如全局暂停。

告警触发后的行为：

1. 所有发布连接收到 `connection.blocked`（如果客户端声明了该 capability）；
2. reader 停止从 socket 读取（TCP 窗口收缩，发送方被内核阻塞）；
3. 已建立的生产者 confirm 延迟返回，客户端库通常表现为 `basic.publish` 阻塞。

**这正是"积压不 OOM"的最终答案**：不是 RabbitMQ 能无限缓冲，而是它会在内存达到 60% 时**主动让生产者停下来**。所以线上看到"消息发不进去、连接 blocked"，第一反应不该是"RabbitMQ 挂了"，而是"消费者太慢 / 磁盘快满了 / 队列积压了"。

## 10.6 4.x 的演进：credit API v2

4.0 的特性开关描述里第一条就是 "credit API v2 between classic / quorum queue client and classic / quorum queue server"（`rabbit_core_ff.erl:191-199`）。它的意义不在于改了数字，而在于**把"队列进程 ↔ 协议会话进程"之间的信用与确认交互，从 0-9-1 时代的私有消息格式，换成了 classic/quorum 共用的一套协议**：信用申请、投递、确认、拒绝、退回都用同一组消息表达，`credit()` 就是一个 `uint()`（`rabbit_queue_type.hrl:12`）。没有这层统一，4.0 之后 AMQP 1.0 的 session 不可能直接驱动 classic 队列。

## 本章小结

- 背压是四道闸门：TCP 停读、credit flow（400/200）、limiter（prefetch/link credit 统一为 volume）、队列 unsent 上限（200）与存储信用。
- credit flow 的"阻塞传递性"让背压自动从磁盘传导到 socket，只有 reader 需要显式检查阻塞。
- limiter 独立成进程，把 0-9-1 的 prefetch 与 1.0 的 link credit 统一为"channel 级未 ack 配额"。
- 内存/磁盘告警是**集群级**的：一个节点告警，全集群停发布，并通过 `connection.blocked` 通知客户端。
- 积压不 OOM 的原因不是"能缓冲"，而是"会刹车"；发布阻塞是保护机制，不是故障。

---

# 十一、扩展、运维与可观测

> 本章对应源码：`rabbit_boot_steps.erl`、`rabbit_registry.erl`、`rabbit_policy.erl`、`rabbit_event.erl`、`deps/rabbitmq_management`、`deps/rabbitmq_prometheus`。

## 11.1 插件机制：boot step 依赖图

RabbitMQ 的启动不是"按顺序调用一堆 init"，而是**声明式依赖图**。每个模块可以声明：

```erlang
-rabbit_boot_step({?MODULE,
                   [{description, "exchange type topic"},
                    {mfa, {rabbit_registry, register, [exchange, <<"topic">>, ?MODULE]}},
                    {requires, rabbit_registry},
                    {enables, kernel_ready}]}).
```

`rabbit_boot_steps` 收集所有模块的 `rabbit_boot_step` 属性，构建有向图，`digraph_utils:topsort` 拓扑排序后依次执行（`rabbit_boot_steps.erl:56-104`）。如果依赖成环、步骤重名、或 `mfa` 里的函数未导出，启动直接失败——这是"早失败"的设计。

插件（plugin）本质上是"带 boot step 的 Erlang 应用"：`rabbitmq_management` 注册 HTTP handler，`rabbitmq_federation` 注册 upstream 参数与链接进程，`rabbitmq_shovel` 注册 worker。启用插件 = 把应用加入启动列表，boot step 自动把它插到正确位置。这种设计让"核心"非常小，几乎所有功能都是可选插件。

## 11.2 策略、参数与操作员策略

- **policy**：按"名字正则"批量给队列/exchange 套参数（TTL、max-length、DLX、HA 等）。同一对象同时只有一条 policy 生效，按 `priority` 决定优先级；`apply-to` 可选 `queues`/`exchanges`/`all`（`rabbit_policy.erl:11-26`）。
- **runtime parameter**：按"component + name"存任意结构化参数，federation/shovel 用它存 upstream 配置。
- **operator policy**：运维侧策略，优先级高于用户 policy，用于"强制"某些限制（如禁止某类队列设置无限 TTL）。

策略的校验是**类型感知**的：`rabbit_policy:validate/5` 会调用对应队列类型的 `capabilities/0`，拒绝不兼容的组合（例如给 classic 队列设 `delivery-limit`）。这是 4.x 相比 3.x 的一处体验改进——过去这种错误是静默的。

## 11.3 管理面：HTTP API、CLI、Prometheus、事件

| 入口 | 用途 | 特点 |
|---|---|---|
| `rabbitmqctl` | 命令行管理（声明、查询、迁移、诊断） | Erlang CLI，直连节点，功能最全 |
| HTTP API（management 插件） | 自动化、UI、集成 | REST/JSON，适合平台化 |
| Prometheus（prometheus 插件） | 指标采集 | `/metrics` 端点，聚合 + 详细两种粒度 |
| `rabbitmq-diagnostics` | 诊断（状态、健康检查、GC、FD） | 只读，安全 |
| 事件（`rabbit_event`） | 内部事件总线 | 插件/审计/ tracing 的基础 |

一个实用技巧：`rabbitmq-diagnostics observer` 可以打开 Erlang 的 observer GUI（需要图形环境），直接看进程树、ETS、调度器——排查"哪个队列进程在吃 CPU"比看指标快得多。

## 11.4 关键指标与告警阈值

按"症状 → 指标"组织，比按模块列更有用：

| 症状 | 关键指标 | 建议告警 |
|---|---|---|
| 消费跟不上 | `messages_ready` 持续上升、`message_stats.deliver_get_rate` 下降 | ready > 阈值持续 5 分钟 |
| 消费者卡住 | `messages_unacknowledged` 高且不降 | unacked 持续 > prefetch × 消费者数 |
| 发布被阻塞 | `connection.blocked` 事件、`rabbitmq_alarms_memory_used_watermark` | 任一节点告警即告警 |
| 内存压力 | `rabbitmq_process_resident_memory_bytes`、`erlang_vm_memory_bytes_total` | > 水位 80% |
| 磁盘压力 | `rabbitmq_disk_space_available_bytes` | < 2 × `disk_free_limit` |
| quorum 不健康 | `rabbitmq_raft_*`（term、commit index、members）、队列 `state=down` | 任一 quorum 队列 down |
| stream 落后 | `rabbitmq_stream_*`（committed offset、replicas） | 副本落后 > 阈值 |
| FD 耗尽 | `rabbitmq_process_open_fds` | > 上限 80% |
| 队列进程堆积 | `erlang_processes_used`、run queue | 进程数突增 |

**指标命名的版本差异**：4.x 的 Prometheus 指标前缀与 3.x 有调整（quorum 的 raft 指标在 4.2 改过），升级后要同步更新 Grafana 面板（官方推荐面板 11340）。

## 11.5 常见故障模式与排查路径

| 现象 | 最可能原因 | 排查动作 |
|---|---|---|
| 发布变慢/阻塞 | 内存或磁盘告警、消费者太慢、队列满 | `rabbitmq-diagnostics alarms`、看 `messages_ready` |
| 消息"发了但没收到" | 无 binding、mandatory 未开、exchange 名错 | 查 `messages_unroutable_dropped`、开 mandatory |
| 消费者反复重连 | 心跳超时（处理阻塞）、网络抖动、prefetch 过大 | 看连接关闭原因、调大 heartbeat、降 prefetch |
| 队列突然消失 | auto-delete + 最后消费者断开、节点重启未持久化 | 查队列声明参数、节点日志 |
| quorum 队列不可用 | 多数派节点 down、Raft 选主中 | `rabbitmq-queues quorum_status`、看成员 |
| 磁盘暴涨 | classic 段未回收（消费但未整段释放）、共享 store 碎片、stream 未设 retention | 看 `rabbitmqctl list_queues` 与数据目录 |
| CPU 单核打满 | 单队列热点（每队列一进程）、大量 binding 匹配、quorum fsync | 看进程 CPU、拆队列、加消费者 |
| 集群脑裂/元数据不一致 | 网络分区未恢复、Raft 少数派 | 恢复网络，等 Raft 收敛；不要强行 `force_boot` |

## 本章小结

- 插件机制是"声明式 boot step 依赖图"，核心极小，功能皆插件；依赖成环或 MFA 缺失会在启动时直接失败。
- policy/runtime parameter/operator policy 是三层配置体系，策略校验会参考队列类型的能力矩阵。
- 管理面有 CLI、HTTP API、Prometheus、事件四条通路，排查时按"症状 → 指标"而不是按模块找。
- 绝大多数"RabbitMQ 变慢"的根因是背压（消费者慢/磁盘满），不是 broker 本身；先看 alarms 与 ready/unacked。

---

# 十二、贯通视图、选型与附录

## 12.1 一条消息的一生（AMQP 0-9-1 → quorum 队列）

```
① 客户端 basic.publish(exchange=orders, rk=order.created, persistent)
      │  METHOD + HEADER + BODY 帧，frame_max 128KB
      ▼
② rabbit_reader 解析帧 → rabbit_channel:handle_method
      │  鉴权、vhost 校验、exchange 存在性校验
      ▼
③ channel 调 exchange:route/3
      │  direct：ETS 精确查 {exchange, rk}；topic：trie 匹配
      ▼
④ 得到目标队列列表 [Q1, Q2]
      │  rabbit_queue_type:deliver(Qs, Msg, Options)
      ▼
⑤ Q1（quorum）：rabbit_fifo_client:enqueue → ra:process_command
      │  leader 写 WAL → 复制 followers → 多数派 commit
      │  apply #enqueue → 消息进入 rabbit_fifo_pq
      ▼
⑥ Q1 回 {confirm, SeqNo}；Q2 同样；channel 的 rabbit_confirms 集合空
      ▼
⑦ channel 发 basic.ack 给生产者（此时才"发布成功"）
      │
      ▼
⑧ 消费者已 attach，有 credit：queue 进程 checkout → 发送 deliver
      │  消息进入 unacked（checked_out），delivery-count +1
      ▼
⑨ 消费者处理完 → basic.ack → #settle 命令进 Raft
      │  apply #settle → 从 checked_out 移除 → 日志可截断
      ▼
⑩ 消息"消失"（quorum 里是日志段被快照截断；classic 里是索引段回收）
```

这条链路里有三个"等待点"，也是三个延迟来源：**多数派 commit（⑤）**、**confirm 聚合（⑥）**、**消费者处理（⑨）**。优化吞吐就是优化这三个点的批量程度；优化延迟就是减少它们的往返次数。

## 12.2 选型决策树

```
需要重放历史 / 多消费者各自进度 / 超大吞吐？
├── 是 → stream（super stream 分区；注意 255 个位点上限）
└── 否 → 需要高可用（节点故障不丢、不中断）？
        ├── 是 → quorum（3 副本起；接受多数派写延迟）
        └── 否 → 队列数量巨大 / 低流量 / 极致低延迟？
                ├── 是 → classic（单节点，注意无 HA、无 delivery-limit）
                └── 否 → quorum（默认推荐）
```

补充判断：

- **RPC / 请求响应**：classic + Direct Reply-To（低延迟），或 quorum（可靠优先）。
- **延迟消息**：4.4 起 quorum 支持 `x-opt-delivery-time`；更早版本用 `x-delayed-message` 插件或 TTL + DLX。
- **优先级**：classic 支持 `x-max-priority`（0-255，实际建议 ≤10）；quorum 4.3 起支持严格优先级；stream 不支持。
- **超大消息（>100MB）**：不要走 MQ，用对象存储 + 传引用。

## 12.3 参数速查表（本快照实测默认值）

| 参数 | 默认值 | 位置 | 说明 |
|---|---|---|---|
| `frame_max` | 131072 | `Makefile:23` | 单帧上限 |
| `channel_max` | 256 | `Makefile:25` | 每连接 channel 上限 |
| `heartbeat` | 60 | `Makefile:29` | 心跳秒数 |
| `max_message_size` | 16777216 | `Makefile:109` | 单消息上限 16 MiB |
| `vm_memory_high_watermark` | 0.6 | `Makefile:17` | 内存水位 |
| `disk_free_limit` | 50 MB | `Makefile:19` | 磁盘下限 |
| `credit_flow_default_credit` | `{400, 200}` | `Makefile:78` | 进程间信用 |
| `msg_store_file_size_limit` | 16 MB | `Makefile:30` | 共享存储段大小 |
| `queue_index_embed_msgs_below` | 4096 | `Makefile:32` | 小消息内嵌阈值 |
| classic 索引段条目 | 4096 | `rabbit_classic_queue_index_v2.erl:1137` | 32B/条 |
| classic store 缓存 | 512000 B | `rabbit_classic_queue_store_v2.erl:575` | 写缓冲 |
| quorum 初始副本 | 3 | `rabbit_quorum_queue.erl:3221` | `quorum_cluster_size` |
| quorum `delivery-limit` | 20 | `rabbit_quorum_queue.erl:156` | 毒消息上限 |
| stream 段大小 | 500 MB | `osiris_log.erl:83` | `stream-max-segment-size-bytes` |
| stream tracking 上限 | 255 | `osiris_tracking.erl:20` | 每 stream 位点数 |
| consumer unsent 上限 | 200 | `rabbit_queue_consumers.erl:26` | 每消费者待发 |
| AMQP 1.0 link credit | 170 | `rabbit_amqp_session.erl:60` | 入站信用 |
| Khepri 快照间隔 | 50000 次写 | `rabbit_khepri.erl:302` | 元数据日志截断 |

## 12.4 源码导航（按问题找文件）

| 想搞清楚 | 读这些文件 |
|---|---|
| 启动顺序 / 插件 | `rabbit_boot_steps.erl`、`rabbit.erl`（boot step 列表）、`rabbit_registry.erl` |
| 连接与帧 | `rabbit_reader.erl`、`rabbit_binary_generator.erl`、`rabbit_command_assembler.erl` |
| 0-9-1 语义 | `rabbit_channel.erl`、`rabbit_confirms.erl`、`rabbit_queue_consumers.erl` |
| 1.0 语义 | `rabbit_amqp_reader.erl`、`rabbit_amqp_session.erl`、`mc.erl` |
| 路由 | `rabbit_exchange_type_*.erl`、`rabbit_db_binding.erl`、`rabbit_db_topic_exchange.erl` |
| 队列抽象 | `rabbit_queue_type.erl`、`rabbit_amqqueue.erl`、`rabbit_policy.erl` |
| classic 存储 | `rabbit_variable_queue.erl`、`rabbit_classic_queue_index_v2.erl`、`rabbit_classic_queue_store_v2.erl`、`rabbit_msg_store.erl` |
| quorum | `rabbit_fifo.erl`、`rabbit_fifo.hrl`、`rabbit_fifo_dlx.erl`、`rabbit_quorum_queue.erl`、`ra` 库 |
| stream | `rabbit_stream_queue.erl`、`rabbit_stream_coordinator.erl`、`osiris` 库 |
| 元数据 | `rabbit_khepri.erl`、`rabbit_db_*.erl`、`include/rabbit_khepri.hrl` |
| 背压 | `credit_flow.erl`、`rabbit_limiter.erl`、`rabbit_alarm.erl` |

## 12.5 学习路线

1. **第一周**：跑起来。单机 + 管理插件，用 Java/Python 客户端把 direct/topic/fanout、confirm、ack、DLX 各写一遍，理解 AMQP 语义。
2. **第二周**：读第二章 + 第三章，配合 Wireshark 抓 AMQP 帧，把"publish 三类帧""return 先于 ack"看清楚。
3. **第三周**：读第五章，用 `rabbitmqctl list_queues` 与数据目录对照，理解 `.qi`/`.qs`/`.sqs` 的对应关系。
4. **第四周**：读第六章，起 3 节点集群，杀掉一个节点观察 quorum 选主与客户端表现；读 `ra` 的 README 与 `ra_machine` 行为。
5. **第五周**：读第九章 + 第十章，做"消费者崩溃""磁盘打满""队列积压 100 万"三个实验，观察指标与背压。
6. **长期**：读 stream/osiris，理解日志型存储与 RabbitMQ 的边界；关注 4.x 的 release notes（每月都有行为变更）。

## 12.6 与 Kafka / RocketMQ / Pulsar 的对比

| 维度 | RabbitMQ | Kafka | RocketMQ | Pulsar |
|---|---|---|---|---|
| 定位 | 通用消息 broker + 路由 | 分布式日志/流平台 | 金融级消息（阿里系） | 云原生消息+流（存算分离） |
| 路由 | broker 端 exchange/binding（丰富） | 无（按 key 选分区） | 无（按队列） | 无（按 topic/分区） |
| 存储 | 每队列段文件 / Raft / osiris 三种 | 分区日志（ISR） | 单 CommitLog + ConsumeQueue | BookKeeper 账本（存算分离） |
| 消费模型 | push（長轮询伪装）/ pull | pull（消费者组） | pull（长轮询） | pull（多种订阅） |
| 消息删除 | ack 即删（stream 除外） | 按时间/大小保留 | 按时间保留 | 按时间/大小保留 |
| 顺序 | 单队列单消费者 | 单分区 | 单队列 | 单分区 |
| 延迟消息 | 4.4 quorum 原生 / 插件 | 不支持（外部实现） | 延迟级别 / 定时 | 支持（定时） |
| 事务消息 | 无（用 confirm + 本地表） | 事务（幂等生产者） | 半消息 + 回查 | 事务 |
| 多协议 | AMQP 0-9-1/1.0、MQTT、STOMP、stream | 自有协议 | 自有 + gRPC | 自有 + Kafka 兼容 |
| 典型规模 | 万级队列、十万级连接 | 千级分区、百万级 TPS | 万级队列、十万级 TPS | 多租户、弹性扩缩 |
| 运维复杂度 | 中（三种队列类型） | 中（依赖 ZK/KRaft） | 中（NameServer + Broker） | 高（Broker + BookKeeper + ZK） |

一句话选型：**要"消息怎么走"的灵活性选 RabbitMQ；要"数据怎么留"的吞吐与重放选 Kafka；要金融级事务与顺序选 RocketMQ；要多租户与存算分离选 Pulsar。**

## 附录 A：术语表

| 术语 | 含义 |
|---|---|
| vhost | 虚拟主机，命名空间与权限边界 |
| exchange | 路由器，按类型与 binding 决定消息去向 |
| binding | exchange → queue 的路由规则 |
| prefetch / QoS | 消费者未 ack 消息的窗口大小 |
| confirm | 发布确认，broker 接手消息后通知生产者 |
| DLX | 死信交换机，接收被拒绝/过期/超限的消息 |
| SAC | Single Active Consumer，单活消费者 |
| CQv2 | Classic Queue v2，4.x 唯一的经典队列实现 |
| quorum queue | 基于 Raft 的复制队列 |
| stream | 日志型队列，支持重放与多消费者位点 |
| osiris | stream 的存储/复制库 |
| ra | quorum 使用的 Raft 库 |
| Khepri | 基于 Raft 的树形元数据存储 |
| projection | Khepri 元数据在 ETS 中的只读镜像 |
| feature flag | 滚动升级用的功能开关 |
| boot step | 启动依赖图中的一个步骤 |

## 附录 B：4.x 特性开关与行为变更对照

| 开关 / 变更 | 影响 | 备注 |
|---|---|---|
| `rabbitmq_4.0.0` | credit API v2、cancel v2、quorum 命令 v4、mc 磁盘格式 v1、classic leader locator | 3.13 → 4.0 滚动升级的前提 |
| `khepri_db` | 元数据迁移到 Khepri | 4.2 新集群默认；4.3 收敛为唯一存储 |
| `topic_binding_projection_v4/v5` | topic 路由投影升级 | 升级期间旧投影仍可用 |
| `tie_binding_to_dest_with_keep_while_cond` | 绑定随目标队列级联删除 | Khepri 的 keep_while 条件 |
| `quorum_queue_deleting_state` | 删除中的 quorum 队列标记 | 4.4 引入 |
| `delivery-limit` 语义变更（4.3） | 改按 delivery-count，nack 不再计入 | 毒消息可能无限重投，需改 reject |
| `.sqs` v2 共享存储格式（4.4） | 新文件 v2，旧 `.rdq` 保留 | 存在 v2 文件不可降级到 4.3 |
| STOMP 独立协议（4.4） | 不再构建在 0-9-1 上 | 新增 `stomp.max_connections` |
| AMQP 1.0 容器 ID 独占（4.4） | sole connection 语义 | 新增 CLI 命令 |

---

> **文档状态**：初版，基于 `rabbitmq-server` master `d55aa89`（2026-12-04）。RabbitMQ 4.x 迭代较快，升级前请以对应版本的 release notes 与源码为准；本文所有默认值与行号仅对该快照精确。





