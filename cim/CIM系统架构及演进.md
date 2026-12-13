# 半导体 CIM 系统架构及演进（写给初学者的全景入门）

> **阅读对象**：刚入行的半导体新人，不需要任何 CIM/制造执行系统背景。
>
> **配套架构图**：分层架构图见同目录 `CIM整体架构.drawio`，可用 [draw.io](https://app.diagrams.net) 或 VS Code 的 "Draw.io Integration" 插件打开查看、缩放与二次编辑。本文第一章 1.3 节有对应的 ASCII 简版图，方便在纯文本环境阅读。
>
> **阅读约定**：每个系统都按"它是什么 → 为什么需要它 → 怎么来的 → 和别的系统怎么配合"四步讲；每章以"本章小结"收尾。文中历史事实（收购、标准发布）均经公开资料核对，不确定处已用"约/前后"等字样标注。

## 如何读这份文档

- **第一遍（建立地图，约 1 小时）**：只读第一章总览 + 每章的"本章小结"，目标是能回答：CIM 包含哪几层？MES 为什么是"车间大脑"？FDC、SPC、APC 各管什么？SEMI E10 是标准还是产品？
- **第二遍（按岗位取用）**：
  - 做 MES/派工方向 → 第二章 + 第三章；
  - 做设备自动化（EAP/EAP 接口）方向 → 第四章 + 第八章（SEMI 标准是必修）；
  - 做工艺质量/FDC/SPC 方向 → 第五章；
  - 做良率/数据分析方向 → 第六章；
  - 想了解行业格局与求职 → 第九章、第十章。

---

# 一、总览：CIM 的定位、分层架构与章节地图

## 1.1 一句话定位

**CIM（Computer Integrated Manufacturing，计算机集成制造）不是一个软件，而是晶圆厂全部制造管理软件的集合**——它是整座工厂的"神经系统 + 大脑"：负责把人的决策变成机器可执行的动作，把机器的行为变成人可分析的数据。

"CIM"这个概念最早由美国学者 Joseph Harrington 在 1973 年出版的《Computer Integrated Manufacturing》中提出，最初是一个管理学思想；把它在半导体行业落地成一套完整软件体系的，是以应用材料（AMAT）、IBM 为代表的企业和 SEMI 的标准组织。一片晶圆从投入到产出要经历几百台设备、几百乃至上千道工序，离开 CIM 体系，任何工厂都不可能维持稳定量产。

理解 CIM 时最重要的一句话：**工厂里的信息系统并不是简单的 IT 产品，本质上它是业务的最佳实践（Business Best Practice）**——买回一套 CIM，等于买回了先进工厂几十年踩坑沉淀下来的管理方法。

## 1.2 为什么晶圆厂必须有 CIM

半导体制造有四个极端特征，决定了"人管"不可行：

1. **工序极长**：一颗先进逻辑芯片要经过上千道工序，任何一片晶圆的加工履历都必须完整可追溯；
2. **产品极多**：一条产线同时跑几十上百种产品，每种产品的工艺路线（Flow）不同；
3. **节拍极快**：机台秒级产生过程数据（Trace Data），人工根本看不过来；
4. **容错极低**：一片晶圆价值可能数万美元，一次误操作、一次参数漂移就是真金白银的报废。

这四个特征对应的正是"加工、检查、搬运、存取、返工、报废"六类生产行为，CIM 的每个子系统各管一类行为。工厂追求的目标可以概括为"所想即所管，所管即所见"。

## 1.3 整体分层架构

CIM 的经典分层视角是**自下而上**：设备层产生数据，自动化层连接设备，采集层收集数据，控制层用数据控制工艺，执行层用数据调度生产，分析层从数据中提炼良率，计划层决定生产什么。下图与 `CIM整体架构.drawio` 一致（简化版）：

```
┌─────────────────── 计划与供应链层 ───────────────────┐
│        ERP │ Factory Planning/APS │ SCM │ WMS        │
├─────────────────── 良率与质量分析层 ──────────────────┤
│   YMS 良率管理 │ 缺陷/量测管理 │ WAT/CP │ RTP 报表    │
├─────────────────── 制造执行层 ───────────────────────┤
│  MES（大脑：Modeling/PRP/WIP/EDC/OCAP/RCP）           │
│  RTD 实时派工 │ RTS 排程 │ AMA 自动化桥               │
├────────────── 工艺质量控制层（EES）───────────────────┤
│  RMS │ FDC │ R2R/APC │ SPC │ EPT   （E3/Catalyst…）  │
├─────────────────── 数据采集层 ───────────────────────┤
│  EDA 数据采集 │ Trace/Summary 数据 │ 设备状态(E10)    │
├─────────────────── 设备自动化层 ─────────────────────┤
│  EAP（SECS/GEM 桥梁）│ MCS/AMHS 调度 │ Recipe 远程   │
├─────────────────── 设备层 ───────────────────────────┤
│  工艺设备 │ 量测/检测设备 │ AMHS 执行设备(OHT/Stocker)│
└──────────────────────────────────────────────────────┘
        （右侧横向支撑：OPI 操作终端、数据库/数据中台）
```

两条主线贯穿全图：

- **数据流（自下而上）**：设备秒级吐出 Trace 数据 → EAP/EDA 采集 → FDC/SPC 判断好坏 → YMS 聚合成良率 → 报表呈现给管理者；
- **控制流（自上而下）**：ERP 下计划 → MES 下指令 → RTD 派工 → EAP 让设备执行 → APC/FDC 出异常时回调工艺参数。

## 1.4 全文章节地图

| 章节 | 内容 | 对应架构层 |
|---|---|---|
| 第二章 | 发展历程：从纸质流程单到智能工厂 | 全景 |
| 第三章 | MES、RTD/RTS 等制造执行系统 | 制造执行层 |
| 第四章 | EAP、MCS/AMHS、EDA | 设备自动化层 + 数据采集层 |
| 第五章 | RMS、FDC、R2R/APC、SPC、EPT（E3 类平台） | 工艺质量控制层 |
| 第六章 | YMS、缺陷管理、RTP 报表 | 良率与质量分析层 |
| 第七章 | ERP、排产、WMS | 计划与供应链层 |
| 第八章 | SEMI/MESA/ISA-95 行业标准 | 横切 |
| 第九章 | 市场格局与国产化 | 横切 |
| 第十章 | 新人学习路径建议 | 横切 |

### 本章小结

CIM 是晶圆厂制造管理软件的总称，分六层：设备层 → 设备自动化层 → 数据采集层 → 工艺质量控制层 → 制造执行层 → 良率分析层，外加计划/供应链层。数据自下而上流动，控制自上而下贯彻；MES 是执行中枢，EAP 是设备桥梁，E3 类平台是工艺质量守门员，YMS 是良率数据平台。

---

# 二、发展历程：从纸质流程单到智能工厂

## 2.1 萌芽期（1970 年代）：纸质 Traveler 与 CAM 系统

最早的晶圆厂靠"纸质流程单（Traveler）"跟批走：一片批次的晶圆走到哪个工站，操作员在纸单上签名盖章，工程部靠翻纸统计产量和良率。这个时代的"系统"只有两类：机台上的数控程序，以及一些单点 CAM（计算机辅助制造）工具。美国厂商 Consilium 在 70 年代开发出的 Comet 系统是这一时期的代表——它负责收集生产信息、辅助决策、传播指令，已经非常接近后来 MES 的理念。

同一时期，"CIM"作为管理概念被提出（Harrington，1973），日企（丰田）的 jidoka（自働化）思想也在影响工厂：让机器自己发现异常并停下，这为后来的 FDC/SPC 埋下伏笔。

## 2.2 奠基期（1980 年代）：MES 概念与第一批 SEMI 标准

- **1980 年前后**：SEMI 发布 SECS-I（E4）标准，第一次让"主机和设备对话"有了统一协议；随后 SECS-II（E5）定义了消息内容。这是整个设备自动化体系的地基。
- **1986 年**：SEMI E10（设备可靠性、可用性、可维护性 RAM 与利用率）发布最初版本，让"设备坏了多久、修了多久"有了统一算法。
- **80 年代末 / 1990 年**：美国研究机构 AMR（Advanced Manufacturing Research）正式提出 MES（制造执行系统）概念，用来弥合"上层 ERP 计划"与"下层车间控制"之间的断层。
- 美国行业协会 SEMATECH（1987 年成立）大力推动晶圆厂自动化整合，各大 IDM 内部自研系统（IBM 的 CIM 框架等）蓬勃发展。

## 2.3 成型期（1990 年代）：MESA 模型、GEM 与 MES 争霸

- **1992 年**：MESA International（MES 国际联合会）成立，推动 MES 概念普及；同年 SEMI 发布 **E30（GEM，通用设备模型）**——直到今天，买任何一台半导体设备，"支持 SECS/GEM"仍是默认要求。
- **1997 年**：MESA 发布白皮书，提出 MES 的 **11 个功能模型**（资源分配、工序调度、文档控制、数据采集、劳工管理、质量管理、维护管理、产品追踪、绩效分析……），规定具备其中一项或多项即可算 MES 系列产品。
- **1990 年代中后期**：300mm 晶圆厂即将到来，SEMI 针对 300mm 制定了一系列自动化标准（E40 Process Job、E87 Carrier Management、E90 Substrate Tracking、E94 Control Job），即今天 AMHS 与自动化出货的基石。
- MES 商业市场上，Consilium（WorkStream DFS）、加拿大 Promis（PROMIS）、FASTech（FactoryWorks）群雄并起。PROMIS 因价格策略成功，成为 8 英寸厂采用最多的 MES，台积电、联电早期均采用过。

## 2.4 并购整合期（1998–2007）：两大阵营的形成

这一阶段是理解"今天市面上 CIM 产品从哪来"的关键，应用材料（AMAT）用一系列收购吃下了整个 MES 市场：

| 年份 | 事件 | 今天的遗产 |
|---|---|---|
| 1998.10 | AMAT 以约 4200 万美元股票收购 **Consilium**（12 月完成交割） | WorkStream DFS；下一代产品 **FAB300** |
| 1999 | IBM 在内部系统 POSEIDON（1995）基础上发布 **SiView**，用于自家 12 英寸产线 | SiView 后被台积电、格芯等采用 |
| 1999 | 加拿大 Promis 被 PRI Automation 收购（约 4800 万美元） | PROMIS |
| 2001 | Brooks Automation 收购 PRI Automation（含 PROMIS） | PROMIS 归入 Brooks Software |
| 2007 | AMAT 以 1.25 亿美元收购 Brooks Software 事业部 | **PROMIS、FactoryWorks、300Works** 一并归入 AMAT |

最终形成"**两超**"格局：AMAT 拥有 Workstream、PROMIS、FactoryWorks、FAB300/300Works 全产品线；IBM 的 SiView 是另一极。其余老牌独立 MES 厂商基本退出或转型。

## 2.5 智能化与国产化期（2010 年代至今）

- **数据采集标准化**：SEMI E116（EDA）/ E120 / E125 / E134（2000 年代中前期陆续发布）让设备数据采集从"每家自定义"走向标准接口，为大数据/AI 铺路；
- **异常管理标准化**：SEMI E157（2000 年代中期）规范了 OCAP 异常处理流程；
- **AI 与智能制造**：FDC/SPC/APC 全面引入机器学习（虚拟量测 VM、上下文模式匹配 CPM 等），"智能工厂（Smart Fab）""数字孪生"成为主流叙事；
- **国产化**：中美贸易战后，晶圆厂 CIM 供应链安全提上日程。国产厂商（上扬软件 uMES、赛美特、哥瑞利、石竹科技等）在 8/12 英寸厂加速导入，E3 类工艺质量平台与 YMS 是正在补齐的短板。

### 本章小结

CIM 的演进主线：70 年代纸质单据 + 单点 CAM → 80 年代 SECS 通信与 MES 概念诞生 → 90 年代 MESA 模型 + GEM 标准让行业"说同一种话" → 1998–2007 年 AMAT 用四笔收购（Consilium、Promis 经 PRI/Brooks 曲线入手、FAB300 等）与 IBM SiView 形成两超格局 → 2010 年后进入 AI/数据驱动与国产化替代并行的新阶段。看懂这段历史，就能看懂今天所有 CIM 产品的名字从哪来。

---

# 三、制造执行层：MES 与它的伙伴

## 3.1 MES：车间的大脑

**它是什么**：MES（Manufacturing Execution System，制造执行系统）是整个制造过程业务逻辑的控制与记录中枢，被称为"车间大脑"。整个工厂"哪些晶圆、走什么路线、现在在哪、下一步干什么"，全部由 MES 决定并留痕。

**发展由来**：概念由 AMR 在 1990 年前后提出、MESA 1992 年推广；半导体 MES 的具体产品则源于 70 年代的 CAM 系统（Consilium Comet → WorkStream），并经 1998–2007 年并购整合成 AMAT 与 IBM SiView 两大阵营。国内大厂多采用 SiView 系或 AMAT 系，新兴厂开始尝试国产 MES。

**核心模块**（各模块数据高度关联，缺一不可）：

- **Modeling（建模）**：把工厂的工艺路线、工站、设备、物量关系建成数字模型，是所有其他模块的基础；
- **PRP（Process Route Planning / 派工准备）**：生产控制的基础，决定批次（Lot）的路径与开工准备；
- **WIP（在制品管理）**：运行的核心，管理每一批晶圆的状态、位置、等待时间、优先级；
- **EQP（设备管理）**：设备资格、状态、产能档案——PRP、WIP、EQP 是不可分割的整体；
- **EDC（Equipment Data Collection）**：按批次收集量测/工艺特性数据，是 MES 内嵌的"小型数据采集器"；
- **OCAP（Out-of-Control Action Plan）**：判异后的处置行动计划——发现异常"下一步怎么办"（继续、重测、返工、报废）都由它定义与触发；
- **RCP（Recipe Control Parameters / 配方参数管理）**：机台配方参数的版本与权限管理；
- 此外还有 Constraint（约束）、Monitor（监控）等模块。

**判断标准**：一套半导体 MES 是否"能用"，业内通常看它能否支撑全自动化（Auto1 → Full Auto）——即无人干预下完成投料、派工、执行、搬移、产出全流程。

## 3.2 RTD / RTS：实时派工与排程

**它是什么**：RTD（Real Time Dispatch，实时派工）决定"下一批该上哪台机"（Where Next）与"机台空了先做哪批"（What Next）；RTS（Real Time Scheduling）做更长周期的排程。

**为什么需要**：MES 只能按优先级顺序派工，而现代工厂追求"自动化率 + 设备匹配率 + 周期时间（CT）"最优，必须在派工瞬间综合权衡：设备状态、批次优先级、下游瓶颈（瓶颈工站不饿死）、搬送距离、机台匹配资格等——这是大量业务 Know-how 的集合，通常需要专门的求解器（Solver）辅助。

**发展由来**：派工规则最早写死在 MES 里；90 年代 200mm 厂自动化升级中独立成系统；300mm 时代因 AMHS 大规模铺开，RTD 与天车/AGV 联动成为标配。AMAT 体系中的对应产品组合是 APF（Applied Productivity Family）成员。

## 3.3 AMA：MES 与自动化的桥

AMA（Advanced Manufacturing Automation）是 RTD 与 MES 之间的调度桥梁：RTD 算出结果后，由 AMA 调用 MES 接口完成工作准备（WIP 状态变更、设备预定）与执行调度。可以理解为"RTD 是参谋，AMA 是执行官"。

### 本章小结

制造执行层三件套：**MES 是大脑**（Modeling 定框架、PRP/WIP/EQP 是骨架、EDC 是感官、OCAP 是应急反射），**RTD/RTS 是指挥官**（用业务 Know-how + 求解器追求全局最优），**AMA 是传令兵**。MES 的产品史就是半导体 CIM 的并购史：Workstream（Consilium）、FAB300、PROMIS、FactoryWorks、300Works 都归于 AMAT，SiView 属于 IBM。

---

# 四、设备自动化与数据采集层：EAP、MCS/AMHS、EDA

## 4.1 EAP：设备与系统的桥梁

**它是什么**：EAP（Equipment Automation Program）是设备和上位系统（MES/RTD/FDC）之间的唯一桥梁，起承上启下作用。没有 EAP，MES 对设备一无所知，设备对指令一无所应。

**主要职责**：

- **通信初始化**：与设备建立 SECS 链路（HSMS）、握手（E30 GEM）；
- **Recipe 管理**：配方上传/下载/比对，保证机台跑的是"该跑的那一版"；
- **远程控制**：Process Job（E40）/ Control Job（E94）下发，远程 Start/Stop；
- **进度与报警监控**：批次开始/结束事件、Alarm 上报分发；
- **数据采集**：一类是工艺特性参数（膜厚、线宽等），一类是加工特性参数（功率、真空度、压力等 Trace 数据）——后者正是 FDC 的数据源。

**发展由来**：EAP 的历史就是 SEMI 通信标准的历史——1980 年 SECS-I（串口）、1980 年代 SECS-II（消息语义）、1993 年前后 HSMS（E37，TCP/IP）、1992 年 GEM（E30，统一设备行为模型）、300mm 时代补充 E40/E87/E90/E94。设备商出厂即带 GEM 接口，EAP 负责把几百台不同厂商的设备"翻译"成统一的逻辑设备。第三方 EAP/通信组件市场上有 Cimetrix（CIMConnect）、PEER Group 等，国内厂商也有自研实现。

## 4.2 MCS 与 AMHS：让晶圆自己"走路"

**它是什么**：MCS（Material Control System）是物料控制系统，统一调度全厂载具（FOUP、Lot Box）与搬送设备；AMHS（Automated Material Handling System，自动搬送系统）是物理执行网络——300mm 厂的 OHT 天车、Stocker 自动仓库、AGV 等。

**为什么需要**：300mm 晶圆一盒约 25 片、价值数十万美元，人工搬运既慢又危险；且先进厂搬送距离以公里计，只有全自动 AMHS 才能支撑 RTD 的派工决策落地。MCS 把"货在哪、怎么送、送多久"数字化，与 RTD 联动实现"派工即搬送"。

**发展由来**：AMHS 是 300mm 标准化浪潮（E87 载具管理、E90 基板追踪、E94 控制作业）的直接产物；硬件市场上大金（Daifuku）、村田（Murata Machinery）长期主导，AMHS 软件/调度与 MCS 早期由 PRI Automation（后并入 Brooks）等提供。

## 4.3 EDA：秒级数据的标准化通道

**它是什么**：EDA（Equipment Data Acquisition）是 SEMI E116/E120/E125/E134 一族标准定义的设备数据采集接口：设备主动、高频（毫秒/秒级）、大数据量地向工厂推送过程数据（Trace Data）与摘要数据（Summary Data）。

**为什么需要**：FDC 要做秒级故障侦测，靠 MES 的 EDC（批次粒度）来不及，也扛不住数据量。EDA 把"采集什么、怎么订阅、怎么传"标准化后，FDC/SPC/大数据平台可以直接订阅设备数据流，而不必每个设备厂商写一套私有采集逻辑。

### 本章小结

设备自动化层三员大将：**EAP** 是"翻译官"（SECS/GEM 协议栈的落地者，管通信、Recipe、远程控制、报警），**MCS/AMHS** 是"物流网"（300mm 标准催生的自动搬送体系），**EDA** 是"数据高速公路"（E116 族标准，秒级数据直达分析系统）。这一层的所有行为都由 SEMI E 系标准定义——它是设备商与晶圆厂之间的"通用语法"。

---

# 五、工艺质量控制层：E3 类平台（RMS、FDC、R2R/APC、SPC、EPT）

## 5.1 这一层的定位

这一层在业内常被称作 **EES（Equipment Engineering System，设备工程系统）**，代表产品是应用材料的 **E3 平台**（2008 年正式发布，现属 Applied SmartFactory 产品线，模块包括 RMS、FDC、R2R、SPC、EPT 等）。同类产品有 KLA Catalyst、PDF Solutions Exensio、TEL TACT、ASML（原 HMI）ControlWorks、INFICON FabGuard 等。

四个核心模块的分工一句话记牢：**RMS 管参数边界、FDC 管设备坏没坏、APC 管参数怎么调、SPC 管调完之后统计上是否受控**。

## 5.2 RMS：配方管理系统

**它是什么**：Recipe（配方/菜单）是机台执行工艺的具体参数集合。RMS 用于卡控工艺特性参数——上料确认机台内菜单设置是否在 SOP 规范内，超出就不允许 Run 货。

**为什么需要**：晶圆厂事故的头号来源之一是"机台里被手动改了参数"。RMS 把配方版本、权限、比对全部系统化，MES/RTD 派工前先过 RMS 校验，从源头卡死非法参数。

## 5.3 FDC：故障侦测与分类

**它是什么**：FDC（Fault Detection & Classification）卡控加工特性参数和 Alarm 控制，监控周期一般是**秒级**，支持对 Trace Data（逐秒过程数据）和 Summary Data（摘要统计）进行管控。

**它看什么**：以 PVD 溅射为例，Recipe 分为通气、点火、成膜、真空几个 Step，每个 Step 关注电流、电压、功率（P=UI）、氩气流量、气压等与 Recipe 相关的参数；同时还有与 Recipe 无关的机台健康参数（如 Target 靶材寿命），后者用 Summary 值监控即可，不必逐秒采 Trace。

**发展由来**：源于 jidoka"机器自己发现异常"的思想，2000 年代随 EDA 数据采集标准化与算力普及而大规模落地；早期靠阈值规则，近年大量引入机器学习（上下文模式匹配 CPM、异常检测模型），从"出了事再查"走向"苗头就报警"。

## 5.4 R2R / APC：先进过程控制

**它是什么**：APC（Advanced Process Control）以"Run"（一个 Lot 或一片 Wafer 的加工）为单位，用模型自动微调机台 Recipe 参数，把工艺输出拉回目标值，核心是 R2R（Run-to-Run）控制。它接收两路输入：

- **反馈（Feedback）**：本站加工后的量测结果，修正下一 Run——比如刻蚀速率连续漂移，下一批自动加时间；
- **前馈（Feedforward）**：上游量测结果提前修正本站——比如上游膜厚偏厚 +1.4%，CMP 站提前调整研磨时间与压力。

**它解决什么**：机台会"慢慢漂"——腔体积垢、研磨垫老化、原材料批次差异。定期 PM 能拉回来，但两次 PM 之间的漂移就靠 APC 抵消，避免误差累积。

**边界关系**：FDC 报 Fault 时 APC 必须停手（设备坏了先修设备）；APC 的调整范围受 RMS 约束；调整后是否长期受控由 SPC 验证。

## 5.5 SPC：统计过程控制

**它是什么**：SPC（Statistical Process Control）通过对工艺特性参数的统计学分析识别工艺能力，计算关键特性 CP/CPK 值量化评价过程能力；用控制图（X-bar、EWMA 等）可视化，并用判异规则（超出控制限、连续偏移等）自动 Alarm 并触发 OCAP。

**发展由来**：方法论可追溯到休哈特（W. A. Shewhart）1924 年发明的控制图；半导体行业在 80–90 年代将其软件化并与 OCAP 流程打通，成为 MES/E3 的标准组件。SPC 与 APC 的关系常被概括为："**SPC 管看（现在是否失控），APC 管改（下一批怎么修正）**"。

## 5.6 EPT：设备绩效追踪

EPT（Equipment Performance Tracking）监控每台机台的运行绩效，提供可视化与统计报表，识别瓶颈、评估 OEE，是 E3 平台内与 SEMI E10/E79 指标体系衔接的模块。

### 本章小结

工艺质量控制层（E3 类平台）= **一守一察一调一评**：RMS 守住参数边界，FDC 察觉秒级异常，R2R/APC 调回目标值（反馈 + 前馈），SPC 评价长期受控水平（CP/CPK + 判异），EPT 评估设备绩效。它站在数据采集层之上、MES/RTD 之下，是良率的"守门员"——设备异常挡在这层，就不会流到下游变成良率损失。

---

# 六、良率与质量分析层：YMS 与报表体系

## 6.1 YMS：良率管理系统

**它是什么**：YMS（Yield Management System）是良率数据的收集与分析平台。用户可以在平台上按三个维度自助分析：Spread Sheet（表格）、MAP（Wafer Map）、Chart（图表）。功能模块主要包括 Defect（缺陷）、Bin（测试分类）、Inline（在线量测）、WIP（在制）、Parameter（参数）。

**它聚合什么**：

- **Defect**：Inline 缺陷检测数据（与 KLA 等检查机/AOI 数据联动），按 Layer/Stage 展示缺陷分布与趋势；
- **Yield**：CP Yield（晶圆测试良率）与 Shipping Yield（出货良率）两部分；
- **Station/参数**：每个 Layer、Stage 的 EDC 表现——OOC/OOS 指标、一次过/返工后过/fail/scrap 的比例统计。

**为什么需要**：良率是晶圆厂的生命线，但良率问题的根因散落在设备参数、缺陷图谱、测试数据里。YMS 把这些异构数据聚合到统一平台做关联分析（"缺陷多的批次是不是参数也漂了"），是工艺工程师定位良率损失的第一入口。

**发展由来与同类**：良率分析软件从 90 年代 IDM 内部工具演化而来，商品化代表有 KLA Klarity、PDF Solutions Exensio、Synopsys Yield Explorer 等；国内以广立微（测试芯片 + 良率数据分析）等为代表。它与 E3 类平台的分工：**E3 管单台设备/单道工艺的"当下"，YMS 管全厂良率的"全局"**。

## 6.2 RTP：报表系统

RTP（Reporting）做各维度数据的展示与下钻：FAB 级指标（交付类 + 质量类 + 效率类）、LOT、Equip（设备）、WIP、Inline 等。工厂管理的三大基础指标——**库存（WIP/结存）、CT（流程时间）、产能（单位时间产出）**——及其关联指标（吞吐量 FAB In/Out、设备 OEE、一次通过率等）都在这里呈现。

### 本章小结

良率与质量分析层回答"昨天发生了什么、为什么、明天怎么改善"：YMS 聚合 Defect/Bin/Inline/WIP/Parameter 五类数据做关联分析，RTP 把库存、CT、产能、良率变成管理者看得见的仪表盘。它消费下游所有层的数据，是 CIM 数据流的终点。

---

# 七、计划与供应链层：ERP、排产与 WMS

**ERP（企业资源计划）**：管理订单、物料、财务、采购等企业级资源，向制造执行层下达生产计划（月/周），并从 MES 回收产出实绩。半导体 ERP 主流为 SAP。

**Factory Planning / APS（排产）**：把订单需求按产能、设备维护计划、物料齐套性排成可执行的车间计划。晶圆厂排产是典型的大规模约束优化问题（上千产品 × 上千设备 × 重入型工艺路线），通常与 MES 的 Modeling 数据联动。

**SCM（供应链管理）**：管理晶圆厂上下游——原料供应商、封测厂、客户交付承诺（ATP/CTP），尤其在多厂区、代工模式下决定"哪张单投哪个厂"。

**WMS（仓储管理）**：对仓库实物进行管理控制——上下货架、移库、出入库、IQC（来料检验）等，与 AMHS 的自动仓库（Stocker）通过接口联动。

### 本章小结

计划与供应链层是 CIM 的"顶层决策"：ERP 定做什么、APS 定怎么做、SCM 定与谁协同、WMS 定物料在哪。它通过 MES 与车间发生关系，自己不直接碰设备。理解这层的关键是记住粒度差异：计划层管"批/订单"，MES 管"Lots"，设备层管"Run/Wafer"。

---

# 八、行业标准体系：SEMI 标准、MESA 与 ISA-95

初学者最容易混淆的一件事：**产品名（如 E3、SiView）和标准编号（如 SEMI E10、E30）是两个维度的东西**。标准是行业"通用语法"，产品是遵守语法的"方言"。

## 8.1 SEMI E 系列（设备自动化与数据，最常打交道）

| 标准 | 名称 | 作用 |
|---|---|---|
| **E4 / E5 / E37** | SECS-I / SECS-II / HSMS | 设备与主机通信协议：串口 → 消息语义 → TCP/IP |
| **E30** | GEM | 通用设备模型：统一设备的通信行为（事件、报警、变量、Recipe） |
| **E40 / E84 / E87 / E90 / E94** | Process Job / 并行交接 / 载具管理 / 基板追踪 / Control Job | 300mm 自动化基石：加工作业、E84 交接握手、FOUP 追踪 |
| **E10** | 设备 RAM 与利用率 | 六种互斥设备状态（生产/待机/工程/计划停机/非计划停机/非计划外）+ MTBF/MTTR/Availability 算法；设备验收时报"按 E10 的 MTBF" |
| **E79** | 设备生产率 | OEE 类指标的标准定义 |
| **E116 / E120 / E125 / E132 / E134** | EDA 族 | 设备数据采集的标准化（订阅、自描述、认证、数据管理） |
| **E157** | 异常管理 | 规范 OCAP 异常处置流程与数据结构 |
| **E187** | 设备资安 | 晶圆厂设备网络安全要求（近年热点） |

## 8.2 SEMI S/F 系列（安全与设施）与 MESA/ISA-95

- **S2（设备安全）/ S8（人机工学）/ S10（风险评估）/ F47（电压瞬降耐受）**：设备采购与 EHS 常见要求；
- **MESA 11 功能模型（1997）**：MES 的功能定义蓝图，虽为离散制造而写，半导体 MES 同样参照；
- **ISA-95 / IEC 62264**：企业（ERP）与制造（MES）之间集成的分层模型，是"CIM 五层金字塔"的标准表达。

### 本章小结

标准体系分三支：**SEMI E 系**管设备怎么连、数据怎么传、状态怎么算（E10/E30/E87/E116 最常用）；**SEMI S/F 系**管安全与设施；**MESA/ISA-95** 管软件功能边界与系统分层。新人不需要背编号，但 E10（设备指标）、SECS/GEM（E4/E5/E30/E37）、E87/E90/E94（自动化）三组要能"听到就反应过来"。

---

# 九、市场格局与国产化

## 9.1 全球格局：两超 + 群雄

- **MES 两超**：AMAT（Workstream / FAB300 / PROMIS / FactoryWorks / 300Works + SmartFactory 全家桶）与 IBM SiView（台积电、格芯等采用）；此外西门子（Opcenter Semiconductor，原 CAMstar）、Critical Manufacturing 等在特定细分市场占位；
- **E3 类工艺质量平台**：Applied E3、KLA Catalyst、PDF Exensio、TEL TACT、ASML ControlWorks、INFICON FabGuard；
- **良率分析**：KLA Klarity、PDF Exensio、Synopsys Yield Explorer、广立微等；
- **大型 IDM/代工厂普遍自研一部分**：三星（自研 MES 体系）、台积电（MES 基于 SiView 深度定制 + 自研良率平台）——因为 MES 承载核心竞争力，头部厂倾向于"买骨架、自研血肉"。

## 9.2 国产化进展

中美贸易战后，CIM 的供应链安全成为国内晶圆厂（尤其新建厂）的必答题。国产厂商代表：

- **MES 方向**：上扬软件（uMES，面板 + 半导体）、赛美特（2020 年前后由芯享科技等整合而来）、哥瑞利、石竹科技等；
- **E3/工艺质量方向**：FDC/SPC/APC 平台是国产化最难啃的部分——门槛不在写软件，而在"工艺 Know-how 的沉淀"，这也是全行业公认的短板；
- **机遇**：国内新建 12 英寸厂多、扩产快，国产 CIM 借"贴身服务 + 定制灵活 + 自主可控"切入；风险在于新人系统的长期稳定性验证周期长。

### 本章小结

市场格局 = MES 两超（AMAT、IBM SiView）+ 工艺质量/良率平台多强（KLA、PDF、TEL、ASML）+ 大厂自研。国产 CIM 正在从 MES 切入向上突破，E3 类平台的工艺 Know-how 是最后也是最难的一环。

---

# 十、给新人的学习路径建议

1. **先立框架**：把 1.3 节的分层图背下来，之后遇到的每一个系统名词都先问"它在哪一层"；
2. **按岗位深入**：做开发 → 深挖 MES 数据模型（Lot/WIP/EQP 关系）与 EAP/SECS 编程；做工艺/质量 → 深挖 EDC/FDC/SPC 数据链路与 OCAP 流程；
3. **读标准原文**：E10、E30（GEM）、E5（SECS-II 消息）三份是设备工程师的"必修课"，SEMI 官网可购，多数公司内部有标准库；
4. **跑通一台模拟器**：用开源 SECS/GEM 模拟器（如 secsgem（Python））在自己电脑上搭一台"虚拟设备"，与测试主机通一次 S1/S2/S6/S7 消息，比读十篇文章都有体感；
5. **积累业务词汇**：本章的缩写（PRP/WIP/OCAP/RTD/OHT…）只是冰山一角，遇到新缩写随手记录，三个月后你就是半个"行话词典"。

---

# 附录一：术语速查表

| 缩写 | 全称 | 一句话解释 |
|---|---|---|
| CIM | Computer Integrated Manufacturing | 晶圆厂制造管理软件总称 |
| MES | Manufacturing Execution System | 车间大脑，制造执行中枢 |
| EAP | Equipment Automation Program | 设备与上位系统的通信桥梁 |
| RTD | Real Time Dispatch | 实时派工（What Next / Where Next） |
| MCS | Material Control System | 物料/载具调度控制 |
| AMHS | Automated Material Handling System | 自动搬送系统（OHT/Stocker） |
| RMS | Recipe Management System | 配方管理与参数卡控 |
| FDC | Fault Detection & Classification | 秒级故障侦测与分类 |
| R2R | Run-to-Run | 以 Run 为单位的参数自动修正 |
| APC | Advanced Process Control | 先进制程控制（R2R + 反馈/前馈） |
| SPC | Statistical Process Control | 统计过程控制（控制图/CP·CPK） |
| EDC | Equipment Data Collection | 批次级设备数据采集 |
| EDA | Equipment Data Acquisition | 标准化高频设备数据采集（SEMI E116 族） |
| OCAP | Out-of-Control Action Plan | 失控处置行动计划 |
| YMS | Yield Management System | 良率管理系统 |
| EPT | Equipment Performance Tracking | 设备绩效追踪 |
| RTP | Reporting | 报表系统 |
| WMS | Warehouse Management System | 仓储管理 |
| ERP | Enterprise Resource Planning | 企业资源计划 |
| OPI | Operator Interface | 操作界面/终端 |
| GEM | Generic Equipment Model（SEMI E30） | 设备通信行为标准模型 |
| VM | Virtual Metrology | 虚拟量测（用过程数据预测量测值） |
| OEE | Overall Equipment Effectiveness | 设备综合效率 |
| CP/CPK | Process Capability Index | 过程能力指数 |

---

# 附录二：EDC 与 EDA 的区别

这两个缩写都做"采集"，但粒度、定位、来历完全不同，初学者极易混淆（正文 3.1 节与 4.3 节分别提到，这里集中对比）。

## 一句话区分

**EDC 是 MES 里的一个功能模块，EDA 是一套独立的标准协议 + 采集通道**。EDC 记录"结果"，EDA 直播"过程"。

## 逐维度对比

| 维度 | EDC（Equipment Data Collection） | EDA（Equipment Data Acquisition） |
|---|---|---|
| **它是什么** | MES 内置的一个模块 | SEMI E116/E120/E125/E134 一族标准定义的数据采集接口（通常配套独立的采集平台） |
| **采集粒度** | 批次（Lot/Wafer）级——一个 Run 结束，跟着批次走 | 设备级——持续订阅，毫秒/秒级连续推送 |
| **采集内容** | 量测/检验类"结果数据"：膜厚、CD、缺陷数等工艺特性参数 | 过程"Trace Data"：功率、气压、温度、流量等秒级波形曲线，外加 Summary 汇总 |
| **数据量级** | 小（一条记录/批次/参数） | 大（一台设备一天可达 GB 级） |
| **谁在用** | 数据写进批次履历，供 SPC 画图、YMS 分析、OOC 判定 | 主要供 FDC 做秒级故障侦测、APC 模型、大数据/AI 平台 |
| **来历** | MES 的传统功能，从 80–90 年代就有 | 2000 年代中前期 SEMI 标准化，专为高频采集而生 |

## 一个类比

- **EDC** 像"每次体检后填一张表单，夹进病历本"——数据跟着批次走，记录"这一批测出来是多少"；
- **EDA** 像"24 小时心电监护仪实时直播"——不跟批次绑定，设备只要在跑，曲线就一刻不停地往系统里灌。

## 为什么两个并存，而不是 EDA 取代 EDC

1. **用途不同**：批次履历追溯（这批晶圆当时的量测值是多少）必须以"批次"为锚点，EDC 天然适配；而 EDA 的流式数据要以时间戳对齐加工事件才能还原某个 Run 的过程，追溯成本高。
2. **历史原因**：大量老系统（老 MES、老报表）都建在 EDC 数据之上，替换成本大。
3. **成本不同**：EDA 全量高频采集对存储、网络要求高，通常只对关键设备/参数开；EDC 便宜且够用。

## 放回数据链路里看

实务中可以把加工数据的完整链路理解为：**EDA 秒级直播过程数据 → FDC 实时判异常（坏事当场拦截）→ EDC 把每个 Run 的结果记入批次履历（事后可追溯）→ YMS 把两条链路的数据关联起来做良率分析**。

这也正是 1.3 节数据流图上"EDA 采集"画在数据采集层、而"EDC"只出现在 MES 模块清单里的原因——**EDA 是独立的一层，EDC 是 MES 的内脏**。

