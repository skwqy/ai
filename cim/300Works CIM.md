# 300Works CIM 解析（写给初学者的深度入门）

> **阅读对象**：已读过本目录《CIM系统架构及演进.md》（通用 CIM 六层全景）与《SiView CIM架构.md》（IBM 紧耦合路线）的读者。本文聚焦 AMAT 阵营的 300Works——SiView 在市场上最主要的对手。
>
> **资料依据**：Applied SmartFactory 官方产品页（300works Full-Auto 的能力与指标均出自此处）及 AMAT CIM 解决方案经理访谈；轩田科技《半导体自动化软件发展史》系列（作者为亲历英飞凌 MES 选型的从业者，一手回忆）；哥瑞利港股招股材料相关报道（客户使用格局，属公开报道口径）。300Works 内部实现细节 AMAT 未完全公开，凡属推断处均已标注。
>
> **与另两篇的关系**：主文档讲通用架构，SiView 篇讲 IBM 的"紧耦合全家桶"路线，本文讲 AMAT 的"300mm 开箱即用"路线——三种认知放在一起，MES 竞争格局就完整了。

## 如何读这份文档

- **快速版（30 分钟）**：第一章谱系表 + 第三章"三大指标怎么做到" + 第五章英飞凌弃选案例 + 第七章横向对比；
- **按需取用**：想理解 AMAT SmartFactory 交钥匙方案看第四章；想理解 300mm 全自动化的标准依赖看第二章。

---

# 一、总览：300Works 的定位、谱系与整体架构

## 1.1 一句话定位

**300Works 是应用材料（AMAT）面向 300mm 晶圆厂的 MES，今天以"SmartFactory MES 300works® Full-Auto"的形态存在——它不是裸 MES，而是一套"开箱即用的工厂自动化（Full CIM）方案"**：官方定位原话是"Is your MES a full CIM offering and ready for 300mm? Not all MES solutions have the depth necessary for full automation"——300Works 卖的点恰恰是"MES + 自动化深度"的打包能力。

理解 300Works 要抓住三个关键词：**出身**（FactoryWorks 的 300mm 血统）、**形态**（从裸 MES 演进为 Full-Auto 交钥匙方案）、**位次**（在 SmartFactory 四领域消息总线架构中充当"制造执行"这一极）。

## 1.2 谱系与发展史

| 时间 | 事件 | 意义 |
|---|---|---|
| 1990 年代 | FASTech 用 C/C++ 开发 **FactoryWorks**，以 Visual Basic 作为客户端二次开发语言，中间件为 CellWorks 与 MBX | 第一个支持功能扩展的"现代 MES"之一 |
| 1998 | **Brooks Automation 收购 FASTech** | FactoryWorks 归入 Brooks 软件部门（同年 AMAT 收购 Consilium、PRI 买下 Promis——1998 是 MES 行业并购元年） |
| 2003 | Brooks 推出 **300Works**（FactoryWorks 的 300mm 版本）；同年 AMAT 推出 FAB300 | 300mm 专用 MES 成为主战场 |
| 2001/2002 | **英飞凌选型事件**：最初选中 300Works 用于其美国 300mm 记忆体工厂，培训后发现关键功能未完成开发，遂改选 FAB300（详见第五章） | 300Works 早期成熟度不足的直接证据 |
| 2007 | AMAT 以 1.25 亿美元收购 **Brooks 软件部门** | 300Works 与 PROMIS、FactoryWorks 一并归入 AMAT |
| 2010 年代至今 | 以 **SmartFactory MES 300works Full-Auto** 形态运营 | 官方宣称 **>70% 的新建 300mm fab 选择 300Works 作为 MES** |

## 1.3 技术血统：FactoryWorks 的遗产与教训

300Works 的底子是 FactoryWorks，因此它的技术血统必须从 FactoryWorks 说起（据轩田科技发展史，一手回忆）：

- **C/C++ 服务端 + Visual Basic 客户端扩展 + CellWorks/MBX 中间件**：这套组合当年很成功——VB 让客户和系统集成商不用碰难招的 C/C++ 工程师就能快速定制，FactoryWorks 因此成为"第一个可功能扩展的现代 MES"；
- **但埋下了大雷**：亚洲工厂（日本除外）的系统集成商普遍把本该写在服务端的业务逻辑用 VB 写在了**客户端**——上线快，但客户端代码难维护、性能差、版本失控，多年后成为老厂的技术债。这个教训后来深刻影响了 300mm 时代 MES 的设计取向：**业务逻辑必须收归服务端、客户端只做展示**；
- 300Works 诞生于 2003 年，技术栈已向 Java/Web 时代迁移（AMAT 公开资料口径），并从一开始就按 300mm 全自动化标准族（E40/E87/E90/E94/E84）设计，而不是像 FactoryWorks 那样从 200mm 时代演进改造。

## 1.4 整体架构分层图

300Works 在 AMAT SmartFactory CIM 四领域架构中的位置（官方访谈口径）：

```
┌────────────────── 供应链领域 ──────────────────────────┐
│            Enterprise Planning / Factory Planning       │
├────────────────── 生产效率领域 ─────────────────────────┤
│   APF：排程 Scheduling │ 派工 Dispatch │ 报表 │ 仿真预测  │
├────────────────── 制造执行领域 ─────────────────────────┤
│  ★ 300works Full-Auto（MES 框架）                       │
│  物料控制 │ 工厂事件 │ 规划排程 │ 设备维护管理（全自动模式）│
│  周边组件：Material Control / Monitor / Alarm Mgmt /     │
│            Asset Trace / MES for ATP（后段）             │
├────────────────── 工艺质量领域 ─────────────────────────┤
│  Applied E3：FDC │ R2R │ SPC │ RMS │ 良率 │ 缺陷管理     │
├────────────────── 设备自动化层 ─────────────────────────┤
│  SmartFactory EAP ──SECS/GEM──→ 设备                    │
└─────────────────────────────────────────────────────────┘
        四领域底层由【消息总线 Message Bus】连接（官方图示）
```

## 1.5 全文章节地图

| 章节 | 内容 |
|---|---|
| 第二章 | 300Works Full-Auto 的 MES 框架与 300mm 标准依赖 |
| 第三章 | "90 天 / 1 年 / 50%"三大指标是怎么做到的 |
| 第四章 | 消息总线四领域架构与 E3 直连 |
| 第五章 | 英飞凌弃选事件：一次教科书级的选型教训 |
| 第六章 | 端到端交互：一片 FOUP 在 300Works 工厂的旅程 |
| 第七章 | AMAT 家族横向对比与用户格局 |

### 本章小结

300Works 出身 FactoryWorks（1998 归 Brooks，2003 推出 300mm 版，2007 归 AMAT），今天是 AMAT SmartFactory 里的"制造执行极"，官方口径占新 300mm fab 的 70% 以上。它的血统包含 FactoryWorks 的成功（可扩展性）与教训（VB 客户端失控），设计取向是"业务逻辑收归服务端 + 按 300mm 标准族原生设计"。

---

# 二、300Works Full-Auto 的 MES 框架

## 2.1 官方定义的四件套

AMAT 访谈原文对 300works Full-Auto 的概括："提供集成工厂操作的 MES 框架和解决方案，例如**物料控制、工厂事件、规划和排程以及设备维护管理**，并且全部采用全自动化模式"。逐项拆解：

- **物料控制（Material Control）**：对 WIP 的物理移动做自动化决策与执行编排——与 AMAT 家族里独立的"Material Control"产品协同，目标是"提升吞吐、降低设备闲置时间"。注意 IBM 用 XM/RXM 对接 MCS，AMAT 则把"WIP 移动自动化"独立成一个可单卖的能力；
- **工厂事件（Factory Events）**：全厂事件模型——批次/载具/设备/工单的状态变更事件统一建模与分发，这是自动化联动的"神经末梢"，对应 SEMI E40/E90/E94 抽象的事件面；
- **规划与排程（Planning & Scheduling）**：300Works 内置基础排程能力，与 APF 家族的独立排程产品（Simulation/Prediction）分层——MES 内做"当下"，APF 做"中期"；
- **设备维护管理（Maintenance Management）**：把 PM（计划维护）与异常维修纳入 MES 事件链——设备进维护状态时自动影响派工资格，这是自动化工厂"设备状态即派工约束"的落地。

## 2.2 与 300mm 标准族的依赖关系

300works Full-Auto 敢叫"Full-Auto"，靠的是原生遵守 300mm 自动化标准族，这与 SiView 的路线一致（标准是公共的，两家都遵守）：

- **E87/E90**：FOUP 与基片的身份管理——工单可以引用到"哪一片"；
- **E40/E94**：Process Job 下工单、Control Job 远程启停；
- **E84**：load port 并行交接握手；
- **E116（Interface A）**：高频数据采集，供 E3 做故障侦测。

初学者要点：**这些标准决定了 300Works 与 SiView 在"设备对话"层面几乎可以互换**——差异不在接口，而在背后的业务引擎（派工逻辑、场景库、集成方式）。

## 2.3 内置业务模板

官方称 300works Full-Auto "包含支持常见制造场景的内置业务模板（built-in business templates），允许客户定制业务操作以满足独特需求"。这与 IBM 的 MRM（约 200 个场景）是同一个思路的两种表述：**把老厂的验证过的运行剧本产品化**。区别在于 IBM 的 MRM 是文档化的参考模型体系，AMAT 的模板强调"开箱预置 + 可定制"。

### 本章小结

300Works Full-Auto = MES 框架（物料控制/工厂事件/规划排程/维护管理四件套）+ 300mm 标准族原生支持 + 内置业务模板。它与 SiView 在设备接口层几乎同构，竞争差异在业务引擎与交付方式。

---

# 三、"90 天 / 1 年 / 50%"：三大指标是怎么做到的

官方给 300works Full-Auto 的三个招牌数字：

1. **90 天实现首片投产（first wafer start）**；
2. **1 年内完成量产爬坡的所有阶段**；
3. **设备等待时间降低带来的 50% 生产力提升**；外加扩展性指标：可扩展至 **120K WSPM**（月投 12 万片）或**多厂多线**。

## 3.1 怎么做到 90 天

拆解官方口径的三个支撑：

- **开箱预置功能（pre-built, out-of-box functions）**：核心业务流程不写代码即用；
- **内置业务模板**：常见场景从模板裁剪（对标 IBM MRM）；
- **交钥匙集成**：与 SmartFactory CIM 其他应用及企业系统（ERP）的接口预置——AMAT 访谈里估算，一般晶圆厂把四大自动化领域"以有凝聚力的方式连接起来"要 **6–12 个月**，而 SmartFactory CIM 方案宣称"不到 6 个月建成新厂"，省的就是这段集成时间。

## 3.2 "50% 生产力提升"的口径

官方表述是"achieved by reducing equipment wait time"——即**不是提高机台加工速度，而是压缩机台的等待时间**（等料、等派工、等搬送、等信息）。这 50% 的来源构成：派工更准（设备少等活）+ 搬送联动（料提前到位）+ 事件联动（异常即时处置）。对初学者的启示：**自动化工厂的产出瓶颈往往不在设备本体，而在"设备与系统之间的等待"**——MES 的价值就藏在等待时间里。

## 3.3 扩展性的含义

"120K WSPM 或多厂多线"针对的是超级大厂（Giga-Fab）场景：一套 MES 撑十万片级月产能意味着事务量比传统厂高一个数量级，也意味着多厂区的统一调度（哪张单投哪个厂）。这是 300Works 与 SiView HAS 同台竞技的赛场。

### 本章小结

三大指标不是玄学，而是三件事的乘积：预置功能省开发、业务模板省设计、交钥匙集成省联调；50% 生产力来自压缩"设备等待时间"；扩展性指标瞄准 Giga-Fab 与多厂统一运营。

---

# 四、消息总线：300Works 在 SmartFactory 四领域架构中的位置

## 4.1 官方架构口径

AMAT CIM 解决方案经理的访谈给出了难得一见的官方架构描述：**SmartFactory CIM 解决方案把应用材料跨四个工厂领域的自动化产品集成起来——制造执行（300Works）、工艺质量（Applied E3）、工厂生产效率（APF）、供应链管理——每个领域的底层系统通过【消息总线（Message Bus）】连接**，"开箱即用的集成支持同步实时通信，实现无缝决策逻辑流"。

解读三个要点：

- **四领域 = 主文档第一章的 AMAT 四大功能组合**（Manufacturing Execution / Process Quality / Factory Productivity / Supply Chain）——那位知乎文章里的分类，正是这套架构的商业表达；
- **消息总线**：与 IBM 的"预集成内部契约"不同，AMAT 用企业级消息总线做跨领域解耦——每个领域内是紧的（同厂产品），领域之间靠总线消息（松）。这是典型的"领域自治 + 总线编排"企业架构；
- **同步实时通信**：总线不只做异步转发，关键决策路径（如派工->工单下发）支持同步调用。

## 4.2 与 Applied E3 的"直连"

官方特别强调 300works Full-Auto "**与 Applied E3 设备与工艺控制平台直连（direct link），实现实时 Run-to-Run tuning 与 fault detection 以提升良率**"。细化这条链路：

```
300works（MES）——工单/参数上下文——→ E3（R2R/APC）
E3（FDC/SPC）——违规/失控事件——→ 300works 触发 OCAP/Hold
```

在 AMAT 生态里这是"同厂直连"；如果客户工艺质量平台用 KLA Catalyst，就得自己走集成——这正是 AMAT"硬件 + 软件捆绑"商业模式的软性体现，也是 SiView"预集成"优势的对立面（详见第十章对比）。

## 4.3 MES 家族周边组件

在 SmartFactory MES 产品线下，300works 还有一批协同组件（官方产品列表）：

- **Material Control**：WIP 移动自动化，提升产出、降低设备闲置；
- **Monitor**：检测与预测系统故障（对 CIM 系统自身的监控）；
- **Alarm Management**：降噪与分诊，处理海量设备报警；
- **Asset Trace**：资产全生命周期追踪；
- **MES for ATP**：面向后段封装测试（Assembly/Test/Packaging）的 MES 变体；
- **FACTORYworks / FACTORYworks+**：经典版 MES，仍服务存量 200mm 厂与封装相邻行业；
- **PROMIS**：4–8 英寸厂的存量主力；
- **FAB300**：以"无需编程即可部署自有业务规则"为卖点，与 300works 并行运营（300Works 主打 Full-Auto 开箱方案，FAB300 主打业务规则自定义部署）。

## 4.4 消息总线的技术实现：从 TibRV 到 Pulsar

前面说"四领域经消息总线集成"，那这条总线用的到底是什么中间件？"同步实时通信"又是怎么实现的？这节拆开讲。

### 两代总线：老的是 TIBCO Rendezvous，新的是 Apache Pulsar

**第一代（Legacy）**：据 Applied 官方发布的总线迁移案例，存量晶圆厂的 CIM 环境里并行跑着三套消息技术——**TIBCO Rendezvous（TibRV）作为主中间件、JMS（Java 应用访问总线的标准 API 封装层）、Kafka（流场景补充）**，彼此靠消息桥（bridge）互联。这条血统可以追溯到 FASTech 时代 CellWorks 配套的自家 MBX 消息中间件，到 Brooks/AMAT 时代收敛到商用标准件 TibRV 上。

**第二代（现在）**：Applied 已推出 **SmartFactory Message Bus Adapter（SFMBA），基于 Apache Pulsar + 自研适配器**。德州仪器李海 12 寸厂案例：30+ 个 CIM 系统（含 300Works、E3、APF 与自研系统）经"TibRV↔Pulsar 双模开关"逐系统灰度切换迁到统一 Pulsar，TLS + JWT 加固，消息桥全部退役。

### "同步实时通信"是怎么叠加出来的

关键认知：**发布/订阅总线本质是异步的，"同步"是在异步之上用 Request-Reply 模式实现的**：

```
请求方                          总线                        应答方
  │ 发布请求到 subject X          │                            │
  │ （消息头带动态 inbox 地址     │──多播投递──────────────→   │
  │  + correlation ID）          │                            │
  │ 阻塞监听自己的 inbox（带超时） │                            │
  │                              │     ←──发布应答到 inbox────│
  │ ←─────按 correlation ID 配对，返回调用方──────────         │
```

每次请求动态生成一个临时 inbox subject 作为"回信地址"，请求方阻塞等待 + 超时控制——调用方视角是一次同步 RPC，底层仍走总线。CIM 里的实际分工：**事件类**（批次移动、报警、数据上报）走异步 pub/sub 广播；**决策类**（RTD 问"下一批做什么"、E3 核对 Recipe、APC 查参数）走同步 request/reply。

**"实时"的物理基础**是 TibRV 的无存储转发架构：每台主机一个 rvd daemon，消息走 TRDP/UDP IP 多播直接扇出到订阅者，端到端毫秒级以下——代价是 best-effort（尽力而为）语义。可靠性需要处再用 **Certified Messaging（CM）**补：台账（ledger）+ 确认 + 重发 + 有序交付。

### 为什么后来换 Pulsar：两个结构性教训

1. **best-effort 会丢消息**：TibRV 多播的"快"以"尽力而为"为代价，fab 里丢消息 = 决策依据缺失。Pulsar 的 at-least-once 保证 + BookKeeper 持久化存储（broker/bookie 分离）把消息丢失降到几乎为零——用微小的持久化开销换确定性；
2. **三套并存 + 消息桥是技术债**：任何改动都要过桥，又慢又贵。统一 Pulsar 后一个平台覆盖队列 + 流两种模型（统一 API）、百万级主题（每台设备/传感器一个主题）、多租户、地理复制（跨厂/云同步）。SFMBA 适配器的价值是让 30+ 个应用不改业务逻辑就完成切换——**替换的是管道，不动房间**。

### 设计哲学

SmartFactory 总线始终贯彻一条原则：**领域内各系统各自为王，跨领域的"决策流"全部压到总线一条通道上**——这正是本章"领域内紧、领域间总线松"的物理实现。对比 SiView 路线（模块间 CORBA 点对点 + HAS 统一编排）可以看到两种集成哲学：AMAT 用"总线换灵活性"，IBM 用"预集成换确定性"。

### 本章小结

300works 在 SmartFactory 中是"制造执行极"，四领域经消息总线集成、E3 直连实现工艺闭环；周边 Material Control/Monitor/Alarm/Asset Trace/ATP 等组件按需拼装。总线实现上，老一代以 TibRV 多播承载实时性、以 Request-Reply 模式叠加同步语义（CM 补可靠性），新一代迁移到 Apache Pulsar（SFMBA 适配器）换取持久化确定交付与统一平台。AMAT 架构的本质是"领域内紧、领域间总线松"。

---

# 五、英飞凌弃选事件：一次教科书级的 MES 选型教训

## 5.1 事件经过（据轩田科技发展史，亲历者回忆）

2001/2002 年，英飞凌启动"World Class Information Technology（WIT）"计划，为美国最先进的 300mm 记忆体工厂选下一代 MES：

1. 评估后**最初选中 300Works**（当时是 Fastech/Brooks FactoryWorks 的 300mm 版本）；
2. 各厂自动化部门参加 Brooks 提供的培训——培训后才发现，**300Works 很多重要功能居然未完成开发，预计还要 2 年才能发布**；
3. 管理层改变方向，**放弃 300Works，改选 FAB300**（甚至为此产生了商务纠纷——定金已付）；
4. 英飞凌最终成为 **FAB300 第一个正式生产环境客户**（Intel 只是在实验工厂实施 FAB300），实施商是惠普。

当时的行情：一套 300mm MES 的授权价格接近**百万美元**量级。

## 5.2 这个案例告诉初学者什么

- **"选型 ≠ 看 PPT"**：MES 是十年期的资产，厂商路线图（roadmap）上的功能和已交付的功能是两回事——英飞凌是靠"全员培训"才发现问题的，这个笨办法反而有效：**把系统真用一遍再签合同**；
- **系统集成商的决定性作用**：当年的 MES 成功一半靠产品、一半靠实施商——惠普（2002 年与 Compaq 合并后交付风格转向商务主导）、IBM（自产自实施、正装文化）、TRW/TRG（国防承包商出身的半导体 SI）是三大主流 SI。今天的国产 CIM 热潮同样在重演"产品 + 实施"的双重竞争；
- **竞品的相互成就**：英飞凌弃 300Works 选 FAB300，客观上让 FAB300 抢下生产环境首单——两大 AMAT 产品线（300works/FAB300）的定位分化（开箱 Full-Auto vs 业务规则免编程）也多少带着这段历史的痕迹：**不同客户要的交付形态不同，没有一条产品线能通吃**；
- **失败是常态**：连百年大厂英飞凌都会选错再返工，说明 300mm MES 选型在 2000 年代初就是无人区的冒险。今天国产 CIM 的选型困境（"新人系统稳定验证周期长"）本质是同一问题的重演。

### 本章小结

英飞凌案例的三个教训：功能成熟度必须实测（培训即验收）、实施商与产品同等重要、早期 300mm MES 市场的残酷竞争塑造了今天 300works/FAB300 双线并行的格局。

---

# 六、端到端交互：一片 FOUP 在 300Works 工厂的旅程

按通用标准族（与 SiView 篇第九章同一框架，便于对比）走一遍全自动化链路：

```
【准备阶段】
(1) 工艺路线/规格在 300works 中定义（服务端业务逻辑，模板裁剪起步）

【投料与搬送】
(2) ERP 经消息总线/接口下达计划 → 300works 创建批次
(3) Material Control/XM 类能力向 MCS（大福/村田）发搬送任务
(4) FOUP 到达 load port（SEMI E84 握手）

【设备侧交互】
(5) SmartFactory EAP 完成 GEM300 握手，E87/E90 识别载具与基片
(6) APF 派工/排程（Dispatch/Scheduling）决策 → 300works 执行工单事务
(7) 生成 Process Job（E40）→ Control Job（E94）Start

【过程监控与工艺控制（AMAT 特色：E3 直连）】
(8) E3/FDC 经 E116 采集秒级 Trace 数据，实时判异常
(9) E3/R2R 依据量测计算修正量 → 直连回填工单参数（Run-to-Run tuning）
(10) E3 违规事件 → 300works 触发 OCAP/Hold；Alarm Management 降噪分诊

【完工与流转】
(11) 完工事件回 300works → WIP 更新 → APF 下一站派工 → 循环
(12) 全程 Monitor 监控 CIM 系统自身健康，维护管理模块动态调整设备派工资格
```

**与 SiView 篇第九章对照阅读**：链路骨架一致（标准使然），差异在三处——**派工决策**（IBM：RTD 内嵌 SiView 家族；AMAT：APF 独立领域）、**工艺控制**（IBM：SPC/APC/DCS 预集成；AMAT：E3 平台直连但独立交付）、**搬送接口**（IBM：XM/RXM + MTSC；AMAT：Material Control + 标准 MCS 集成）。

### 本章小结

300Works 工厂的自动化旅程与 SiView 同构——标准族决定了骨架一致；差异集中在派工、工艺控制、搬送三个模块的组织方式上，这正是两家公司商业模式的投影。

---

# 七、AMAT 家族横向对比与用户格局

## 7.1 AMAT 四大 MES 产品线的分工（官方口径）

| 产品 | 定位 | 典型场景 |
|---|---|---|
| **300works Full-Auto** | 300mm 全自动开箱方案 | 新建 12 英寸厂（官方称 >70% 新 300mm fab 选择） |
| **FAB300** | "无需编程部署自有业务规则"的 300mm MES | 需要深度自定义业务规则的客户（英飞凌 2003 年起） |
| **FACTORYworks / +** | 经典版 MES + 扩展包 | 存量 200mm 厂、封装相邻行业 |
| **PROMIS** | 存量主力 | 4–8 英寸厂 |
| （Workstream） | 最早的老牌 MES（Consilium 出身） | 存量维护为主 |

**一条产品线一个交付形态**：300works 卖"开箱全自动"、FAB300 卖"规则自定义"、PROMIS/FACTORYworks 卖"存量延续"——AMAT 用并购收来的四个产品分别卡住四个细分市场。

## 7.2 用户格局（据公开报道口径）

哥瑞利招股材料相关报道给出的使用格局（细节可信度中等，供参考）：

- **台积电**：核心管控自研（TOCS 口径），外部配套采购 AMAT 300Works/FAB300 用于设备自动化与工艺数据分析；
- **三星**：核心自研 SE-MES，AMAT 300Works 广泛部署于 12 英寸产线；
- **英特尔**：高端制程用 IBM SiView，规模化产线以 FAB300 为核心；
- **美光/德仪**：自研 MES 为主，搭配 AMAT FDC/APC 或西门子 Camstar。

**解读**：大厂普遍是"自研内核 + 商用外围"的混合体——300Works 在多数大厂里承担的是**设备自动化与工厂自动化那一部分**（Full-Auto 的强项），而把业务规则最核心的部分握在自己手里。这与 SiView 客户的用法（内核级采用 + 深度改造）形成有趣的镜像。

## 7.3 三条路线总结（SiView vs 300works vs 自研）

| 路线 | 代表 | 优势 | 代价 |
|---|---|---|---|
| IBM 紧耦合全家桶 | SiView | 预集成深度高、上线快、单晶圆控制成熟 | 定制绑定深、技术栈古老 |
| AMAT 开箱 + 总线 | 300works Full-Auto | 90 天首片、四领域交钥匙、混搭相对灵活 | 领域内仍绑定 AMAT、深度定制需另付 |
| 大厂自研 | TOCS（台积电）/ SE-MES（三星） | 业务规则 100% 自持、护城河最深 | 自研成本极高、依赖强 IT 团队 |

### 本章小结

300works/FAB300/PROMIS/FACTORYworks 四线分工卡位不同细分市场；大厂用户多为"自研内核 + 300Works 管自动化"的混合模式。三条路线（IBM 全家桶 / AMAT 开箱 / 大厂自研）没有最优解，只有与组织能力匹配的选择。

---

# 附录：300Works 相关术语速查表

| 缩写/名词 | 全称/说明 | 一句话解释 |
|---|---|---|
| 300works | SmartFactory MES 300works | AMAT 300mm MES，Full-Auto 开箱自动化方案 |
| Full-Auto | — | 300works 的全自动化交付形态（90 天首片） |
| FAB300 | — | AMAT 另一 300mm MES，卖点是业务规则免编程部署 |
| FACTORYworks | — | FASTech 出品的经典 MES（C/C++ + VB 客户端） |
| CellWorks / MBX | FASTech 中间件 | FactoryWorks 时代的稳定中间件 |
| WIT | World Class Information Technology | 英飞凌 2001/02 的下一代 MES 选型计划 |
| APF | Applied Productivity Family | AMAT 生产效率框架（派工/排程/报表/仿真） |
| E3 | Applied E3 | AMAT 工艺质量平台（FDC/R2R/SPC/RMS/EPT） |
| Message Bus | 消息总线 | SmartFactory 四领域之间的集成层 |
| WSPM | Wafer Starts Per Month | 月投片量（120K WSPM 即月投 12 万片） |
| first wafer start | 首片投产 | 新厂 CIM 上线的关键里程碑（300works 宣称 90 天） |
| Material Control | — | WIP 移动自动化组件 |
| MES for ATP | Assembly / Test / Packaging | 面向后段封测的 MES 变体 |
| Monitor | — | CIM 系统自身故障检测与预测组件 |
