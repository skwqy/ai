# Spring Boot 4.2.0 微服务观测体系方案（指标 · 日志 · 链路）

> **一句话定位**：以 Spring Boot 4.2.0 原生 OTel SDK（`spring-boot-starter-opentelemetry`）为底座，按"**一套 OTLP 协议 + 一条分级管道 + 一个统一查询面**"的目标架构，把微服务指标、日志、链路三大信号从**产生 → 采集 → 存储 → 查看 → 问题定位**整条链路一次讲清楚，并给出可直接落地的配置与分阶段实施路线（含存量路线退役判据）。
>
> 本文档所有关键属性名、自动装配行为、span 树结构均已在配套工程 `D:\code\workspace\hello-observability`（Boot 4.2.0 实测）验证；4.1.x 已核对与 4.2.0 的观测模块类清单与属性面一致，方案同样适用。

---

## 如何读这份文档

| 你是谁 | 读法 |
|---|---|
| **业务开发者**（要给服务埋点） | 直接读 [二、指标](#二指标产生采集存储查看) §2.1、[三、日志](#三日志产生采集存储查看) §3.1、[四、链路](#四链路产生采集存储查看) §4.1，每章"产生"小节就是埋点规范 |
| **平台/运维**（要搭采集与存储） | 读 §2.2、§3.2、§4.2–4.3 和 [七、落地路线](#七落地路线与容量规划)，Collector 配置可整段复制；存量 ES/Filebeat 路线的退役判据在 §7.1 |
| **SRE / 排障**（线上出问题了） | 直接翻 [六、问题定位方法论](#六问题定位方法论从告警到根因) 的场景 playbook 表 |
| **第一次接触可观测性** | 从 [一、总览](#一总览) 顺序读，重点理解 1.2 的设计哲学 |

配套实证工程：`D:\code\workspace\hello-observability`（按"兼容 profile"运行：pull + Filebeat→ES，可作对照）；后端容器栈：`D:\code\workspace\docker-stacks\obs-stack`。

---

# 一、总览

## 1.1 一句话定位

**三个信号统一以 OTLP 进入同一条"节点级 → 网关级"分级管道，在网关完成采样/过滤/治理后落到三个后端，用 Grafana 一个查询面完成"指标发现异常 → 链路定位环节 → 日志/Profile 定位根因"的完整排障动线。**

## 1.2 设计哲学：动手前先记住五句话

1. **一套 OTLP 协议、一条分级管道、一个统一查询面。** 应用侧只对外说一种协议（OTLP），采集侧只有一条分级管道（节点级接收转发、网关级治理），查看侧只有一个入口（Grafana）。任何"每种信号一套采集系统"的搭法都要先回答：为什么不进管道？
2. **一次埋点，三种产物。** Boot 4.2 的 Observation 模型下，一个 `@Observed` 注解同时产出 Timer（进指标后端）和 Span（进链路后端），共享同一个上下文。**禁止**同一方法上同时写 `@Timed` + `@WithSpan` 这类双份注解——那是两套机制靠人工对齐，改一个漏一个。
3. **一份数据，只有一个通道。** 每种信号从应用到后端只允许一条路径。引入 OTel starter 后，指标/日志/链路三通道的推送能力**默认都是开的**（endpoint 缺省为空时不实际发送），**不显式声明就是隐性双通道**（指标既被 pull 又被 push、日志既进文件又进 OTLP），数据重复、口径混乱。
4. **采集与应用解耦。** 应用只负责"把数据按协议发出去"；过滤、采样、脱敏、限流、换后端，全部在 Collector 分级管道里做。换存储后端、调采样策略，业务零改动、镜像零重建。
5. **按价值采样，不按概率赌博。** head 采样在请求入口抛硬币，出错的链路恰恰最容易被扔掉。错误/慢链路 100% 保留（tail sampling 在网关裁决），正常流量低比例抽样，指标全量——**可观测性预算花在"出事的那一刻"**。

## 1.3 目标架构（本文档的基准蓝图）

```
┌────────────────────── 应用层（Spring Boot 4.2.0 微服务 ×N，只产出、不治理）─────────────────────┐
│                                                                                              │
│  指标：Micrometer（@Observed/@Timed/手工 Meter）──→ OTLP push（management.otlp.metrics.export）│
│  链路：OTel SDK（starter 自动装配 OpenTelemetrySdk）──→ OTLP push                              │
│  日志：Logback JSON + MDC（trace_id/span_id）──→ 本地文件（collector 来拉，应用无网络依赖）      │
└──────────────────────────────────────────────────────────────────────────────────────────────┘
              │ OTLP(push ×2)                        │ file（filelog receiver）
              ▼                                      ▼
┌──────────────────── 采集治理层：OpenTelemetry Collector，两级部署（唯一管道）──────────────────┐
│  节点级（每节点/每机）：otlp receiver 接收两路 push + filelog 采集日志文件 → 脱敏、转发、重试    │
│  网关级（≥2 副本）：                                                                          │
│    · traces：tail sampling（错误/慢 100% 保留）+ OTTL 过滤 + spanmetrics 派生 RED             │
│    · logs：OTTL 分级过滤 + 屏蔽噪音路由                                                       │
│    · metrics：batch + 全量透传                                                                │
└──────────────────────────────────────────────────────────────────────────────────────────────┘
        │ prometheusremotewrite            │ OTLP                        │ OTLP / loki exporter
        ▼                                  ▼                             ▼
┌──────────────┐             ┌──────────────────┐            ┌──────────────────┐
│ 指标存储      │             │ 链路存储          │            │ 日志存储          │
│ Prometheus / │             │ Tempo 3 /        │            │ Loki（原生 OTLP  │
│ Mimir        │             │ Jaeger v2        │            │  ingest）        │
└──────┬───────┘             └────────┬─────────┘            └────────┬─────────┘
       └──────────────────────────────┼───────────────────────────────┘
                                      ▼
                       ┌──────────────────────────────┐
                       │ Grafana 统一查询面（唯一入口） │
                       │  指标 → exemplar/spanmetrics │
                       │  trace → trace_id → 日志     │
                       │  SLO 错误预算告警             │
                       └──────────────────────────────┘
```

**存量路线的定位**：应用还在用 Prometheus pull 直抓、Filebeat→Kafka→Logstash→ES 这类"每种信号一套采集系统"的搭法（hello-observability 现状即此），属于**过渡形态**——不阻碍起步，但每保留一条旁路，就多一套口径、一组件运维和一个排障死角。退役判据与迁移顺序见 §7.1 阶段清单。

## 1.4 版本基线（全部实测可解析）

| 组件 | 版本 | 来源与说明 |
|---|---|---|
| Spring Boot | **4.2.0** | parent 写死；依赖走阿里云镜像已验证；4.1.x 已核对观测模块一致，同样适用 |
| JDK | 25 | `java.version=25`，容器基座 `eclipse-temurin:25-jre` |
| micrometer | 1.8.0 | Boot BOM 管理 |
| micrometer-tracing（bridge-otel） | 1.8.0 | Boot BOM 管理；Observation → OTel span 的桥 |
| OpenTelemetry（API/SDK/exporter） | 1.68.0 | **Boot BOM 管理，pom 里不要再引 opentelemetry-bom** |
| spring-boot-starter-opentelemetry | 4.2.0 | 链路能力入口（详见 §4.1） |
| OpenTelemetry Collector (contrib) | 0.167.0 | 镜像源 `ghcr.io/open-telemetry/opentelemetry-collector-releases/...`（Docker Hub 的 otel/* 已停发，老版本被清） |
| Grafana / Tempo 3 / Loki 3 | 最新稳定 | Grafana 统一查询面；Loki 3.0 起原生 OTLP ingest |
| Prometheus | 3.x | 指标存储；3.0 起原生 OTLP ingest（`/api/v1/otlp/v1/metrics`）与 remote write 双通道 |
| logstash-logback-encoder | 8.1 | 日志 JSON 编码 |

## 1.5 关键问题 → 方案映射（全文导览）

| 你要解决的问题 | 答案在哪 |
|---|---|
| 接口耗时怎么自动统计并算出 P99 | §2.1（`http.server.requests` + 直方图桶） |
| 业务方法想"一次埋点"同时出指标和 span | §2.1 / §4.1（`@Observed` 桥接，SDK 方案核心红利） |
| 三信号怎么统一进一条管道、endpoint 怎么配 | §2.2 / §3.2 / §4.1.2（含 Boot 4.2 共享 OTLP 端点） |
| 日志里怎么免费获得 trace_id | §3.1（Boot MDC 自动注入，配 `management.tracing.mdc.*`） |
| trace 不想全量存，但出错必须查得到 | §4.2（tail sampling 策略表） |
| 指标上看一条慢请求，怎么跳到那条 trace | §5.2（exemplar / spanmetrics，分 push 与 pull 两种模式说明） |
| 线上报警了，第一步干什么 | §6.1 排障动线 + §6.2 场景 playbook |
| 存量的 Filebeat/ES 路线要不要退役 | §7.1 阶段清单 + 退役判据 |
| 三种信号各自的坑 | §7.3 速查表（全部实测） |

## 1.6 全文章节地图

```
一、总览                 ← 你在这里：哲学、目标架构、版本基线
二、指标                 产生(埋点规范) → 采集(OTLP push 进管道) → 存储 → 查看
三、日志                 产生(MDC+JSON) → 采集(filelog 进管道) → 存储(Loki) → 查看
四、链路                 产生(OTel SDK) → 采集(两级 Collector + tail sampling) → 存储 → 查看
五、三信号统一           Observation 上下文 · exemplar/spanmetrics · trace_id 贯穿
六、问题定位方法论        排障动线 · 场景 playbook · 告警设计
七、落地路线与容量规划     分阶段清单（含存量退役判据） · 容量粗估 · 踩坑速查
```

---

# 二、指标：产生、采集、存储、查看

## 2.1 产生（应用内埋点规范）

### 2.1.1 基础设施：Boot 给了什么

Boot 4.2 + `spring-boot-starter-actuator` 自动装配好 `MeterRegistry`，框架关键路径**零代码**就有指标：

- `http.server.requests`：所有 HTTP 端点的请求计数与耗时（带 uri/method/outcome/status 标签）
- `hikaricp.*`：连接池；`jdbc.connections.*`；`kafka.*`；`jvm.*`、`system.*`、`process.*`
- 开启虚拟线程（`spring.threads.virtual.enabled=true`）后，线程池相关指标语义变化（不再有传统的 tomcat 线程池高水位问题），排障时注意别拿旧口径硬套

**禁令 1**：不要自己 `new PrometheusMeterRegistry` / `OtlpMeterRegistry` 加东西——端点用的是 Boot 自己的 registry，两个实例会导致数据源 200 但内容为空或重复。

### 2.1.2 注解埋点：三个切面都要自己声明

```java
@Configuration(proxyBeanMethods = false)
public class MetricsAspectConfig {

    @Bean
    public ObservedAspect observedAspect(ObservationRegistry registry) {
        return new ObservedAspect(registry);
    }
    @Bean
    public TimedAspect timedAspect(MeterRegistry registry) {
        return new TimedAspect(registry);
    }
    @Bean
    public CountedAspect countedAspect(MeterRegistry registry) {
        return new CountedAspect(registry);
    }
}
```

这是 Boot 4.2 **最容易静默翻车**的地方，三条规则背下来：

1. `management.observations.annotations.enabled` **默认 false**，`@Observed` 不配切面就不生效；
2. 这个开关同时管 `MetricsAspectsAutoConfiguration`（`@Timed`/`@Counted` 的切面）——把它设 true 后自动装配生效，但**再自己声明同名 bean 会因 `@ConditionalOnMissingBean` 退让**，二者只能选一种方式；
3. 失效的表现是"指标名查不到"，**不是报错**。验收手段：启动后检查指标端点/后端里 `grep <指标名>`。

> Boot 4 还把 `spring-boot-starter-aop` 改名为 `spring-boot-starter-aspectj`，老名不在 BOM 里，写上直接报 version missing——注解切面要跑起来还需要它（或任意 AOP 代理设施）。

### 2.1.3 埋点选型：优先 `@Observed`（一次埋点双产物）

SDK 方案（starter + micrometer-tracing-bridge-otel）下，`@Observed` 产出的 Observation 会桥接成 span：

```java
@Observed(name = "order.place",                       // 指标名 order_place_seconds + span 名 order.place
          contextualName = "place-order",             // span 展示名
          lowCardinalityKeyValues = {"channel", "http"})  // 进指标标签：有限枚举
public OrderResult place(String sku, int qty) { ... }
```

| 需求 | 用什么 |
|---|---|
| 业务步骤同时要指标 + span | **`@Observed`（首选）** |
| 只要指标不要 span（如纯计数） | `@Counted` / 手工 `Counter` |
| 高基数信息只进 trace 不进指标（如 sku） | 编程式 Observation：`highCardinalityKeyValue` |
| 框架路径（HTTP/JDBC/Kafka） | 不埋，Boot 自动配置已覆盖 |

编程式（需要细粒度控制时）：

```java
Observation.createNotStarted("inventory.reserve", observationRegistry)
        .lowCardinalityKeyValue("warehouse", "SH-01")     // 有限枚举 → 进指标标签
        .highCardinalityKeyValue("inventory.sku", sku)    // 无上限 → 只进 span
        .observe(() -> doReserve(sku, qty));
```

**禁令 2**：指标标签只允许低基数值（枚举、状态、endpoint）。sku/orderId/userId 进标签 = 时序爆炸，后端直接 OOM。

### 2.1.4 直方图与 SLO 桶：算 P99 的前提

没有 bucket，只能算平均值——平均值会骗人。推荐配置（实测可用，pull/push 两种采集模式通用）：

```yaml
management:
  metrics:
    tags:                                   # 全局公共标签，所有指标带上
      application: ${spring.application.name}
      env: ${APP_ENV:local}                 # ⚠️ 不要写 instance —— 会被抓取端/target 改写成 exported_instance
    distribution:
      percentiles-histogram:
        "[http.server.requests]": true      # 全桶，供 heat map / 深挖
      slo:
        "[http.server.requests]": 50ms,100ms,200ms,500ms,1s,2s,5s   # SLO 定桶，桶少省时序
        "[order.place]": 100ms,300ms,1s
      minimum-expected-value:
        "[http.server.requests]": 5ms       # 低于 5ms 并进最低桶，抑制小样本抖动
      maximum-expected-value:
        "[http.server.requests]": 10s
```

要点：`@Timed(percentiles=…)` 的即时百分位会被**静默忽略**（同一指标族 histogram 与 quantile 不共存，Micrometer 优先 histogram）——别配了以为生效了。

### 2.1.5 指标命名规范

| 类型 | 规则 | 示例 |
|---|---|---|
| 业务操作 | `领域.动作`，不带高基数名词 | `order.place`、`risk.check` |
| 框架/运行时 | 保持 Boot 默认名，不自造 | `http.server.requests` |
| 自定义 Counter | `业务.事件.结果` | `order.submit.rejected` |

## 2.2 采集：指标也进分级管道（目标架构）

### 2.2.1 目标方案：OTLP push → 网关 → Prometheus/Mimir

```yaml
management:
  otlp:
    metrics:
      export:
        enabled: true                                    # ⚠️ starter 引入后默认就是 true，必须显式声明
        url: http://otel-collector-node:4318/v1/metrics  # 节点级 collector 的 OTLP/HTTP 口
        step: 15s                                        # 推送间隔，对齐原 pull 体验
        histogram-flavor: explicit-bucket-histogram      # 直方图桶透传（P99 依赖）
```

管道侧（网关 collector）：`batch` 攒批 → `prometheusremotewrite` exporter 推 Prometheus/Mimir；Prometheus 3.x 与 Mimir 均支持原生 OTLP ingest，也可 `otlp` exporter 直连后端 `/api/v1/otlp/v1/metrics`。

| 项 | 说明 |
|---|---|
| 时序模型 | OTLP push 的指标与 pull 语义一致（cumulative，`aggregation-temporality` 默认 cumulative），Grafana/PromQL 用法不变 |
| exemplar | **应用指标的 exemplar 直传在 push 模式下不可用**（micrometer OTLP registry 不产出 exemplar）；"指标 → trace 直跳"由网关的 spanmetrics connector 派生指标承载（其派生指标自带 exemplar，见 §5.2） |
| 失败影响 | exporter 失败只打 WARN，内存队列攒批丢弃保护，业务不受影响 |

### 2.2.2 兼容方案：Prometheus pull（过渡形态）

应用暴露 `/actuator/prometheus`，由 Prometheus（或 collector 的 `prometheus` receiver）抓取。**保留判据**：需要**应用自身指标**的 exemplar 直跳 trace（OpenMetrics 模式，见 §5.2）；或存量服务发现/告警生态暂时不想动。保留 pull 时必须 `management.otlp.metrics.export.enabled=false`——**同时开就是双通道**（设计哲学 3）。

```yaml
# 兼容 profile 的差异段（hello-observability 现状即此）
management:
  otlp:
    metrics:
      export:
        enabled: false           # 关死 push
  endpoints:
    web:
      exposure:
        include: health,info,prometheus
```

### 2.2.3 健康探针

`management.endpoint.health.probes.enabled: true` 开出 `/actuator/health/liveness|readiness`，K8s/发布系统探活用它，不要拿指标端点探活。

## 2.3 存储

| 规模 | 方案 | 说明 |
|---|---|---|
| demo / 单机 | Prometheus 单体 | 本地 TSDB，15 天保留 |
| 10~50 服务、长期回溯 | **Mimir**（或 Thanos） | 对象存储长期化、全局查询、水平扩展 |
| 多团队/多集群 | Mimir + 租户 | X-Scope-OrgID 隔离 |

容量粗估：每服务的活跃时序数 = 框架指标（约 1000~2000）+ 自定义指标（直方图桶 × 标签组合）+ spanmetrics 派生。1 万活跃时序/服务是健康线；超了先查高基数标签。

## 2.4 查看

- **看板**：Grafana（统一查询面的指标入口）+ RED 三板斧每个服务一张（Rate、Errors、Duration P99），再加资源页（USE：CPU/内存/连接池/饱和度）。
- **常用 PromQL**（`application` 全局标签在 `management.metrics.tags` 配置）：

```promql
# 错误率（5m 窗口）
sum(rate(http_server_requests_seconds_count{status=~"5..",application="order"}[5m]))
  / sum(rate(http_server_requests_seconds_count{application="order"}[5m]))

# P99 延迟
histogram_quantile(0.99,
  sum by (le, uri) (rate(http_server_requests_seconds_bucket{application="order"}[5m])))

# 最慢的端点 Top5
topk(5, histogram_quantile(0.99, sum by (le, uri) (rate(http_server_requests_seconds_bucket[5m]))))
```

- **指标 → trace 直跳**：push 模式下用 spanmetrics 派生指标上的 exemplar；pull 兼容模式下用应用指标 exemplar（OpenMetrics）。见 §5.2。

### 本章小结

- 埋点首选 `@Observed`（一次埋点双产物）；三个注解切面必须自己声明，失效不报错只"指标消失"。
- 指标采集的目标方案是 **OTLP push 进分级管道**（starter 默认 enabled=true，必须显式声明 url/step）；pull 是兼容方案，保留判据是"应用指标 exemplar 直跳"需求，且绝不能双开。
- 直方图/SLO 桶是 P99 的前提；标签只进低基数；存储按规模 Prometheus → Mimir 递进。

---

# 三、日志：产生、采集、存储、查看

## 3.1 产生（Logback + MDC）

### 3.1.1 trace_id/span_id 从哪来（一行代码都不用写）

SDK 方案下，`micrometer-tracing` 在请求处理时把当前 trace 上下文写入 SLF4J MDC：

```yaml
management:
  tracing:
    mdc:
      trace-id-key: trace_id       # Boot 默认 traceId/spanId（驼峰）；改名要和下游管道全部对齐
      span-id-key: span_id
```

两条纪律：

1. **MDC key 命名一次定死**（推荐下划线 `trace_id`/`span_id`，行业惯例），改名的成本是 logback 排版、采集过滤器、存储字段、看板查询全部要跟着改；
2. Boot 4.2 的 MDC **默认只写 trace_id/span_id**，没有 `trace_flags`（agent 时代有）——下游管道别再等这个字段。

### 3.1.2 JSON 落地：给人看的控制台 + 给机器看的文件

`logback-spring.xml` 关键结构（实测可用，encoder 用 `logstash-logback-encoder` 8.1）：

```xml
<appender name="JSON_FILE" class="ch.qos.logback.core.rolling.RollingFileAppender">
  <file>${LOG_DIR}/application.log</file>
  <rollingPolicy class="ch.qos.logback.core.rolling.SizeAndTimeBasedRollingPolicy">
    <fileNamePattern>${LOG_DIR}/application.%d{yyyy-MM-dd}.%i.log.gz</fileNamePattern>
    <maxFileSize>100MB</maxFileSize>
    <maxHistory>7</maxHistory>
    <totalSizeCap>2GB</totalSizeCap>
  </rollingPolicy>
  <encoder class="net.logstash.logback.encoder.LogstashEncoder">
    <!-- MDC 平铺到 JSON 顶层：trace_id/span_id 就从这里进下游 -->
    <includeMdc>true</includeMdc>
  </encoder>
</appender>
```

**为什么标准方案是"写文件 + collector 来拉"，而不是应用直推 OTLP 日志**：写文件对应用是零网络依赖（collector/后端全挂，应用照常跑、日志不丢，磁盘缓冲天然 at-least-once）；直推把日志可靠性绑到网络与后端可用性上。OTLP 直推仅在无本地磁盘（Serverless）等场景使用。这与"采集与应用解耦"（设计哲学 4）一致。

字段契约（下游管道依赖，写入团队规范）：`@timestamp`、`level`、`logger`、`thread`、`message`、`service`（应用名）、`trace_id`、`span_id`、业务自定义字段（如 `order.sku`）。

## 3.2 采集：进统一管道（filelog receiver）

```yaml
# collector 节点级配置片段
receivers:
  otlp:
    protocols: {grpc: {endpoint: 0.0.0.0:4317}, http: {endpoint: 0.0.0.0:4318}}
  filelog/logs:
    include: [/var/log/app/application.log]
    start_at: end
    operators:
      - type: json_parser          # 解析 JSON 为属性
        timestamp:
          parse_from: attributes.timestamp
          layout_type: strptime
          layout: "%Y-%m-%dT%H:%M:%S"
exporters:
  otlp/loki: {endpoint: loki:3100, tls: {insecure: true}}   # Loki 3 原生 OTLP ingest
service:
  pipelines:
    logs:
      receivers: [filelog/logs]
      exporters: [otlp/loki]
```

分级治理（网关层）：OTTL 过滤健康检查/心跳噪音、按 level 分级路由（ERROR 全量、DEBUG 抽样）、`service`/`env` 属性规范化为 Loki 标签。

**存量过渡路线**（Filebeat → Kafka → Logstash → Elasticsearch）：应用侧完全一致（都是写 JSON 文件），切换只动采集端；Kafka 只在"日志突发量会打爆采集端"时才有必要。**退役判据**（满足其一即可开始迁移）：① 日志用途是排障上下文而非全文检索/合规分析；② 不想再运维 3 个额外组件。需要全文检索与合规留存的服务可保留 ES，但同样建议从 filelog 分流出一条支路，避免并存两套采集 agent。

## 3.3 存储

- **Loki（目标方案）**：按标签（`service`、`env`、`level`）索引，日志体压缩进对象存储（S3/MinIO），成本约为 ES 的 1/10；3.0 起原生 OTLP ingest，与 trace/metric 同一管道。
- ES（过渡/合规场景）：ILM 分层（hot 7d → warm 30d → delete），`trace_id`/`service` 设 keyword（精确匹配），`message` 用 text（分词）。

## 3.4 查看

- **Grafana + Loki（统一查询面的日志入口）**：`{service="order", level="ERROR"} | json | trace_id="xxx"`——**排障标准动线的最后一跳**（§6.1），且与 trace 看板同域，可从 trace 详情直接跳日志。
- Kibana（存量过渡）：`trace_id: "xxx"` 精确匹配，退役后此入口随之消失。
- 告警侧注意：**日志不作为第一告警源**（正则匹配脆弱、误报多），第一告警源是指标/SLO（§6.3）；日志告警只做"已知故障模式"的关键字兜底。

### 本章小结

- trace_id 由 `micrometer-tracing` 自动进 MDC，key 命名一次定死；Boot 4.2 没有 trace_flags 字段。
- 日志统一 JSON 落文件，**采集进统一管道**（filelog receiver → Loki OTLP ingest）；应用无网络依赖，采集端治理（过滤/分级）全在 collector。
- Filebeat→Kafka→Logstash→ES 是过渡形态，按 §3.2 判据退役；日志是排障的最后一跳，不是告警的第一来源。

---

# 四、链路：产生、采集、存储、查看

## 4.1 产生（OTel SDK，Boot 4.2 原生路线）

### 4.1.1 依赖与自动装配：starter 到底给了什么

```xml
<dependency>
    <groupId>org.springframework.boot</groupId>
    <artifactId>spring-boot-starter-opentelemetry</artifactId>
</dependency>
```

这一个 starter 传递引入（版本全部由 Boot BOM 管理，**不要自己引 opentelemetry-bom**）：

| 组件 | 作用 |
|---|---|
| `opentelemetry-api` / `opentelemetry-sdk` | OTel API 与 SDK 实现 |
| `micrometer-tracing-bridge-otel` | Observation → OTel span 桥（`@Observed` 产 span 的机制） |
| `opentelemetry-exporter-otlp` | OTLP 导出（trace + metrics + logs 三通道都有） |

Boot 自动装配的核心 bean（源码位置 `spring-boot-opentelemetry` / `spring-boot-micrometer-tracing-opentelemetry` 模块，4.1.1 与 4.2.0 类清单已核对一致）：

- `OpenTelemetrySdk`：装好 Resource（`service.name` 取 `spring.application.name`）、采样器、OTLP exporter；
- **OTEL_* 环境变量映射**：`EnvironmentPostProcessor` 把标准 `OTEL_EXPORTER_OTLP_ENDPOINT`、`OTEL_SERVICE_NAME` 等映射成 `management.opentelemetry.*` 属性，且以 `addFirst` 注入——**优先级高于 application.yml**（开关：`management.opentelemetry.map-environment-variables`，默认 true）。容器里用标准 OTel 环境变量覆盖配置，yml 只做兜底；
- **三信号共享端点**：`management.opentelemetry.otlp.endpoint` 可一处声明，链路与日志两个通道同时生效（指标走 micrometer 的 `management.otlp.metrics.export.url`，见 §2.2）；
- HTTP server span 自动创建（Tomcat/RestClient 等由 Boot 的集成自动埋点），业务代码零行。

### 4.1.2 application.yml：目标 profile 与兼容 profile

**目标 profile（三信号进分级管道）**：

```yaml
management:
  tracing:
    sampling:
      probability: 0.1            # 网关有 tail sampling 兜底：应用侧只保低值常态抽样，错误/慢由网关 100% 补留
    mdc:
      trace-id-key: trace_id      # 与日志管道对齐（§3.1.1）
      span-id-key: span_id
  opentelemetry:
    otlp:
      endpoint: http://otel-collector-node:4317   # 链路+日志共享端点（一处声明）
    tracing:
      export:
        otlp:
          transport: grpc
          timeout: 5s
  otlp:
    metrics:
      export:
        enabled: true                              # 指标 push（§2.2）
        url: http://otel-collector-node:4318/v1/metrics
        step: 15s
  logging:
    export:
      otlp:
        enabled: false            # 日志不走应用直推：走文件 → collector filelog（§3.1.2）
                                  # ⚠️ starter 引入后默认 true（endpoint 为空时不实际发送）——显式关死是纪律
```

**兼容 profile（pull + ES，hello-observability 现状）**：`management.otlp.metrics.export.enabled=false`、`logging.export.otlp.enabled=false`、暴露 `prometheus` 端点，链路 OTLP endpoint 逐信号声明。两套 profile **每种信号恰好一个通道**——对照检查清单：

| 信号 | 目标 profile | 兼容 profile |
|---|---|---|
| 指标 | `otlp.metrics.export.enabled=true` + url；不暴露 prometheus 端点 | `enabled=false` + 暴露 prometheus 端点 |
| 链路 | OTLP push（共享或独立端点） | OTLP push（同） |
| 日志 | 文件 → filelog（`logging.export.otlp.enabled=false`） | 文件 → Filebeat（同样 false） |

> collector 未启动时，导出失败只打 WARN（BatchSpanProcessor 自带重试与丢弃保护），业务不受影响——"可观测性不绑架业务"的验证点。

### 4.1.3 业务埋点：手工 span 三原则 + `@Observed`

**手工 span 模板**（背下来，每一条都有事故背景）：

```java
Span span = tracer.spanBuilder("inventory.reserve")
        .setAttribute(SKU, sku)
        .setAttribute(QTY, qty)
        .startSpan();
try (Scope ignored = span.makeCurrent()) {      // 原则①：不 makeCurrent 的 span 是孤儿
    ...
    span.addEvent("inventory.reserved", Attributes.of(SKU, sku));
    return quoteService.quote(sku);             // 下游调用/日志自动挂到本 span 下
} catch (RuntimeException e) {
    span.recordException(e);                    // 原则②：异常要进 span 事件
    span.setStatus(StatusCode.ERROR, "OUT_OF_STOCK");
    throw e;
} finally {
    span.end();                                 // 原则③：忘记 end = 内存泄漏 + 链路不完整
}
```

**跨线程**（虚拟线程/线程池/`@Async`）：上下文不自动跟随线程，必须显式包装——

```java
Context taskContext = Context.current().wrap(() -> quoteService.quote(sku));
executor.submit(taskContext);     // 虚拟线程 executor 一样适用
```

实测验证：fanout 接口并发 3 个虚拟线程询价，3 个 `quote.calc` span 全部挂回同一 trace。

**span 名规范**：`领域.动作`（`risk.check`）；禁止订单号/用户名等高基数命名。**建立时机经验法则**：跨进程调用、跨组件边界、有明确耗时的业务步骤才值得一个 span。

### 4.1.4 为什么不用 javaagent（方案决策记录）

| 维度 | javaagent（旧） | SDK + starter（现方案） |
|---|---|---|
| 指标与链路同源 | 否，两套注解靠人工对齐 | **是**，一次 `@Observed` 双产物 |
| 高基数标签 | 只能进 span 或只能进 meter | `highCardinalityKeyValue` 天然分流 |
| 配置管理 | `OTEL_*` 环境变量，容器外黑盒 | application.yml 随代码评审 + 环境变量覆盖 |
| 框架覆盖 | 100+ 库全自动 | Boot 集成路径自动，三方客户端手工补（或 eBPF） |
| 升级风险 | 换 jar 行为不可见 | 换依赖编译期可见 |

遗留系统、大量三方客户端、跨语言栈仍可保留 agent 路线；**但同一方法上不允许混用两套埋点**。`@WithSpan`/`@SpanAttribute` 是 agent 专属注解，纯 SDK 路径**静默失效**，迁移时必须全部清除。

## 4.2 采集（两级 Collector + tail sampling）

### 4.2.1 部署拓扑

- **节点级（agent collector）**：每节点/每机一个，只做接收（otlp + filelog）、脱敏、重试、转发——应用抖动不影响，collector 挂了应用也不挂（内存队列 + 批量丢弃）。
- **网关级（gateway collector）**：集中部署（≥2 副本），做**tail sampling、OTTL 过滤、限流、攒批、换后端**。

collector 镜像：`ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.167.0`（Docker Hub 的 `otel/*` 已停发；batch processor 新版有 deprecation 提示，功能仍可用）。

### 4.2.2 网关级配置：三条 pipeline 一份文件（可直接复制）

```yaml
processors:
  tail_sampling:
    decision_wait: 15s          # 覆盖系统最长跨服务调用链 + 余量（10~30s 区间）
    num_traces: 50000           # 在途 trace 上限，按网关内存核算
    policies:
      - name: errors-policy     # 错误链路 100% 保留
        type: status_code
        status_code: {status_codes: [ERROR]}
      - name: slow-policy       # 慢链路 100% 保留
        type: latency
        latency: {threshold_ms: 1000}
      - name: probabilistic-policy   # 正常流量抽 10%
        type: probabilistic
        probabilistic: {sampling_percentage: 10}
  filter/health:
    traces:
      span: ['attributes["http.route"] == "/actuator/health"']
  memory_limiter:
    check_interval: 1s
    limit_percentage: 75
connectors:
  spanmetrics:                  # trace → RED 派生指标（自带 exemplar）
    histogram: {explicit: {buckets: [10ms, 50ms, 100ms, 200ms, 500ms, 1s, 2s, 5s]}}
    dimensions: [{name: http.route}, {name: service}]
exporters:
  otlp/tempo: {endpoint: tempo:4317, tls: {insecure: true}}
  otlp/loki: {endpoint: loki:3100, tls: {insecure: true}}
  prometheusremotewrite:
    endpoint: http://mimir/api/v1/push
service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [memory_limiter, filter/health, tail_sampling, batch]
      exporters: [otlp/tempo, spanmetrics]
    logs:
      receivers: [otlp]         # 节点级已把 filelog 转发过来
      processors: [memory_limiter, batch]
      exporters: [otlp/loki]
    metrics:
      receivers: [otlp, spanmetrics]
      processors: [memory_limiter, batch]
      exporters: [prometheusremotewrite]
```

要点：**三条 pipeline 同一网关、同一份治理配置**；采样的 trace 不能算全量统计，统计必须靠 spanmetrics 派生指标（其派生指标自带 exemplar，供 Grafana 直跳 trace）。

## 4.3 存储

| 方案 | 说明 | 适合 |
|---|---|---|
| **Tempo 3** | Grafana 体系，对象存储（S3）成本低，TraceQL 强，与 Loki/Mimir/Prometheus 关联最好 | 推荐默认选项 |
| **Jaeger v2** | 已重构为构建在 Collector 之上；2.x 起存储支持 ClickHouse | 保留 Jaeger 投资的团队 |
| **SigNoz / OpenObserve** | ClickHouse 一体机（trace+log+metric 一套） | 想最少组件、SQL 式查询 |

采样对存储的影响：tail sampling 后写入量 ≈ 错误/慢链路全量 + 正常流量 10%，比全量便宜一个数量级；**全量 trace 的需求由 spanmetrics 派生指标满足，不靠多存 trace**。

## 4.4 查看

- Grafana TraceQL（或 Jaeger UI）：Service → Find Traces；错误筛选 `status=error`；耗时筛选 `duration>1s`。
- 实测 span 树（hello-observability，`POST /api/orders`）：

```
http post /api/orders        SERVER   ← Boot 自动创建（根）
└── place-order              INTERNAL ← @Observed（一次埋点，Timer+Span 双产物）
    ├── risk.check           INTERNAL ← 手工 Tracer
    └── inventory.reserve    INTERNAL ← 手工 Tracer，带属性 + 事件
        └── quote.calc       INTERNAL ← 手工 Tracer
```

- 验证技巧：collector 侧临时加 `debug` exporter 看 span 流；应用侧想本地看结构可临时换 logging exporter。

### 本章小结

- starter 一站解决 SDK + 桥 + exporter；`OTEL_*` 环境变量优先于 yml（映射开关默认开）。
- 配置分两套 profile：目标（三信号进管道）与兼容（pull + ES）——**每种信号恰好一个通道**，用 §4.1.2 对照表自查。
- 手工 span 三原则（makeCurrent / recordException / end）+ 跨线程 `Context.wrap`；`@WithSpan` 在 SDK 路径失效必须清除。
- 采样决策后移到网关 tail sampling：错误/慢 100%，正常抽样；统计需求用 spanmetrics 派生指标满足。

---

# 五、三信号的统一上下文与关联

## 5.1 Observation：同一个上下文的三种产物

Boot 4.2 的机制链：`@Observed`/HTTP 请求 → `Observation` → (a) Micrometer 产出 Timer/Counter → 指标后端；(b) `micrometer-tracing-bridge-otel` 产出 span → OTLP；(c) tracing 上下文进 MDC → 日志。**三者从同一个上下文出发**，这就是"一次埋点、天然对齐"的架构基础，也是相对 javaagent 方案的本质优势。

## 5.2 指标 → trace 直跳：两种模式的 exemplar

| 模式 | 应用自身指标 | spanmetrics 派生指标 |
|---|---|---|
| **push（目标架构）** | 不携带 exemplar（micrometer OTLP registry 不产出） | **携带 exemplar**：Grafana 直方图数据点直接点跳 trace |
| **pull（兼容）** | 携带 exemplar（OpenMetrics 格式 + 自备 `SpanContext` bean，Boot 4.2 无内置实现，参考 hello-observability `PrometheusExemplarConfig`；抓取端需协商 `Accept: application/openmetrics-text`） | 同上 |

无论哪种模式，"RED 看板 → 点跳 trace"的动线都成立：push 模式看 spanmetrics 的 `traces_span_metrics_calls_total` / `duration` 直方图，pull 模式看 `http_server_requests` 直方图。

## 5.3 排障动线：三跳定位

```
Grafana 告警 / SLO 燃烧
   │ ① 指标面：RED 定位到"哪个服务、哪个端点、错误还是慢"
   ▼
http_server_requests / spanmetrics P99 突增（route=/api/orders）
   │ ② 链路面：直方图数据点上的 exemplar → 点跳该 trace；无 exemplar 时按时间窗 + duration>1s 筛
   ▼
trace 树：quote.calc 占 90% 耗时 / risk.check status=ERROR
   │ ③ 日志面：复制 trace_id → Grafana Loki 精确检索（与 trace 同域可直跳）
   ▼
同 trace 全部日志上下文 → 根因（连接池耗尽 / 下游超时 / 数据量异常）
```

每一跳都有明确入口与出口，团队排障 SOP 按这三跳写死，平均定位时间（MTTR）从"到处翻"降到"三步走"。

### 本章小结

- 统一上下文是整套体系的地基：Observation 一次产出三样东西，谁都不用手工对齐。
- 指标→trace 直跳在两种采集模式下都成立（push 靠 spanmetrics、pull 靠应用 exemplar）；trace_id 打通 trace→日志。
- 排障 SOP = 三跳动线：指标定范围 → 链路定环节 → 日志定根因。

---

# 六、问题定位方法论：从告警到根因

## 6.1 总动线

1. **告警触发**（SLO 错误预算燃烧率，见 6.3）——此时只知道"服务 SLO 在烧"。
2. **一跳（指标）**：打开该服务 RED 看板 → 确定 Rate（流量变化？发布？）、Errors（哪类 status）、Duration（P99 还是 P50 突增、全局还是单 route）。
3. **二跳（链路）**：按时间窗筛 trace（error / duration），span 树直接给出"慢在哪一环、错在哪一环"（下游超时、SQL 慢、MQ 积压一眼可见）。
4. **三跳（日志/Profile）**：trace_id 检索日志上下文；资源类问题（CPU 突刺/内存）补 continuous profiling（Pyroscope，OTel profiles 信号标准化进行中）。
5. **复盘**：把"这次为什么慢"沉淀为新指标或新告警规则——观测体系随事故生长。

## 6.2 场景 playbook

| 现象 | 第一动作 | 定位路径 |
|---|---|---|
| 接口整体变慢，P99 突增 | RED 看板看是否单 route | exemplar/时间窗筛慢 trace → span 树看耗时在哪个下游 → trace_id 查日志 |
| 错误率升高（5xx） | 按 status/outcome 分组看 | tail sampling 已保留全部错误 trace → 直接看 error span + exception 事件 → 日志上下文 |
| 周期性抖动（如每 5 分钟） | 对齐定时任务时间表 | trace 按时间筛 → 看 GC/连接池指标同窗是否同步抖 |
| CPU 突刺但接口不慢 | USE 资源页 | profiling 火焰图对比前后；trace 确认延迟未受影响（与业务解耦的噪音） |
| 消息消费积压 | Kafka consumer lag 指标 | 链路里看消费 span 的批耗时 → 日志看批内失败 |
| Jaeger 里查不到某操作的 trace | 先查采样率配置（Boot 默认 0.1！） | §4.1.2；再查 head 采样是否把它扔了（tail sampling 策略补 latency/error 政策） |
| 指标名在后端缺失 | **不报错，是静默失效** | §2.1.2 切面三规则：开关、bean、同名退让；push 模式再查 url/step |
| 日志有 trace_id 但 trace 查不到 | 对照两端采样一致性 | tail sampling 网关决策 vs 日志全量——日志比 trace 多是正常现象（错误 trace 必留除外） |
| span 树断裂/孤儿 span | 跨线程没包上下文 | `Context.wrap`（§4.1.3）；`@Async`/线程池/虚拟线程逐一排查 |
| 时序数量暴涨、存储内存告警 | 查高基数标签 | `topk` 时序计数；排查新加的标签（sku/orderId 类）与 spanmetrics dimensions |
| 指标/日志/trace 三处时间对不上 | 查采集端时钟与时区 | filelog 时间戳解析布局；collector/后端统一 UTC |

## 6.3 告警设计：少而准

| 层 | 告警什么 | 例子 |
|---|---|---|
| **SLO（第一优先）** | 错误预算燃烧率 | 5xx 比例 >0.1% 且 5m/1h 双窗口超速 → page |
| 延迟 | P99 超 SLO 目标 | `histogram_quantile(0.99, …) > 500ms` 持续 10m |
| 饱和度 | 连接池/队列/磁盘 | hikari 活跃连接 ≥90%；磁盘 >85% |
| 元健康 | **采集管道本身** | `up`（pull 模式）、collector 导出失败计数、日志采集心跳、网关丢弃计数 |
| **禁告** | 日志关键字告警作为第一来源；CPU <80% 预警类噪音 | —— |

SLO 声明可用 OpenSLO 标准 + sloth 生成 rules；燃烧率告警显著减少"看一眼不用管"的噪音告警。**统一管道带来一个额外收益：元健康只需监控 collector 一层**（存量多组件时代要分别盯 Filebeat/Kafka/Logstash/ES 四个的心跳）。

### 本章小结

- 定位方法论 = 三跳动线 + 场景 playbook；每一次事故复盘都把新问题变成新指标/新告警。
- 告警第一来源是 SLO 燃烧率与饱和度，日志关键字只做兜底；采集管道自身健康纳入监控。
- 最常见的"链路查不到"三兄弟：采样率默认 0.1、head 采样扔掉错误链路、跨线程上下文丢失。

---

# 七、落地路线与容量规划

## 7.1 分阶段实施清单（含存量退役判据）

**阶段一：最小可用（1~2 天/服务，单服务即可开始）**

1. pom：`spring-boot-starter-opentelemetry` + `spring-boot-starter-actuator` + `logstash-logback-encoder`（parent 4.2.0）
2. application.yml：按 §4.1.2 **目标 profile** 起步（三信号进管道）；若无 collector 先行，可暂用兼容 profile（pull + 关 OTLP push），但三通道开关必须显式声明
3. 埋点：业务关键方法 `@Observed`；切面 bean 按 §2.1.2 声明
4. 后端：collector（节点级）+ Tempo/Jaeger + Prometheus/Mimir + Loki + Grafana
5. 验收：curl 一个接口 → 链路后端有完整 span 树、Grafana 有 RED、日志进 Loki 且带 trace_id

**阶段二：采集治理成型（进入多服务时）**

1. Collector 两级部署：网关接 tail sampling（错误/慢 100%，正常 10%）+ memory_limiter + OTTL 过滤
2. spanmetrics connector 派生 RED + exemplar
3. 日志 filelog 接入统一管道 → Loki；**存量 Filebeat→Kafka→Logstash→ES 按退役判据下线**（判据：① 排障用途为主 ② 不再需要 ES 全文检索/合规留存；保留 ES 的服务只保留一条采集支路，不并存两套 agent）
4. Grafana 看板模板化（每服务一键克隆 RED + 资源页 + trace/log 联动）

**阶段三：统一与深化（服务稳定运行后）**

1. SLO 定义（OpenSLO）+ 燃烧率告警替换裸阈值告警
2. continuous profiling（Pyroscope）接入核心服务
3. 存储长期化：Mimir（指标）、对象存储（trace/log）
4. 存量/三方组件补 eBPF 零插桩（Beyla 类），与 SDK 共存但信号去重
5. 采集端配置收敛到 OpAMP/配置仓库，管道变更走评审

## 7.2 容量与成本粗估（供立项参考）

| 项 | 估算口径 |
|---|---|
| 指标 | 每服务 ~2000 活跃时序（+spanmetrics 派生）；30 服务 ≈ 10 万时序内，Prometheus 单机可扛，Mimir 按 2 副本起 |
| trace | tail sampling 后 ≈ 错误全量 + 正常 10%；日均 1 亿请求的系统中量级约为全量的 1/5~1/10 |
| 日志 | 全量 JSON（Loki 压缩后约为原始 1/10，对象存储）；ES 路线按索引量预估，控制 hot 保留期 |
| Collector 网关 | tail sampling 内存 ≈ num_traces × 平均 span 大小 × decision_wait 内并发；50k trace 配 2~4GB |

## 7.3 踩坑速查表（全部 hello-observability 实测）

| # | 坑 | 症状 | 解法 |
|---|---|---|---|
| 1 | Boot 采样率默认 0.1 | 90% trace 消失、无报错 | `management.tracing.sampling.probability` 显式设置 |
| 2 | starter 三通道推送默认 enabled | 指标/日志隐性双通道（endpoint 为空时不发，一填就开） | 三通道开关全部显式声明（§4.1.2 对照表） |
| 3 | 注解切面不自动装配/开关共管 | `@Observed` 或 `@Timed` 静默失效 | §2.1.2 三规则；验收用 grep 指标端点 |
| 4 | `@WithSpan` 是 agent 专属 | SDK 路径静默失效 | 迁移时全部删除，改手工 span / `@Observed` |
| 5 | MDC key 默认驼峰 | 下游管道字段对不上 | `management.tracing.mdc.trace-id-key` 一次定死 |
| 6 | Boot 4.2 MDC 无 trace_flags | 下游等字段等不到 | 管道契约去掉该字段 |
| 7 | `OTEL_*` 环境变量优先于 yml | yml 改了"不生效" | 这是特性：环境覆盖配置（`map-environment-variables` 可关）；排查先看容器 env |
| 8 | 自己 new PrometheusMeterRegistry / OpenTelemetrySdk | 端点 200 但内容空 / 双 SDK 分裂链路 | 一律注入 Boot 的 bean |
| 9 | 手工 span 没 makeCurrent/end | 孤儿 span、内存泄漏 | 三原则模板（§4.1.3） |
| 10 | 跨线程上下文丢失 | fanout 后半段 span 断链 | `Context.wrap` |
| 11 | metrics.tags 写 instance | 变成 exported_instance 混乱 | instance 留给抓取端/target |
| 12 | `@Timed(percentiles=…)` 静默忽略 | 配了没效果 | 用 histogram/slo bucket |
| 13 | collector 镜像 Docker Hub 停发 | 拉不到 otel/* 老版本 | 改 ghcr.io 官方 releases 源 |
| 14 | pull 模式 exemplar 不输出 | Grafana 跳不了 trace | ①OpenMetrics Accept 协商 ②自备 SpanContext bean；push 模式靠 spanmetrics |
| 15 | Boot 4 starter-aop 改名 | version missing | `spring-boot-starter-aspectj` |
| 16 | 找 `logging.export.otlp.enabled` 找不到 | 以为属性不存在 | 它在 `spring-boot-opentelemetry` 模块的 metadata，不在 actuator-autoconfigure |

---

## 附：一页决策卡

- **总纲**：一套 OTLP 协议、一条分级管道（节点级→网关级）、一个统一查询面（Grafana）——任何旁路都要回答"为什么不进管道"。
- **埋点**：业务方法 `@Observed` 优先；标签只进低基数；切面三 bean 必须自己声明。
- **配置**：两套 profile 二选一（目标=三信号进管道 / 兼容=pull+ES），每种信号恰好一个通道，三通道开关全部显式声明。
- **采集**：tail sampling = 错误慢全留 + 正常抽样；统计靠 spanmetrics 派生；日志 filelog 进管道，存量 ES 按判据退役。
- **排障**：三跳动线（指标定范围 → 链路定环节 → 日志定根因）；告警以 SLO 燃烧率为第一来源，采集管道自身健康纳入监控。
- **底线**：可观测性不绑架业务——后端全挂，应用照常跑，只多 WARN。
