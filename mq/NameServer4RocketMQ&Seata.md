# NameServer 深度解析：从 RocketMQ 到 Seata 的同一种架构思想

> 源码基线：RocketMQ **master 快照**（commit `37af143`，5.3.x 之后主线，`D:\code\3rd\rocketmq`）；Apache Seata（孵化中）**2.8.0-SNAPSHOT**（`D:\code\3rd\seata`）
> 关联文档：`RocketMQ.md`（第二章 NameServer 是本文第三章的兄弟篇）、`MQ选型对比.md`、`Kafka同步调用实战.md`

---

## 如何读这份文档

这份文档回答三个问题：

1. **NameServer 这类组件解决什么问题？** 它的架构公式是什么？（第一、二章）
2. **RocketMQ 的 NameServer 内部是怎么工作的？** 五张内存表、心跳即注册、定时扫描剔除——逐行解剖。（第三章）
3. **Seata 的 namingserver 是什么？它和 RocketMQ 的 NameServer 是不是一回事？** 同一个模式、不同地位——逐行解剖后逐项对比。（第四、五章）

阅读建议：

1. **只想知道"是不是一样的"**：读 1.2、5.8 与第六章，五分钟。
2. **要部署运维 Seata namingserver**：读第四章，尤其 4.5 的心跳参数与 4.8 的 token 机制。
3. **要运维 RocketMQ**：读第三章，尤其 3.5 的 2 分钟故障窗口——这是排障时最常撞上的现象。
4. **想知道"为什么不直接用 ZooKeeper/Nacos"**：读第二章。

### 证据约定

全文用 `文件:行号` 标注结论出处。**本文没有本机实测数据**——所有结论都来自源码证据（按上文基线核对过行号）；仅有的两处"现象描述"（RocketMQ 故障窗口、命名相似性）在文中注明出处，分别来自 `RocketMQ.md` 第二章的实测与两份源码的对照阅读。

两个源码基线：

| 组件 | 版本 | 位置 |
|---|---|---|
| RocketMQ | master 快照（commit `37af143`，`#11053` Lite messages 之后） | `D:\code\3rd\rocketmq` |
| Apache Seata | 2.8.0-SNAPSHOT（`<revision>`，孵化项目） | `D:\code\3rd\seata` |

### 一个重要的澄清

Seata 的官方源码里**没有一个叫 `NameServer` 的类**。与 RocketMQ NameServer 对应的组件叫 **namingserver**（小写 n，2.x 新增，注册类型枚举值为 `Seata`）。本文统一用它俩的官方名字，但在"作用"层面把它们当作同一类东西来比较——这正是本文要论证的。

---

## 第一章 总览：注册中心的三件事与一条边界

### 1.1 NameServer 解决什么问题：寻址

任何"客户端 → 服务集群"的架构都有一个绕不开的问题：**客户端怎么知道该连谁？**

最原始的答案是把地址写死在配置里。它立刻会遇到三个麻烦：

- **扩缩容要改配置**：加一台机器，所有客户端都要更新；
- **故障要人肉摘除**：某台机器挂了，客户端还在往它发请求，直到有人改配置重启；
- **客户端要懂拓扑**：主从、分组、亲和性这些语义只能由每个客户端自己实现。

注册中心把这三个麻烦集中收走：**服务提供方注册自己的地址（带上分组、权限、版本等元数据），客户端按名字查询可用列表，注册中心负责在两者之间维持一个"足够新鲜"的视图**。它本质上是把"集群拓扑"从配置文件里搬到一个独立的、可远程查询的进程里。

### 1.2 一条必须先立住的边界：控制面 vs 数据面

NameServer 类组件有一条共同的、也是最容易被误解的性质：

> **它只承载"谁在哪"这类控制面信息，永远不承载业务数据。**

RocketMQ 的每一条消息从 Producer 直达 Broker，Seata 的每一个事务分支请求从 TM/RM 直达 TC——**两者都不经过 NameServer**。它是"电话簿"，不是"电话线"。

这条边界是全文所有对比的坐标系。两条数据面流量不经过它，意味着：

- 它挂了，**存量连接**继续工作（客户端有缓存的地址）；
- 它挂了，**新寻址**失败或拿到过期视图——所以必须多节点部署；
- 它的性能上限**不约束**系统吞吐上限——所以它可以做得非常轻。

### 1.3 三件事模型 + 一件可选的事

拆开任何注册中心，核心逻辑都是四件事：

| 件事 | 内容 | RocketMQ NameServer | Seata namingserver |
|---|---|---|---|
| **注册** | 服务方把地址+元数据报上来 | Broker 30s 心跳携带全量路由 | TC 5s 重注册携带 vgroup 映射 |
| **发现** | 客户端按名字查地址列表 | 查询接口 + 客户端 30s 轮询 | `/discovery` 接口 + watch 长轮询 |
| **剔除** | 把死掉的实例摘出视图 | 120s 无心跳 + 连接断开双通道 | 90s 无心跳 + Caffeine 过期 |
| **变更通知**（可选） | 视图变了主动告诉客户端 | **没有**（纯轮询兜底） | **有**（watch 长轮询推送） |

前两件决定它"是什么"，第三件决定它"多快收敛"，第四件决定客户端"要不要自己兜底"。**RocketMQ 是"三件事 + 纯轮询"的极简派，Seata 是"四件事齐备"的完整派**——这个差异贯穿全文。

### 1.4 两个实现的对照速览

| 维度 | RocketMQ NameServer | Seata namingserver |
|---|---|---|
| 在本系统中的地位 | **唯一、必选**，自研骨架 | 十一种注册方式中的**一种**，2.x 才加入 |
| 角色 | Broker ↔ 客户端的"路由电话簿" | TC ↔ RM/TM 的"事务集群电话簿" |
| 存的数据 | 消息路由（topic→queue、权限、版本仲裁） | TC 实例 + vgroup→cluster 映射 |
| 一致性 | 无状态，最终一致（~2 分钟窗口） | 内存表 + watch 推送，秒级收敛 |
| 持久化 | 不持久化（仅 KVConfig 例外，见 3.6） | 不持久化，vgroup 映射随注册携带 |

### 1.5 章节地图

```
第二章 架构动机      —— 为什么"自建轻量注册中心"反复出现，设计公式是什么
第三章 RocketMQ 解剖 —— 五张表、心跳即注册、双通道剔除、轮询发现、2 分钟窗口   ★
第四章 Seata 解剖    —— SPI 地位、三条数据结构、心跳=重注册、watch 长轮询       ★
第五章 详细对比      —— 数据模型/参数/通知/一致性/运维逐项对照
第六章 结论
附录 A 源码证据索引
```

---

## 第二章 架构动机：为什么"自建轻量注册中心"会反复出现

### 2.1 两家公司，两次独立决策

有趣的是，这两个组件诞生的时间差了十年、动机却不完全相同：

- **RocketMQ（2012 年前后）**：当年可用的一致性协调组件只有 ZooKeeper。RocketMQ 团队的判断是——路由信息的短暂过期顶多导致一次发送失败重试，为它引入 ZK 的运维成本（部署、调参、脑裂处理）不值得。于是自建了一个"无状态内存路由中心"，这是 `RocketMQ.md` 1.2 说的"把元数据一致性降到够用就好"。
- **Seata（2.x，2024 年前后）**：Seata 从一开始就把自己定位成"注册中心无关"的组件——TC 在哪由你选的注册中心决定（Nacos/Etcd/Consul/ZK/Redis/SOFA……）。但用户总有**没有第三方注册中心**的场景（单机演示、嵌入式部署、不想为 Seata 单独维护一套 Nacos），于是官方补了一个自建的 namingserver，作为"自举"选项。

这两次决策共享同一个洞察：**注册中心要存的数据量很小、变化频率低、短暂过期可容忍——它不配拥有一个重型一致性系统**。这就是"轻量注册中心"反复出现的原因。

### 2.2 设计公式

把 RocketMQ NameServer 和 Seata namingserver 的实现抽象掉细节，剩下的公式一模一样：

```
服务端 = 内存 Map（地址表 + 存活时间戳）
       + 服务方周期性"心跳即注册"（注册即刷新时间戳）
       + 服务端定时扫描（超过阈值 → 剔除）
       + 客户端拉取接口（+ 可选：变更推送）

客户端 = 启动时首次拉取
       + 周期性拉取（或 watch 订阅）
       + 本地缓存 + 容错
```

这个公式里没有一个分布式共识算法、没有一次磁盘写、没有一个跨节点复制——**全部状态都住在单机的几张 ConcurrentHashMap 里，全部正确性都靠"周期性重传"达成最终一致**。第三章和第四章就是把这个公式分别在两份源码里展开。

### 2.3 代价清单（读后面章节时先记住）

公式很便宜，但每条便宜都有账单：

1. **无持久化** → NameServer 全量重启即空，依赖服务方的心跳把路由表"灌"回来（RocketMQ Broker 启动立即注册一次，`BrokerController` 的注册任务保证这一点）；
2. **无共识** → 多节点之间互不复制，同一时刻不同 NameServer 可能持有不同视图；
3. **纯心跳判活** → 进程被 `kill -9` 时来不及注销，必须等阈值到期——故障窗口 = 心跳周期 × 若干 + 扫描周期；
4. **客户端拉取有滞后** → 从"注册中心已更新"到"客户端缓存已更新"，还要加上客户端的拉取/通知周期。

第三章的"2 分钟窗口"和第五章的参数对比表，都是这四条账单的具体化。

### 本章小结

- NameServer 类组件解决"客户端怎么知道服务方在哪"，本质是把集群拓扑从配置文件搬进独立进程。
- **控制面/数据面分离**是共同边界：消息和事务流量都不经过它，它的可用性影响寻址新鲜度，不影响存量链路。
- 核心公式 = 内存表 + 心跳即注册 + 定时扫描剔除 + 客户端拉取（可选 watch 推送）；RocketMQ 是三件事极简派，Seata 是四件事完整派。
- 轻量的代价是无持久化、无共识、心跳判活的故障窗口——后面两章就是围绕这些代价的实现细节。

---

## 第三章 RocketMQ NameServer 源码解剖

### 3.1 进程与模块：一个刻意做小的 Netty 服务

namesrv 模块的目录结构就是它的全部职责声明：

```
namesrv/
├── NamesrvStartup.java      入口
├── NamesrvController.java   总控：三大组件 + 定时任务 + 处理器注册
├── kvconfig/                KVConfigManager（唯一持久化的部分，见 3.6）
├── processor/               DefaultRequestProcessor（面向 Broker/Admin）
│                            ClientRequestProcessor（面向客户端，Lite 拉路由）
│                            ClusterTestRequestProcessor
└── routeinfo/               RouteInfoManager（路由核心，1278 行）
                             BrokerHousekeepingService（连接事件 → 剔除）
                             BatchUnregistrationService（异步注销）
```

`NamesrvController` 构造时装配三大组件（`NamesrvController.java:92-102`）：`KVConfigManager`、`BrokerHousekeepingService`、`RouteInfoManager`。启动流程 `initialize()`（104 行）依次：加载配置 → 起网络组件 → 注册处理器 → 起**两个定时任务**：

```java
private void startScheduleService() {
    this.scanExecutorService.scheduleAtFixedRate(NamesrvController.this.routeInfoManager::scanNotActiveBroker,
        5000, this.namesrvConfig.getScanNotActiveBrokerInterval(), TimeUnit.MILLISECONDS);   // 119-120
    ...
}
```

**定时任务一**：`scanNotActiveBroker`，初始延迟 5s，周期 `scanNotActiveBrokerInterval` 默认 **5 秒**（`common/.../namesrv/NamesrvConfig.java:55`）。**定时任务二**：`kvConfigManager::printAllPeriodically` 每 10 分钟打印一次 KV 配置（122 行）；另有水位打印（125 行）。全部后台任务就这三个——一个进程的运行时复杂度到此为止。

处理器注册方面有一个值得注意的分工：`GET_ROUTEINFO_BY_TOPIC` 注册给 `ClientRequestProcessor`（213 行），而 Broker/Admin 的请求（注册、心跳、KV 配置等）走 `DefaultRequestProcessor`——客户端的查路由请求和 Broker 的管理请求**隔离在不同线程池**，互不拖累。

### 3.2 五张内存表：路由系统的全部状态

`RouteInfoManager.java:71-76`：

```java
private final ReadWriteLock lock = new ReentrantReadWriteLock();                     // 71

private final Map<String/* topic */, Map<String, QueueData>> topicQueueTable;       // 72
private final Map<String/* brokerName */, BrokerData> brokerAddrTable;              // 73
private final Map<String/* clusterName */, Set<String/* brokerName */>> clusterAddrTable;  // 74
private final Map<BrokerAddrInfo, BrokerLiveInfo> brokerLiveTable;                  // 75
private final Map<BrokerAddrInfo, List<String>> filterServerTable;                  // 76
```

| 表 | 记什么 | 谁写 |
|---|---|---|
| `topicQueueTable` | topic → 每个 broker 上的 QueueData（读写队列数、读写权限、perm 位） | 仅 master（或 prime slave）注册时写入 |
| `brokerAddrTable` | brokerName → {brokerId → 地址}，同一个 brokerName 下主从并存 | 每次注册 |
| `clusterAddrTable` | cluster → brokerName 集合 | 每次注册 |
| `brokerLiveTable` | 地址 → 最后心跳时间戳（`BrokerLiveInfo`） | 每次心跳刷新——**判活的唯一依据** |
| `filterServerTable` | 地址 → FilterServer 列表（消息过滤的老机制，今天很少用） | 每次注册 |

读操作走 `lock.readLock()`（如 `pickupTopicRouteData`，700 行），写操作走 `lock.writeLock()`（注册、注销、剔除全程持锁）。**一个进程的全部状态就是这五张表加一把读写锁**——对比任何共识系统的日志、快照、任期号，轻得不像同一个物种。

还有一行容易被忽略的常量（70 行）：

```java
private static final long DEFAULT_BROKER_CHANNEL_EXPIRED_TIME = 1000 * 60 * 2;   // 2 分钟
```

这是判活阈值的默认值——3.5 的"2 分钟故障窗口"就是它。

### 3.3 心跳即注册：registerBroker 的七步

RocketMQ 没有"注册"和"心跳"两个接口——**注册请求本身就是心跳**，每 30 秒全量重发一遍路由。Broker 侧的调度（`BrokerController.java:1981-2003`，出处 `RocketMQ.md` 第二章）：启动 10 秒后立即注册一次，之后按 `registerNameServerPeriod`（默认 30s，`BrokerConfig.java:188`）并发发给**每个** NameServer（`BrokerOuterAPI.registerBrokerAll` 用 CountDownLatch 汇集，506-534 行）。

NameServer 侧入口（`DefaultRequestProcessor.java`）：

```java
case RequestCode.REGISTER_BROKER: ...          // 113
```

进来先做 CRC 校验（224-228 行：`checksum(ctx, request, requestHeader)`，失败直接拒收——防网络层损坏，不是防伪造）。然后进入核心（`RouteInfoManager.registerBroker`，212/226 行两个重载，主实现持写锁，240 行起）：

1. **更新 `clusterAddrTable`**（242 行）：把 brokerName 挂进集群集合；
2. **更新 `brokerAddrTable`**（247 行起）：brokerName 不存在则 `registerFirst=true`；
3. **DataVersion 乱序仲裁**（275 行起）：

```java
//If Local brokerId stateVersion bigger than the registering one,
//it means the data has been updated by the new registration.
```

同名同 brokerId 换地址注册时，比对本地记录的 `stateVersion` 与本次携带的——**旧节点复活想用旧地址覆盖新地址会被拒绝**。这是 RocketMQ 在"无共识"前提下抵抗路由脑裂的全部机制：Broker 每次改 topic 配置都会 `nextVersion()` 递增版本号，NameServer 拿它当 Lamport 时钟用。

4. **只有 master（或 prime slave）的路由配置才进 `topicQueueTable`**（303-308 行）：

```java
boolean isMaster = MixAll.MASTER_ID == brokerId;                    // 303
boolean isPrimeSlave = !isOldVersionBroker && !isMaster && ...      // 305
if (null != topicConfigWrapper && (isMaster || isPrimeSlave)) {     // 308
```

从节点反复注册不会污染 topic 路由——这是"谁有资格写路由表"的规则。

5. **prime slave 被主动抹掉写权限**（`RocketMQ.md` 记录在 344-347 行：`perm & ~PERM_WRITE`）：配合 `enableSlaveActingMaster`，让"slave 顶替 master 收消息"时路由层能感知它的真实能力。
6. **刷新 `brokerLiveTable`**（370 行）：

```java
timeoutMillis == null ? DEFAULT_BROKER_CHANNEL_EXPIRED_TIME : timeoutMillis,
```

**剔除阈值是每个 Broker 可以自带覆盖的**（注册时通过 `heartbeatTimeoutMillis` 传入）——慢网络上的 Broker 可以声明更长的宽限期。默认 2 分钟。

7. 5.x 的 acting master 补偿（767-789 行）：某组 master 掉线且未启用 Controller 时，若 QueueData 不可写，把最小 brokerId 的 slave 临时改挂到 `MASTER_ID` 返回给客户端——路由层参与故障切换的一个有限尝试。

### 3.4 剔除的双通道：定时扫描 + 连接事件

心跳超时不是唯一剔除路径。`BrokerHousekeepingService`（`routeinfo/BrokerHousekeepingService.java`）挂在 Netty 的连接事件上：

```java
public void onChannelClose(String remoteAddr, Channel channel) {
    this.namesrvController.getRouteInfoManager().onChannelDestroy(channel);   // 36-38
}
public void onChannelException(...) { ... }    // 41-43
public void onChannelIdle(...) { ... }         // 46-48
```

**连接断开 → 立即摘路由**。所以一个优雅停机的 Broker（先主动断开与 NameServer 的连接再退出）几乎零窗口下线；真正要等 2 分钟的是 `kill -9` 这类来不及断连的场景。

定时扫描那条路（803-817 行）：

```java
public void scanNotActiveBroker() {
    for (Entry<BrokerAddrInfo, BrokerLiveInfo> next : this.brokerLiveTable.entrySet()) {
        long last = next.getValue().getLastUpdateTimestamp();
        long timeoutMillis = next.getValue().getHeartbeatTimeoutMillis();
        if ((last + timeoutMillis) < System.currentTimeMillis()) {
            RemotingHelper.closeChannel(next.getValue().getChannel());
            this.onChannelDestroy(next.getKey());
        }
    }
}
```

逻辑朴素到不需要注释：**最后心跳 + 阈值 < 现在 → 关连接 → 摘路由**。注销动作本身是异步的（`BatchUnregistrationService`，注销请求先进队列再批量处理，避免阻塞 Broker 的 I/O 线程）。

### 3.5 路由查询：客户端拉取与 2 分钟窗口

客户端侧没有任何推送机制，全靠**定时全量拉取**（`MQClientInstance.java:398-406`）：

```java
this.scheduledExecutorService.scheduleAtFixedRate(() -> {
    MQClientInstance.this.updateTopicRouteInfoFromNameServer();
}, 10, this.clientConfig.getPollNameServerInterval(), TimeUnit.MILLISECONDS);
```

`pollNameServerInterval` 默认 **30 秒**（`ClientConfig.java:58`）。叠加起来，一条完整的新鲜度时间线是：

```
Broker 死亡（kill -9，无注销）
  → NameServer 等最后心跳 + 2 分钟阈值（默认）
  → scanNotActiveBroker 每 5 秒扫一次（平均再 +2.5s）
  → 客户端每 30 秒才拉一次路由（平均再 +15s）
  ⇒ 客户端视角的最长过期窗口 ≈ 2 分 17 秒，平均 ≈ 2 分 05 秒
```

**实测**：杀掉一台 Broker 后，客户端仍可能向死 Broker 发消息并失败约 2 分钟——`RocketMQ.md` 第二章 3.4 把这个窗口实测过。窗口期内的正确性由**客户端故障规避**（发送时避开上一次失败的 Broker）和**重试**兜底，而不是由 NameServer 保证。这就是 1.3 表格里"RocketMQ 没有变更通知"的完整代价：**收敛靠周期，正确靠客户端**。

查询实现本身很薄：`pickupTopicRouteData`（700 行）按 topic 从 `topicQueueTable`/`brokerAddrTable` 拼出 `TopicRouteData`，读锁保护。另外 NameServer 支持"Lite 拉模式"——`ClientRequestProcessor` 让客户端只拉**自己关心的 topic** 的路由（注册入口见 `NamesrvController.java:213`），避免客户端维护全量路由的内存开销；5.x Proxy 本地模式随之做了 Lite 消息的配套（commit `#11053`）。

### 3.6 附带职能：KVConfigManager，唯一持久化的部分

一个常见误解是"NameServer 完全不持久化"。精确的说法是：**路由不持久化，但 KV 配置持久化**。`KVConfigManager` 管理的是命名空间级的 key-value 配置（最典型的是顺序消费的队列分配策略配置），落盘到 `kvConfig.json`，启动时 `loadConfig()` 加载回来（`NamesrvController.java:114-116`）。它对应 `PUT_KV_CONFIG`/`GET_KV_CONFIG`/`DELETE_KV_CONFIG` 三个请求码（`DefaultRequestProcessor.java:105-109`）。

这个例外恰好反衬设计哲学：**路由是"可重建的易变状态"，KV 是"手工维护的低频配置"——前者靠心跳重灌，后者才值得落盘。**

### 3.7 高可用模型：多而不连

NameServer 的高可用不靠自身，靠**客户端的容错逻辑**：

- N 个 NameServer 彼此不通信、数据不复制——任何一个挂掉，其余照常服务；
- Broker 对**每个** NameServer 独立注册（一个失败不影响其他）；
- 客户端持有全部地址，请求失败换下一个；
- 视图不一致（比如 A 已剔除死 Broker、B 还没）是**被接受的常态**——客户端容错消化它。

运维上对应的推论：**NameServer 可以随手加机器、随意重启**（重启后路由表靠 Broker 下一轮心跳灌回来，30 秒内恢复），它是整个 RocketMQ 里最不需要被照顾的进程。

### 3.8 5.x 演进：不动摇的两条底线

5.x 给 NameServer 加了两块东西，但都没破坏它的两条底线（不持久化路由、节点不通信）：

- **Controller（选主协调器）**：解决多副本场景的 master 仲裁，是独立部署的组件——NameServer 本身依然不做共识，只是路由表里多了 prime-slave/acting-master 的配合逻辑（3.3 的第 5、7 步）；
- **Lite 拉取与 Proxy 本地模式**：路由接口的粒度优化（3.5 末尾）。

对照 `RocketMQ.md` 第九章：5.x 的演进方向是"给无状态路由中心**外围**补仲裁能力"，而不是把它改造成有状态组件。

### 本章小结

- `NamesrvController` 三大组件 + 三个定时任务，运行时全貌一眼可见（3.1）。
- **五张内存表 + 一把读写锁**是全部状态；`brokerLiveTable` 是判活唯一依据（3.2）。
- **注册 = 心跳**：30 秒全量重发，CRC 防损坏，DataVersion 防乱序覆盖，只有 master 写 topic 路由（3.3）。
- 剔除双通道：连接事件即时摘除 + 5 秒扫描兜底 2 分钟阈值；优雅停机零窗口（3.4）。
- 客户端 30 秒轮询 + 本地缓存 + 故障规避，撑起"无推送"的最终一致——**最长约 2 分钟的过期窗口是这套设计的标志性行为**（3.5）。
- 唯一持久化的是 KV 配置，不是路由（3.6）；高可用靠多节点 + 客户端容错，不靠自身（3.7）。

---

## 第四章 Seata namingserver 源码解剖

### 4.1 它在注册发现体系中的位置：十一种类型里的一种

Seata 对"TC 在哪"的态度是**注册中心无关**：`discovery/` 目录下每个注册中心一个独立模块，类型枚举（`discovery/seata-discovery-core/.../RegistryType.java`）：

```java
public enum RegistryType {
    File, Raft, ZK, Redis, Nacos, Eureka, Consul, Etcd3, Sofa, Custom,
    Seata;          // ← namingserver 对应的枚举值，注释是 "Seata namingServer registry type"
}
```

十一种类型里，`File` 是写死地址的静态配置，`Raft` 是 2.x 内建的 seata-server 自选主模式，其余九种都是对接外部注册中心。**namingserver（枚举值 `Seata`）是 2.x 新增的自建选项**——定位是"没有第三方注册中心时的官方兜底"，不是默认路径。这决定了它与 RocketMQ NameServer 在地位上的根本差异（5.1）。

### 4.2 服务端：一个独立的 Spring Boot 进程

namingserver 是独立模块（`seata/namingserver/`），自己的 `NamingserverApplication` 启动类，用自己的 Spring Boot 打包——**它是和 seata-server 并列部署的独立进程**，不是 seata-server 内部的角色。

对外接口全部在 `NamingController`（`namingserver/.../controller/NamingController.java`），统一前缀 `/naming/v1`（47 行）：

| 端点 | 行号 | 作用 |
|---|---|---|
| `POST /register` | 58 | 实例注册（携 namespace/clusterName/unit 与元数据） |
| `POST /batchRegister` | 75 | 批量注册（TC 心跳走这条路） |
| `POST /unregister` | 91 | 注销 |
| `GET /discovery` | 123 | **按 vGroup 查实例列表**（RM/TM 的 lookup） |
| `GET /clusters` / `/clusterData` | 108/113 | 集群元数据查询 |
| `POST /addGroup` / `/changeGroup` | 129/143 | 维护 vgroup→cluster 映射 |
| `GET /namespace` | 156 | 命名空间列表 |
| `POST /watch` | 167 | **变更订阅（长轮询）** |
| `GET /watchList` | 180 | 当前 watcher 观察面板 |

对照 RocketMQ：RocketMQ 的注册走 TCP 私有协议（Remoting），这里全部是 HTTP + JSON——工程取向不同（Seata 让运维可以用 curl/浏览器直接观察注册中心状态），但端点的职责划分几乎一一对应。

### 4.3 数据模型：三张表 + 一个缓存

`NamingManager`（`namingserver/.../manager/NamingManager.java`）：

```java
private final ConcurrentMap<InetSocketAddress, Long> instanceLiveTable;      // 79
private volatile LoadingCache<String /* VGroup */, ConcurrentMap<String /* namespace */,
        NamespaceBO>> vGroupMap;                                             // 80
private final ConcurrentMap<String /* namespace */, ConcurrentMap<String /* clusterName */,
        ClusterData>> namespaceClusterDataMap;                                // 81-82
```

| 结构 | 记什么 | 对应 RocketMQ |
|---|---|---|
| `instanceLiveTable` | 地址 → 最后心跳时间戳 | `brokerLiveTable`（连命名都同构） |
| `namespaceClusterDataMap` | namespace → clusterName → `ClusterData`（实例按 unit 分组） | `brokerAddrTable` + `clusterAddrTable` 的合体 |
| `vGroupMap`（Caffeine 缓存） | vGroup → 该事务组在各 namespace 的实例集 | **RocketMQ 没有的概念**（见 4.4） |

命名空间（namespace）在 Seata 里的角色相当于 RocketMQ 的"多租户隔离"——不同业务的 TC 集群可以用 namespace 分隔；clusterName 相当于 brokerName/事务分组；unit 是更细的一层（普通模式下一个 unit 对应一个节点，raft 模式下一个 unit 对应一个 raft 组，4.9）。

### 4.4 注册链路：vgroup 映射是 TC 亲手背来的

注册的核心在 `NamingManager.registerInstance`（337 行起）：

```java
ClusterData clusterData = clusterDataHashMap.computeIfAbsent(clusterName,
        key -> new ClusterData(clusterName, (String) node.getMetadata().get("cluster-type")));  // 346-348
boolean hasChanged = clusterData.registerInstance(node, unitName);      // 349
Object mappingObj = node.getMetadata().get(CONSTANT_GROUP);             // 351-352
if (mappingObj instanceof Map) {
    Map<String, String> vGroups = (Map<String, String>) mappingObj;
    vGroups.forEach((k, v) -> {
        boolean changed = addGroup(namespace, clusterName, ..., k);     // 359
        if (hasChanged || changed) {
            notifyClusterChange(k, namespace, clusterName, unitName, node.getTerm());  // 361
        }
    });
}
instanceLiveTable.put(new InetSocketAddress(...), System.currentTimeMillis());  // 368-372
```

三个要点：

1. **`CONSTANT_GROUP = "vGroup"`**（`common/.../NamingServerConstants.java:38`）——TC 注册元数据里带一个 `vGroup` 键，值是**事务分组映射表**。RM/TM 的配置里写着 `vgroupMapping.my_test_tx_group = default_tx_group`（业务分组 → TC 集群名），这个映射关系**由 TC 在注册时背给 namingserver**，客户端查询时才能把"业务分组名"翻译成"TC 实例列表"。
2. 这份映射的源头在 TC 侧：`AbstractSeataInstanceStrategy.init`（`server/.../instance/AbstractSeataInstanceStrategy.java:66-97`）在启动时 `instance.addMetadata("vGroup", vGroupMappingStoreManager.loadVGroups())`（76 行）——映射关系本身可持久化在 DB/raft 快照里（`DataBaseVGroupMappingStoreManager` 等），namingserver 只持有内存副本。
3. **映射变化会触发推送**：`addGroup` 有变化就 `notifyClusterChange`（361 行），这是 watch 机制的服务端源头（4.7）。

对比 RocketMQ：RocketMQ 的"路由元数据"（topic 配置）也是 Broker 注册时背来的，但**没有"业务分组→集群"的翻译层**——客户端直接拿 topic 查路由。Seata 多一层 vgroup 间接寻址，是因为事务分组允许在运行期把业务流量切到不同 TC 集群（灰度、机房迁移），而 MQ 的 topic 天然就是全局名字。

### 4.5 心跳 = 重注册：没有独立的心跳端点

RocketMQ 把注册当心跳；Seata 走得更彻底——**连"心跳"这个端点都不存在**，心跳就是周期性重发注册（batchRegister）。TC 侧的调度（`AbstractSeataInstanceStrategy.java:78-92`，心跳周期取值在 88-89 行）：

```java
EXECUTOR_SERVICE.scheduleAtFixedRate(
        () -> { ... SessionHolder.getRootVGroupMappingManager().notifyMapping(); ... },
        registryNamingServerProperties.getHeartbeatPeriod(),
        registryNamingServerProperties.getHeartbeatPeriod(), TimeUnit.MILLISECONDS);
```

周期默认 **5 秒**（`RegistryNamingServerProperties.java:31`：`private int heartbeatPeriod = 5000;`）。`notifyMapping` 最终对每个注册中心实例调 `registryService.register(address)`（`VGroupMappingStoreManager.java:63-64`）——重注册顺带刷新 namingserver 侧的 `instanceLiveTable`（368-372 行）。vgroup 映射有变化时同样走这条路径同步过来。

服务端判活是三层配合：

```java
@Value("${heartbeat.threshold:90000}")    // 84：无心跳阈值，默认 90 秒
@Value("${heartbeat.period:60000}")       // 87：扫描周期，默认 60 秒
```

定时扫描里过期判断（477-485 行）：

```java
if (Math.abs(lastHeatBeatTimeStamp - System.currentTimeMillis()) > heartbeatTimeThreshold) {
    ...
    clusterData.removeInstance(instance, unit.getUnitName());
}
```

外加 `vGroupMap` 这层 Caffeine 缓存的兜底过期（109-121 行：`expireAfterAccess(heartbeatTimeThreshold + 1000)`——一个 vgroup 长期没人查、也没人注册，缓存条目整个过期）。

**参数对照**（细节表见 5.3）：TC 心跳 5s / 服务端阈值 90s / 扫描 60s，对比 RocketMQ 的 Broker 心跳 30s / 阈值 120s / 扫描 5s——Seata 的收敛速度是 RocketMQ 的二十倍量级，代价是心跳流量（每 5 秒一次 HTTP 全量注册）。

### 4.6 发现链路：lookup(vgroup) 的四级翻译

RM/TM 客户端侧（`discovery/seata-discovery-namingserver/.../NamingserverRegistryServiceImpl.java`）：

```java
public List<InetSocketAddress> lookup(String key) throws Exception {          // 404
    if (!isSubscribed) {
        refreshGroup(key);                                                    // 407 首次拉取
        subscribe(vGroup -> { refreshGroup(vGroup); }, key);                  // 409-414 订阅变更
    }
    return VGROUP_ADDRESS_MAP.get(key) ...;                                   // 417 缓存
}
```

`refreshGroup`（428-460 行）调 `GET /naming/v1/discovery?vGroup=<key>&namespace=<ns>`（3 秒超时，带 jwt token），返回的 `MetaResponse` 在 `handleMetadata`（462 行起）里做**角色过滤**：

```java
// In raft mode, only the leader is cached, while in non-raft cluster mode, all nodes are cached.
newAddressList.addAll(unitDatum.getNamingInstanceList().stream()
        .filter(instance -> (instance.getRole() == ClusterRole.LEADER && instance.getTerm() >= term)
                || instance.getRole() == ClusterRole.MEMBER)                   // 468-471
```

整条发现链路的翻译过程：

```
RM/TM 配置:  vgroupMapping.my_test_tx_group = default_tx_group
    ↓ key = "my_test_tx_group"（业务事务分组名）
lookup(vGroup)
    ↓ HTTP GET /discovery?vGroup=my_test_tx_group&namespace=public
namingserver: vGroupMap["my_test_tx_group"] → cluster "default_tx_group" 的实例列表
    ↓ MetaResponse（cluster → unit → instance，含 role/term）
handleMetadata: raft 模式只留 LEADER，普通模式留全部 MEMBER
    ↓
VGROUP_ADDRESS_MAP["my_test_tx_group"] = [InetSocketAddress...]  → RM/TM 直连 TC
```

对比 RocketMQ 的发现（3.5）：RocketMQ 是 topic 一级直查；Seata 是**业务分组 → 集群 → 单元 → 实例**四级间接。多出来的层级就是运行期流量调度能力——换 TC 集群不用改客户端配置，改服务端 vgroup 映射即可。

### 4.7 watch 长轮询：Seata 有而 RocketMQ 没有的那件事

客户端订阅线程（295-335 行）的核心循环：

```java
boolean needFetch = watch(vGroup);      // 307：HTTP POST /watch，30 秒挂起
```

服务端（`NamingController.watch`，167-178 行）把请求转成 `Watcher` 注册进 `ClusterWatcherManager`：

```java
AsyncContext context = request.startAsync();
context.setTimeout(0L);                                       // 不超时
Watcher<AsyncContext> watcher = new Watcher<>(vGroup, context,
        Integer.parseInt(timeout), Long.parseLong(clientTerm), request.getRemoteAddr());
clusterWatcherManager.registryWatcher(watcher);
```

vgroup 的实例集变化时（4.4 的 `notifyClusterChange`），`ClusterChangeListener` 捕获事件、向该 vgroup 的全部 Watcher 推 `ClusterChangePushEvent`，长轮询立即返回；客户端收到返回后 `needFetch=true`，马上 `refreshGroup` 拉新列表（307 行的返回值就是干这个的）。若 30 秒内无变化，长轮询正常超时返回，客户端重新发起——**标准的 Nacos 式长轮询**，比 RocketMQ 的固定 30 秒轮询收敛快得多（心跳周期内就能拿到新视图）。

### 4.8 安全与多节点自愈

两个 RocketMQ NameServer 没有的工程细节：

- **认证**：namingserver 支持 JWT——客户端 `isTokenExpired` 后 `refreshToken`，token 有效期默认 29 分钟（`RegistryNamingServerProperties.java` 的 `tokenValidityInMilliseconds = 29 * 60 * 1000L`）；TC 注册同样携带凭据（`RegistryNamingServerProperties` 的 username/password）。RocketMQ NameServer 的 CRC 只防损坏不防伪造（`RocketMQ.md` 2.2 的结论），这里的防线厚一档。
- **namingserver 自身的容错**：客户端持有多个 namingserver 地址，`checkAvailableNamingAddr` 每 5 秒探测一次（153 行：`scheduleAtFixedRate(() -> checkAvailableNamingAddr(urlList), healthcheckPeriod, ...)`），坏掉的从地址池摘掉——注册中心自身的故障切换也内建了。RocketMQ 的对应机制在客户端 `MQClientInstance` 的地址轮换里，职责相同。

### 4.9 raft 模式下的差异：leader 过滤，对比 RocketMQ 的 acting master

Seata 2.x 支持 seata-server 内建 raft 自选主（不依赖任何注册中心的选主）。此时：

- unit = raft 组，注册时 `cluster-type=raft`（`GeneralInstanceStrategy.java:50-52`）；
- 发现时只缓存 LEADER（4.6 的过滤条件），客户端永远拿到当前主节点。

这与 RocketMQ 路由层的两个机制形成了有趣的平行对照：

| | RocketMQ | Seata raft |
|---|---|---|
| 主从仲裁在哪 | **不在 NameServer**——5.x Controller 是独立组件；老版本靠 acting master 路由补偿（3.3 第 7 步） | **在 seata-server 内部**（raft 自选主） |
| 注册中心做什么 | 只如实转发路由，主从信息随注册携带 | 只如实转发实例列表，role/term 随注册携带 |
| 客户端怎么拿主 | 按 brokerId 找 master；不可写时靠 acting master 兜底 | 过滤条件直接只要 LEADER |

共同点是**注册中心都不参与选主**——它只搬运别人选好的结果。这条纪律两边都没破。

### 本章小结

- namingserver 是十一种注册类型中的自建选项（`RegistryType.Seata`），独立 Spring Boot 进程，HTTP/JSON 接口（4.1、4.2）。
- 数据模型三条：`instanceLiveTable`（存活时间戳）、`namespaceClusterDataMap`（集群实例）、`vGroupMap`（事务分组映射，Caffeine 缓存）——与 RocketMQ 五张表同构但体量小（4.3）。
- **vgroup→cluster 映射由 TC 注册元数据背来**（`vGroup` 键），映射变化即时推送 watcher（4.4）。
- **心跳 = 重注册**：TC 5 秒重发，服务端 90 秒阈值 + 60 秒扫描 + Caffeine 兜底过期，没有独立心跳端点（4.5）。
- 发现是业务分组 → 集群 → 单元 → 实例的四级翻译，raft 模式按 role 过滤只留主节点（4.6、4.9）。
- watch 长轮询 + JWT 认证 + namingserver 自身地址自愈，是比 RocketMQ 更"完整"的三件工程配置（4.7、4.8）。

---

## 第五章 详细对比

### 5.1 定位与地位：不可替代 vs 可被替代

| | RocketMQ NameServer | Seata namingserver |
|---|---|---|
| 是否唯一路径 | **是**。任何 RocketMQ 部署都必须有 NameServer（5.x Controller 也只是外围补件） | **否**。`RegistryType` 十一种，namingserver 是其中之一；绝大多数生产部署用 Nacos |
| 引入时间 | 项目诞生即有（2012 前后的架构基石） | 2.x 才补齐（2024 前后），此前只有外部注册中心 |
| 设计动机 | "路由不值得用 ZK"——为整个消息系统自建接入层 | "没有注册中心也要能用"——为 Seata 自身提供自举 |
| 可替代性 | 没有官方替代品 | 改一行 `registry.type=nacos` 即可整体替换 |

这是"是不是一样的"这个问题最大的答案差异：**作用层面同款，架构地位一个是地基、一个是插件。**

### 5.2 数据模型对比

| | RocketMQ（五张表） | Seata（三表 + 一缓存） |
|---|---|---|
| 实例存活 | `brokerLiveTable`（地址 → BrokerLiveInfo，含 channel） | `instanceLiveTable`（地址 → 时间戳） |
| 地址分组 | `brokerAddrTable`（brokerName → {id→addr}） | `namespaceClusterDataMap`（ns → cluster → unit → 实例） |
| 集群归属 | `clusterAddrTable`（cluster → brokerName 集合） | 并入 clusterName 一级 |
| 业务寻址 | `topicQueueTable`（topic → QueueData，含读写权限） | `vGroupMap`（vGroup → namespace → NamespaceBO，Caffeine） |
| 附属 | `filterServerTable`（FilterServer，历史遗留） | 无 |

结构性差异有两点：RocketMQ 的 `topicQueueTable` 承载**读写权限位**（perm），路由层能表达"这个队列当前只可读"——Seata 的实例数据没有权限概念，只有 role/term；RocketMQ 需要显式的集群归属表，Seata 把它折叠进 namespace→cluster 的两级 Map。

### 5.3 注册、心跳、剔除参数对比

| 参数 | RocketMQ | Seata namingserver | 说明 |
|---|---|---|---|
| 心跳载体 | `REGISTER_BROKER`（TCP，注册即心跳） | `register`/`batchRegister`（HTTP，**心跳 = 重注册**） | 两边都没有独立心跳端点 |
| 心跳周期 | 30s（`registerNameServerPeriod`，钳制 10~60s） | **5s**（`heartbeatPeriod = 5000`） | Seata 收敛快 6 倍，心跳流量也大 |
| 心跳携带 | 全量 TopicConfig + DataVersion | 全量 vgroup 映射 + 实例元数据 | 都是"全量重发"风格 |
| 判活阈值 | 120s（`DEFAULT_BROKER_CHANNEL_EXPIRED_TIME`，可按 Broker 覆盖） | 90s（`heartbeat.threshold:90000`） | RocketMQ 的阈值可以每 Broker 定制 |
| 扫描周期 | 5s（`scanNotActiveBrokerInterval`） | 60s（`heartbeat.period:60000`）+ Caffeine `expireAfterAccess` | RocketMQ 扫得更勤，阈值却更长 |
| 即时剔除 | **有**——连接断开事件（`BrokerHousekeepingService`） | 未见对应通道 | 优雅停机窗口：RocketMQ≈0，Seata≤5s |
| 防乱序 | DataVersion 仲裁（拒绝旧版本覆盖） | 无（靠 term 做raft 主识别） | RocketMQ 特有的"无共识防脑裂"机制 |

一个值得咂摸的组合：**RocketMQ 是"慢心跳 + 长阈值 + 勤扫描 + 连接事件"，Seata 是"快心跳 + 短阈值 + 慢扫描"**。前者的长窗口被连接事件大量补救（优雅停机几乎即时），后者的短窗口靠心跳频率硬撑。两种配方都能把实际收敛时间压进秒级，但覆盖的故障类型不同：`kill -9` 场景下 RocketMQ 是 2 分钟、Seata 是最长 90+60 秒。

### 5.4 发现与变更通知对比

| | RocketMQ | Seata namingserver |
|---|---|---|
| 查询接口 | `GET_ROUTEINFO_BY_TOPIC`（TCP，支持 Lite 粒度） | `GET /naming/v1/discovery?vGroup=`（HTTP，3s 超时） |
| 寻址层级 | topic → broker → 队列 | 业务事务分组 → cluster → unit → 实例 |
| 变更通知 | **无** | **watch 长轮询**（挂起 30s，变更即返回，客户端随即 refreshGroup） |
| 客户端拉取周期 | 30s（`pollNameServerInterval`） | 首次 lookup + watch 触发，无常轮询 |
| 视图过期窗口（kill -9 场景） | 最长 ≈ 2 分 17 秒（120s 阈值 + 5s 扫描 + 30s 拉取） | 最长 ≈ 90 + 60 + 秒级 watch = **约 2.5 分钟**，但有变更推送时按心跳节奏秒级收敛 |
| 通知缺位的代价 | 客户端故障规避 + 重试兜底 | 无需兜底（这就是 1.3 的"第四件事"的价值） |

关键洞察：**变更通知不是锦上添花，是故障窗口的直接杠杆**。RocketMQ 的 2 分钟窗口里，NameServer 明明可能早就摘掉了死路由，客户端却要等下一轮 30 秒拉取才知道；Seata 的 watcher 让"服务端知道"到"客户端知道"的延迟从"一个拉取周期"降为"一次推送"。

### 5.5 一致性模型对比

两者都没有共识算法，一致性等级都是"最终一致"，但达成方式不同：

- **RocketMQ**：多 NameServer 视图独立演化，**不承诺彼此一致**；客户端轮询任意节点，拿到的可能是不同新鲜度的视图。防脑裂靠 DataVersion（注册顺序仲裁），防误杀靠可覆盖的阈值。系统设计明确接受"不同客户端同时看到不同路由"。
- **Seata**：namingserver 多节点部署时同样不互相同步，但 TC 对**每个**节点都重注册（211/269 行的 for 循环），所以各节点视图靠同一来源灌入，偏差更小；raft 模式的实例列表带 `role/term`，客户端按 term 识别过期数据。

一句话：RocketMQ 的不一致是**架构接受的常态**（客户端兜底是正式设计的一部分），Seata 的不一致是**努力缩小的误差**（同源注册 + 推送 + term 校验）。前者是"假装一致不存在也能活"，后者是"在没有共识的前提下尽量接近一致"。

### 5.6 安全与运维对比

| | RocketMQ NameServer | Seata namingserver |
|---|---|---|
| 传输 | TCP 私有协议（Remoting），CRC32 校验 | HTTP/JSON，**JWT 认证**（token 29 分钟），用户名/密码 |
| 可观测 | 无原生界面（靠 `printAllPeriodically` 日志、水位打印） | `/watchList`、`/clusters`、metrics（`NamingServerMetricsManager`），REST 可直接观察 |
| 部署形态 | 独立进程，与 Broker 同生命周期心照不宣 | 独立 Spring Boot 进程，可与 console 同置 |
| 重启恢复 | 路由表靠 Broker 30s 心跳灌回，≤30s | 实例靠 TC 5s 重注册灌回，≤5s |
| 配置持久化 | KVConfig（`kvConfig.json`，仅顺序消费配置） | 无（vgroup 映射源头在 TC 侧的 DB/raft 存储） |

### 5.7 演进方向对比

- RocketMQ 5.x：围绕 NameServer **外围**补仲裁（Controller）、补粒度（Lite pull）、补代理形态（Proxy 本地模式）——NameServer 本身保持无状态、不通信、不持久化路由的原样。
- Seata 2.x：把"选主"下沉进 seata-server（内建 raft），namingserver 则补齐了推送、认证、metrics、V2 接口（`NamingControllerV2`）——向一个"小 Nacos"的方向缓慢演进。

方向相反但殊途同归：**两者都在把"注册中心"保持在薄薄的一层，把复杂度推向它处**（RocketMQ 推给 Controller/Proxy，Seata 推给 raft/console）。

### 5.8 本质差异总结

去掉所有工程细节，两个组件的关系可以浓缩成三句：

1. **思想相同**：同一个设计公式（内存表 + 心跳即注册 + 定时剔除 + 客户端发现），同样的控制面/数据面分离边界，连"心跳 = 注册"这个反直觉选择都一致。Seata namingserver 的服务端代码（`instanceLiveTable` 对 `brokerLiveTable`）能看到对 RocketMQ 模式的直接继承。
2. **体量与职责不同**：RocketMQ 的路由表是消息系统寻址的**全部**（含权限、版本仲裁、每 Broker 定制阈值），Seata 只管 TC 实例 + 一张 vgroup 映射——后者数据少一个数量级，多出的 vgroup 间接层换来运行期流量调度能力。
3. **地位不同**：一个是地基（唯一必选、不可替代），一个是插件（十选一、随时可换成 Nacos）。**问"Seata 的 NameServer 和 RocketMQ 的一样吗"，就像问"河的桥和花园的桥一样吗"——都是桥，但一个是城市唯一通道，一个是景观备选路线。**

### 本章小结

- 定位差异是第一差异：必选骨架 vs 十一种注册方式之一，namingserver 可被 Nacos 整体替换（5.1）。
- 数据模型同构而体量悬殊；RocketMQ 多权限位与 DataVersion 仲裁，Seata 多 vgroup 间接层与 role/term（5.2）。
- 参数配方相反：RocketMQ 慢心跳/长阈值/勤扫描/连接事件即时剔除，Seata 快心跳/短阈值/慢扫描（5.3）。
- watch 长轮询是最大的机制差异——它把故障窗口从"拉取周期"级压到"推送"级（5.4）。
- 一致性上 RocketMQ 接受不一致、客户端兜底；Seata 靠同源注册 + 推送 + term 校验逼近一致（5.5）。
- 共同纪律：**注册中心永远不参与选主、不碰数据面**（5.7 与 4.9）。

---

## 第六章 结论

### 6.1 三句话结论

1. **作用一样**：NameServer（RocketMQ）与 namingserver（Seata）是同一类组件——控制面注册中心，只做"注册/发现/剔除"（Seata 外加推送），永远不承载业务数据。
2. **实现同源、配方不同**：同一个设计公式；RocketMQ 用慢心跳 + 长阈值 + 纯轮询把组件做到最薄，代价是约 2 分钟的故障窗口；Seata 用快心跳 + watch 长轮询把收敛压到秒级，代价是心跳流量和一个更胖的服务端。
3. **地位天差地别**：NameServer 是 RocketMQ 不可替代的架构基石；namingserver 是 Seata 十一种注册方式中的自建备选，随时可被 Nacos 替换——它在 Seata 里的存在感，远小于 NameServer 在 RocketMQ 里的存在感。

### 6.2 选择建议

- **RocketMQ 用户**：NameServer 没得选也不用选；要关心的是 3.5 的故障窗口——优雅停机（先断连接）、客户端故障规避、告警阈值别设短于 2 分钟。
- **Seata 用户**：已有 Nacos/Etcd 就直接用，不要为 Seata 引入 namingserver；只有"无第三方注册中心的独立部署/演示环境"才选 `registry.type=seata`。选了它要记得三件事：TC 心跳 5s 是默认值（可调）、`heartbeat.threshold` 90s 决定故障窗口、JWT 凭据要配（29 分钟过期自动刷新）。
- **研究架构设计的人**：把两者并排读是最省力的一课——同一个小状态机（心跳刷新时间戳 + 扫描剔除）可以在不同系统里长成"极简三件事"和"完整四件事"两种形态，区别只在"你愿意为收敛速度付多少心跳流量"。

### 6.3 与其他文档的关系

- `RocketMQ.md` 第二章：本文第三章的深化底稿，行号一致（同一源码快照）；本文补齐了 `BrokerHousekeepingService`、`BatchUnregistrationService`、Lite 拉取与 KVConfig 的细节。
- `MQ选型对比.md`：其"模拟同步调用"章节对 RocketMQ 接入层的结论（无状态 NameServer + 长轮询客户端）在本文得到源码级展开。
- `Kafka同步调用实战.md`：Kafka 侧没有对应物——KIP-500 之前的 ZooKeeper、之后的 KRaft 都是**有共识的元数据系统**，与本文的"无共识轻量注册中心"是光谱的两端。

---

## 附录 A：源码证据索引

RocketMQ（master 快照，commit `37af143`，`D:\code\3rd\rocketmq`）：

| 结论 | 证据 |
|---|---|
| NameServer 控制器三大组件 | `namesrv/.../NamesrvController.java:92-102` |
| 剔除扫描任务（初始 5s，周期可配） | `NamesrvController.java:119-120` |
| 扫描周期默认 5 秒 | `common/.../namesrv/NamesrvConfig.java:55`（`scanNotActiveBrokerInterval = 5 * 1000`） |
| KVConfig 定期打印（10 分钟）与水位打印 | `NamesrvController.java:122-130` |
| 客户端 Lite 拉路由注册 | `NamesrvController.java:213`（`GET_ROUTEINFO_BY_TOPIC → ClientRequestProcessor`） |
| 五张内存表 + 读写锁 | `namesrv/.../routeinfo/RouteInfoManager.java:71-76` |
| 判活默认阈值 2 分钟 | `RouteInfoManager.java:70`（`DEFAULT_BROKER_CHANNEL_EXPIRED_TIME = 1000 * 60 * 2`） |
| 剔除阈值可按 Broker 覆盖 | `RouteInfoManager.java:370`（`heartbeatTimeoutMillis`） |
| 注册入口与写锁 | `RouteInfoManager.java:212/226/240` |
| DataVersion 乱序仲裁 | `RouteInfoManager.java:275` 起的注释与比对逻辑 |
| 只有 master（或 prime slave）写 topic 路由 | `RouteInfoManager.java:303-308` |
| acting master 补偿 | `RouteInfoManager.java:767-789` |
| 路由查询实现 | `RouteInfoManager.java:700`（`pickupTopicRouteData`） |
| 定时扫描剔除 | `RouteInfoManager.java:803-817`（`scanNotActiveBroker`） |
| 注销（异步化） | `RouteInfoManager.java:557`（`unregisterBroker`）+ `routeinfo/BatchUnregistrationService.java` |
| 连接事件即时剔除 | `routeinfo/BrokerHousekeepingService.java:36-48` |
| 注册请求 CRC 校验 | `namesrv/.../processor/DefaultRequestProcessor.java:224-228` |
| 请求码分工 | `DefaultRequestProcessor.java:105-133`（`REGISTER_BROKER` 113、`BROKER_HEARTBEAT` 117、KV 配置 105-109 等） |
| 客户端拉路由周期 30s | `client/.../ClientConfig.java:58`（`pollNameServerInterval = 1000 * 30`） |
| 客户端定时拉取 | `client/.../factory/MQClientInstance.java:398-406` |
| Broker 心跳周期 30s | `broker/.../BrokerController.java:1981-2003`、`BrokerConfig.java:188`（出处 `RocketMQ.md` 第二章，同一快照） |

Seata（2.8.0-SNAPSHOT，`D:\code\3rd\seata`）：

| 结论 | 证据 |
|---|---|
| 注册类型十一选一，namingserver 枚举值 `Seata` | `discovery/seata-discovery-core/.../RegistryType.java`（`File, Raft, ZK, Redis, Nacos, Eureka, Consul, Etcd3, Sofa, Custom, Seata`） |
| 独立进程与端点表 | `namingserver/.../NamingserverApplication.java`、`controller/NamingController.java:47`（前缀）与 58-180（register 58 / batchRegister 75 / unregister 91 / discovery 123 / addGroup 129 / watch 167 / watchList 180） |
| 服务端三张数据结构 | `namingserver/.../manager/NamingManager.java:79-82`（`instanceLiveTable` / `vGroupMap` / `namespaceClusterDataMap`） |
| 服务端阈值与扫描周期 | `NamingManager.java:84-88`（`heartbeat.threshold:90000` / `heartbeat.period:60000`） |
| vGroupMap 的 Caffeine 兜底过期 | `NamingManager.java:109-121`（`expireAfterAccess(threshold + 1000)`） |
| 注册时建立集群并携带 vgroup 映射 | `NamingManager.java:337-372`（`registerInstance`：347-351 建集群并注册实例、352-364 读 `vGroup` 元数据并 `addGroup` + `notifyClusterChange`、368-372 刷新存活表） |
| 心跳过期剔除 | `NamingManager.java:477-485` |
| vgroup 映射常量 | `common/.../NamingServerConstants.java:38`（`CONSTANT_GROUP = "vGroup"`） |
| TC 只在 namingserver 模式下启用实例注册 | `server/.../instance/AbstractSeataInstanceStrategy.java:66-71` |
| TC 注册元数据携带 vgroup 映射 | `AbstractSeataInstanceStrategy.java:76`（`addMetadata("vGroup", loadVGroups())`） |
| TC 心跳 = 定时重注册，默认 5s | `AbstractSeataInstanceStrategy.java:78-92`（周期取值 88-89）；`spring/.../RegistryNamingServerProperties.java:31`（`heartbeatPeriod = 5000`） |
| Instance 元数据构造（namespace/cluster/unit/term/metadata） | `server/.../instance/GeneralInstanceStrategy.java:42-66` |
| 映射变化重注册 | `server/.../store/VGroupMappingStoreManager.java:63-64` |
| 客户端 lookup：首拉 + 订阅 + 缓存 | `discovery/seata-discovery-namingserver/.../NamingserverRegistryServiceImpl.java:404-427` |
| 客户端 discovery 调用（3s 超时） | `NamingserverRegistryServiceImpl.java:428-460` |
| raft 模式 leader 过滤 | `NamingserverRegistryServiceImpl.java:462-478`（`handleMetadata`） |
| watch 长轮询（客户端） | `NamingserverRegistryServiceImpl.java:295-365`（`subscribe` 307 行 `needFetch = watch(vGroup)`） |
| watch 端点（服务端长挂） | `NamingController.java:167-178`（`AsyncContext` + `Watcher`） |
| 客户端对每个 namingserver 循环注册 | `NamingserverRegistryServiceImpl.java:211`（register）、269（unregister） |
| 客户端 5s 探测可用 namingserver | `NamingserverRegistryServiceImpl.java:105,153`（`healthcheckPeriod` + `checkAvailableNamingAddr`） |
| JWT 有效期 29 分钟 | `spring/.../RegistryNamingServerProperties.java:39`（`tokenValidityInMilliseconds = 29 * 60 * 1000L`） |

---

*文档版本：2026-12-06。行号只对上文标注的源码快照精确；RocketMQ 侧部分行号与 `RocketMQ.md` 第二章共享同一快照（commit `37af143`），Seata 侧为 2.8.0-SNAPSHOT 源码克隆。本文无本机实测数据，所有结论均可在上述位置逐行复核。*
