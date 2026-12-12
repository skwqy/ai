# Spring Boot 4.2.0 微服务观测体系方案（指标 · 日志 · 链路）

> **一句话定位**：以 Spring Boot 4.2.0 原生 OTel SDK（`spring-boot-starter-opentelemetry`）为底座，把微服务的指标、日志、链路三大信号从**产生 → 采集 → 存储 → 查看 → 问题定位**整条链路一次讲清楚，并给出可直接落地的配置与分阶段实施路线。
>
> 本文档所有关键属性名、自动装配行为、span 树结构均已在配套工程 `D:\code\workspace\hello-observability`（Boot 4.2.0 实测）验证，不是从文档抄来的"应该可以"。

---

## 如何读这份文档

| 你是谁 | 读法 |
|---|---|
| **业务开发者**（要给服务埋点） | 直接读 [二、指标](#二指标产生采集存储查看) §2.1、[三、日志](#三日志产生采集存储查看) §3.1、[四、链路](#四链路产生采集存储查看) §4.1，每章"产生"小节就是埋点规范 |
| **平台/运维**（要搭采集与存储） | 读 §2.2–2.3、§3.2–3.3、§4.2–4.3 和 [七、落地路线](#七落地路线与容量规划)，Collector 配置可整段复制 |
| **SRE / 排障**（线上出问题了） | 直接翻 [六、问题定位方法论](#六问题定位方法论从告警到根因) 的场景 playbook 表 |
| **第一次接触可观测性** | 从 [一、总览](#一总览) 顺序读，重点理解 1.2 的四条设计哲学 |

配套实证工程：`D:\code\workspace\hello-observability`（指标/链路/日志三件套完整可跑，含踩坑实录 README）；后端容器栈：`D:\code\workspace\docker-stacks\obs-stack`（collector + Jaeger + Kafka + Logstash + ES + Kibana）。

---

# 一、总览

## 1.1 一句话定位

**用一套 Observation 上下文同时产出指标与链路，用一条 OTLP 管道统一采集与治理，用一个查询面完成"指标发现异常 → 链路定位环节 → 日志/Profile 定位根因"的完整排障动线。**

## 1.2 设计哲学：动手前先记住四句话

1. **一次埋点，三种产物。** Boot 4.2 的 Observation 模型下，一个 `@Observed` 注解同时产出 Timer（进 Prometheus）和 Span（进 Jaeger），共享同一个上下文。**禁止**同一方法上同时写 `@Timed` + `@WithSpan` 这类双份注解——那是两套机制靠人工对齐，改一个漏一个。
2. **一份数据，只有一个通道。** 每种信号从应用到后端只允许一条路径。引入 OTel starter 后它自带指标/日志的 OTLP 推送能力，**不显式关掉就是隐性双通道**（指标既被 pull 又被 push，日志既进文件又进 OTLP），数据重复、口径混乱。
3. **采集与应用解耦。** 应用只负责"把数据按 OTLP/文本发出去"；过滤、采样、脱敏、限流、改后端，全部在 Collector 做。换存储后端、调采样策略，业务零改动、镜像零重建。
4. **按价值采样，不按概率赌博。** head 采样在请求入口抛硬币，出错的链路恰恰最容易被扔掉。错误/慢链路 100% 保留（tail sampling 在 Collector 侧裁决），正常流量低比例抽样，指标全量——**可观测性预算花在"出事的那一刻"**。

## 1.3 全景架构

```
┌────────────────────────────── 应用层（Spring Boot 4.2.0 微服务 ×N）─────────────────────────────┐
│                                                                                                │
│  指标：Micrometer（@Observed/@Timed/手工 Meter）──→ /actuator/prometheus（pull 源）              │
│  链路：OTel SDK（starter 自动装配 OpenTelemetrySdk）──→ OTLP gRPC 4317（push）                   │
│  日志：Logback JSON + MDC（trace_id/span_id）──→ 文件 ──→ 采集器                                 │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
                     │ pull(15s)                    │ push(OTLP)                    │ file/OTLP
                     ▼                              ▼                               ▼
┌────────────────────────────── 采集治理层（OpenTelemetry Collector，两级部署）──────────────────┐
│  节点级（agent）：接收 OTLP、重试、脱敏、转发                                                    │
│  网关级（gateway）：tail sampling（错误/慢 100% 保留）· OTTL 过滤 · 限流攒批 · 换后端           │
│  spanmetrics connector：从 trace 派生 RED 指标（弥补采样的统计盲区）                             │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
        │ Prometheus                 │ OTLP                          │ Loki API / OTLP
        ▼                            ▼                               ▼
┌──────────────┐          ┌──────────────────┐            ┌──────────────────┐
│ 指标存储      │          │ 链路存储          │            │ 日志存储          │
│ Prometheus / │          │ Tempo 3 /        │            │ Loki /           │
│ Mimir        │          │ Jaeger v2        │            │ Elasticsearch    │
└──────┬───────┘          └────────┬─────────┘            └────────┬─────────┘
       └───────────────────────────┼───────────────────────────────┘
                                   ▼
                    ┌──────────────────────────────┐
                    │ Grafana 统一查询面            │
                    │  指标 → exemplar → trace      │
                    │  trace → trace_id → 日志      │
                    │  SLO 错误预算告警             │
                    └──────────────────────────────┘
```

> **两条日志路线并存**：小规模（<10 服务）日志走 OTLP/filelog 进 Collector → Loki（省 3 个组件）；日志量巨大或需要复杂加工时走 文件 → Filebeat → Kafka → Logstash → ES（现有 obs-stack 即此路线）。本文 §3.2 给出选型判据。

## 1.4 版本基线（全部实测可解析）

| 组件 | 版本 | 来源与说明 |
|---|---|---|
| Spring Boot | **4.2.0** | parent 写死；依赖走阿里云镜像已验证 |
| JDK | 25 | `java.version=25`，容器基座 `eclipse-temurin:25-jre` |
| micrometer | 1.8.0 | Boot BOM 管理 |
| micrometer-tracing（bridge-otel） | 1.8.0 | Boot BOM 管理；Observation → OTel span 的桥 |
| OpenTelemetry（API/SDK/exporter） | 1.68.0 | **Boot BOM 管理，pom 里不要再引 opentelemetry-bom** |
| spring-boot-starter-opentelemetry | 4.2.0 | 链路能力入口（详见 §4.1） |
| OpenTelemetry Collector (contrib) | 0.167.0 | 镜像源 `ghcr.io/open-telemetry/opentelemetry-collector-releases/...`（Docker Hub 的 otel/* 已停发，老版本被清） |
| Jaeger | 2.x（OTel 架构） | demo 验证用；生产建议 Tempo 3 或 Jaeger v2 + ClickHouse |
| Prometheus | 3.x | pull 指标；3.0 起 OTel 原生集成更好 |
| logstash-logback-encoder | 8.1 | 日志 JSON 编码 |

## 1.5 关键问题 → 方案映射（全文导览）

| 你要解决的问题 | 答案在哪 |
|---|---|
| 接口耗时怎么自动统计并算出 P99 | §2.1（`http.server.requests` + 直方图桶） |
| 业务方法想"一次埋点"同时出指标和 span | §2.1 / §4.1（`@Observed` 桥接，SDK 方案核心红利） |
| 日志里怎么免费获得 trace_id | §3.1（Boot MDC 自动注入，配 `management.tracing.mdc.*`） |
| trace 不想全量存，但出错必须查得到 | §4.2（tail sampling 策略表） |
| 指标上看一条慢请求，怎么跳到那条 trace | §5.2（exemplar，含 Accept 头坑） |
| 三种信号在三个系统里来回跳，太乱 | §5.3 / §7.1 阶段三（统一到 Grafana） |
| 线上报警了，第一步干什么 | §6.1 排障动线 + §6.2 场景 playbook |
| 指标/链路/日志各自的坑 | §7.3 速查表（全部实测） |

## 1.6 全文章节地图

```
一、总览                 ← 你在这里：哲学、架构、版本基线
二、指标                 产生(埋点规范) → 采集(pull) → 存储(Prometheus/Mimir) → 查看(Grafana/PromQL)
三、日志                 产生(MDC+JSON) → 采集(Filebeat 或 OTLP→Loki) → 存储 → 查看
四、链路                 产生(OTel SDK) → 采集(两级 Collector + tail sampling) → 存储 → 查看
五、三信号统一           Observation 上下文 · exemplar · trace_id 贯穿
六、问题定位方法论        排障动线 · 场景 playbook · 告警设计
七、落地路线与容量规划     分阶段清单 · 容量粗估 · 踩坑速查
```

---

# 二、指标：产生、采集、存储、查看

## 2.1 产生（应用内埋点规范）

### 2.1.1 基础设施：Boot 给了什么

Boot 4.2 + `spring-boot-starter-actuator` 自动装配好 `MeterRegistry`（Prometheus 场景下实际是 prometheus registry 桥接），框架关键路径**零代码**就有指标：

- `http.server.requests`：所有 HTTP 端点的请求计数与耗时（带 uri/method/outcome/status 标签）
- `hikaricp.*`：连接池；`jdbc.connections.*`；`kafka.*`；`jvm.*`、`system.*`、`process.*`
- 开启虚拟线程（`spring.threads.virtual.enabled=true`）后，线程池相关指标语义变化（不再有传统的 tomcat 线程池高水位问题），排障时注意别拿旧口径硬套

**禁令 1**：不要自己 `new PrometheusMeterRegistry` 加东西——端点用的是 Boot 自己的 registry，两个实例会导致 `/actuator/prometheus` 返回 200 但内容为空。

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
3. 失效的表现是"指标名查不到"，**不是报错**。验收手段：启动后 `curl /actuator/prometheus | grep <指标名>`。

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

**禁令 2**：指标标签只允许低基数值（枚举、状态、endpoint）。sku/orderId/userId 进标签 = 时序爆炸，Prometheus 直接 OOM。

### 2.1.4 直方图与 SLO 桶：算 P99 的前提

没有 bucket，Prometheus 只能算平均值——平均值会骗人。推荐配置（实测可用）：

```yaml
management:
  metrics:
    tags:                                   # 全局公共标签，所有指标带上
      application: ${spring.application.name}
      env: ${APP_ENV:local}                 # ⚠️ 不要写 instance —— 抓取时会被 target 覆盖成 exported_instance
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

要点：`percentiles-histogram`（全桶）与 `slo`（定桶）**同指标二选一或共存均可，但 `@Timed(percentiles=…)` 的即时百分位会被静默忽略**（同一指标族 histogram 与 quantile 不共存，Micrometer 优先 histogram）——别配了以为生效了。

### 2.1.5 指标命名规范

| 类型 | 规则 | 示例 |
|---|---|---|
| 业务操作 | `领域.动作`，不带走高基数的名词 | `order.place`、`risk.check` |
| 框架/运行时 | 保持 Boot 默认名，不自造 | `http.server.requests` |
| 自定义 Counter | `业务.事件.结果` | `order.submit.rejected` |

## 2.2 采集（pull 为主）

- 端点暴露：`management.endpoints.web.exposure.include: health,info,prometheus`（生产最小集；`metrics` 留给人工排查指标名）。
- Prometheus 抓取：微服务场景用**服务发现**（K8s：Pod annotation `prometheus.io/scrape: true`；compose/虚机：file_sd 列表），抓取间隔 15s。
- 健康探针：`management.endpoint.health.probes.enabled: true` 开出 `/actuator/health/liveness|readiness`，K8s/发布系统探活用它，不要拿指标端点探活。
- **备选路线 OTLP push**：starter 自带 `management.otlp.metrics.export`（step、endpoint 可配）。原则：同一个指标**要么 pull 要么 push，二选一**（设计哲学 2）。push 的合理场景是无常驻抓取器的 Serverless/边缘节点。

## 2.3 存储

| 规模 | 方案 | 说明 |
|---|---|---|
| demo / 单机 | Prometheus 单体 | 本地 TSDB，15 天保留 |
| 10~50 服务、长期回溯 | **Mimir**（或 Thanos） | 对象存储长期化、全局查询、水平扩展 |
| 多团队/多集群 | Mimir + 租户 | X-Scope-OrgID 隔离 |

容量粗估：每服务的活跃时序数 = 框架指标（约 1000~2000）+ 自定义指标（直方图桶 × 标签组合，注意控制）+ collector 派生的 spanmetrics。1 万活跃时序/服务是健康线；超了先查高基数标签。

## 2.4 查看

- **看板**：Grafana + RED 三板斧每个服务一张（Rate、Errors、Duration P99），再加资源页（USE：CPU/内存/连接池/饱和度）。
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

- **exemplar 直跳 trace**：Prometheus 端点在 OpenMetrics 协议下输出 exemplar（`trace_id` 注释行），Grafana 查询面板可直接点跳——前提见 §5.2。

### 本章小结

- 框架指标零代码，业务埋点首选 `@Observed`（一次埋点双产物）；三个注解切面必须自己声明，失效不报错只"指标消失"。
- 直方图/SLO 桶是 P99 的前提；标签只进低基数；`instance` 标签留给抓取器。
- 采集 pull 为主、服务发现自动纳管新服务；存储按规模 Prometheus → Mimir 递进。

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

字段契约（下游管道依赖，写入团队规范）：`@timestamp`、`level`、`logger`、`thread`、`message`、`service`（应用名）、`trace_id`、`span_id`、业务自定义字段（如 `order.sku`）。

## 3.2 采集：两条路线怎么选

| | 路线 A：OTLP/filelog → Collector → **Loki** | 路线 B：文件 → Filebeat → Kafka → Logstash → **ES** |
|---|---|---|
| 组件数 | 1（Collector 顺便收 trace） | 4 |
| 关联性 | 与 trace 同源同标签，Grafana 里 trace 一键跳日志 | 靠 trace_id 字段检索跳转 |
| 全文检索/复杂聚合 | 弱（Loki 只索引标签） | **强**（ES 全文 + 聚合） |
| 成本（存储+运维） | **低一个数量级**（对象存储，按标签索引） | 高（索引是存储大头，ES 集群运维重） |
| 适合 | <10 服务、日志主要是"排障上下文" | 10+ 服务、日志要做业务分析/审计/留存合规 |

**推荐**：微服务起步用路线 A，日志定位为"trace 的注脚"；确有全文检索与合规留存需求再上路线 B，且 Kafka 只在"日志突发量会打爆采集端"时才有必要。应用侧两条路线**完全一致**（都是写 JSON 文件），切换只动采集端。

## 3.3 存储

- Loki：按标签（`service`、`env`、`level`）索引，日志体压缩存储；保留期 S3/MinIO 对象存储，`table_manager` 或 compactor 管过期。
- ES：ILM 分层（hot 7d → warm 30d → delete），模板里把 `trace_id`/`service` 设 keyword（精确匹配），`message` 用 text（分词）。

## 3.4 查看

- Grafana + Loki：`{service="order", level="ERROR"} | json | trace_id="xxx"`——**排障标准动线的最后一跳**（§6.1）。
- Kibana + ES：`trace_id: "xxx"` 精确匹配，Time línea 看同 trace 前后日志。
- 告警侧注意：**日志不作为第一告警源**（正则匹配脆弱、误报多），第一告警源是指标/SLO（§6.3）；日志告警只做"已知故障模式"的关键字兜底。

### 本章小结

- trace_id 由 `micrometer-tracing` 自动进 MDC，key 命名一次定死；Boot 4.2 没有 trace_flags 字段。
- 日志统一 JSON 落文件，字段契约写进规范；采集端两条路线按规模选，应用零改动可切换。
- 日志是排障的最后一跳，不是告警的第一来源。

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

Boot 自动装配的核心 bean（源码位置 `spring-boot-opentelemetry` / `spring-boot-micrometer-tracing-opentelemetry` 模块，已核对 4.2.0 sources）：

- `OpenTelemetrySdk`：装好 Resource（`service.name` 取 `spring.application.name`）、采样器、OTLP exporter；
- **OTEL_* 环境变量映射**：Boot 4.2 的 `EnvironmentPostProcessor` 把标准 `OTEL_EXPORTER_OTLP_ENDPOINT`、`OTEL_SERVICE_NAME` 等映射成 `management.opentelemetry.*` 属性，且以 `addFirst` 注入——**优先级高于 application.yml**。这意味着容器里可以用标准 OTel 环境变量覆盖配置（跨环境切 endpoint 不改 yml），yml 只做裸跑兜底。
- HTTP server span 自动创建（Tomcat/RestClient 等由 Boot 的集成自动埋点），业务代码零行。

### 4.1.2 application.yml 基线（三条纪律全部体现）

```yaml
management:
  tracing:
    sampling:
      probability: 1.0            # 纪律①：Boot 默认 0.1！不显式设置，90% 的 trace 凭空消失。
                                  # demo/联调 1.0；生产低值 + tail sampling 兜底（§4.2）
    mdc:
      trace-id-key: trace_id      # 与日志管道对齐（§3.1.1）
      span-id-key: span_id
  otlp:
    metrics:
      export:
        enabled: false            # 纪律②：关掉 starter 自带的指标 OTLP 推送（指标走 Prometheus pull）
  logging:
    export:
      otlp:
        enabled: false            # 纪律②：关掉日志 OTLP 推送（日志走文件→采集器）；
                                  # ⚠️ 引 starter 后此项默认 true，不关就是双通道
  opentelemetry:
    tracing:
      export:
        otlp:
          endpoint: ${OTEL_EXPORTER_OTLP_ENDPOINT:http://localhost:4317}  # 环境变量优先于这里
          transport: grpc         # Boot 默认 http/protobuf(:4318)；4317=gRPC，二者 collector 都收
          timeout: 5s
```

> collector 未启动时，导出失败只打 WARN（BatchSpanProcessor 自带重试与丢弃保护），业务不受影响——这也是 SDK 方案"可观测性不绑架业务"的验证点。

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
// 提交任务前
Context taskContext = Context.current().wrap(() -> quoteService.quote(sku));
executor.submit(taskContext);     // 虚拟线程 executor 一样适用
```

实测验证：fanout 接口并发 3 个虚拟线程询价，3 个 `quote.calc` span 全部挂回同一 trace。

**span 名规范**：`领域.动作`（`risk.check`）；禁止订单号/用户名等高基数命名。

**span 建立时机经验法则**：跨进程调用、跨组件边界、有明确耗时的业务步骤才值得一个 span；每个 private 方法都加 span 只会产生噪音。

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

- **节点级（agent collector）**：每节点/每机一个，只做接收、脱敏、重试、转发——应用抖动不影响，collector 挂了应用也不挂（内存队列 + 批量丢弃）。
- **网关级（gateway collector）**：集中部署（微服务场景 ≥2 副本），做**tail sampling、OTTL 过滤、限流、攒批、换后端**。

collector 镜像：`ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.167.0`（Docker Hub 的 `otel/*` 已停发；batch processor 新版有 deprecation 提示，功能仍可用，跟进官方 batch 拆分组件）。

### 4.2.2 网关级 tail sampling 配置（可直接复制）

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
  memory_limiter:
    check_interval: 1s
    limit_percentage: 75
exporters:
  otlp/tempo:
    endpoint: tempo:4317
    tls: {insecure: true}
service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [memory_limiter, tail_sampling, batch]
      exporters: [otlp/tempo]
```

配套开启 **spanmetrics connector**（从 trace 派生请求率/错误率/延迟直方图指标，export 成 OTLP metrics 交给 Prometheus 抓）——采样的 trace 不能算全量统计，统计必须从派生指标来。

OTTL 治理示例（网关层过滤健康检查噪音）：

```yaml
processors:
  filter/health:
    traces:
      span: ['attributes["http.route"] == "/actuator/health"']
```

## 4.3 存储

| 方案 | 说明 | 适合 |
|---|---|---|
| **Tempo 3** | Grafana 体系，对象存储（S3）成本低，TraceQL 强，与 Loki/Mimir/Prometheus 关联最好 | 推荐默认选项 |
| **Jaeger v2** | 已重构为构建在 Collector 之上；2.x 起存储支持 ClickHouse | 保留 Jaeger 投资的团队 |
| **SigNoz / OpenObserve** | ClickHouse 一体机（trace+log+metric 一套） | 想最少组件、SQL 式查询 |

采样对存储的影响：tail sampling 后写入量 ≈ 错误/慢链路全量 + 正常流量 10%，比全量便宜一个数量级；**全量 trace 的需求由 spanmetrics 派生指标满足，不靠多存 trace**。

## 4.4 查看

- Jaeger UI / Grafana TraceQL：Service → Find Traces；错误筛选 `status=error`；耗时筛选 `duration>1s`。
- 实测 span 树（hello-observability，`POST /api/orders`）：

```
http post /api/orders        SERVER   ← Boot 自动创建（根）
└── place-order              INTERNAL ← @Observed（一次埋点，Timer+Span 双产物）
    ├── risk.check           INTERNAL ← 手工 Tracer
    └── inventory.reserve    INTERNAL ← 手工 Tracer，带属性 + 事件
        └── quote.calc       INTERNAL ← 手工 Tracer
```

- 验证技巧：collector 侧临时加 `debug` exporter 看 span 流；应用侧想本地看结构可临时把 exporter 换 logging。

### 本章小结

- starter 一站解决 SDK + 桥 + exporter；`OTEL_*` 环境变量优先于 yml，跨环境覆盖靠环境变量。
- 三条纪律：采样率显式设置、MDC key 对齐日志管道、starter 自带的 metrics/logging OTLP 旁门显式关死。
- 手工 span 三原则（makeCurrent / recordException / end）+ 跨线程 `Context.wrap`；`@WithSpan` 在 SDK 路径失效必须清除。
- 采样决策后移到网关 tail sampling：错误/慢 100%，正常抽样；统计需求用 spanmetrics 派生指标满足。

---

# 五、三信号的统一上下文与关联

## 5.1 Observation：同一个上下文的三种产物

Boot 4.2 的机制链：`@Observed`/HTTP 请求 → `Observation` → (a) Micrometer 产出 Timer/Counter → Prometheus；(b) `micrometer-tracing-bridge-otel` 产出 span → OTLP；(c) tracing 上下文进 MDC → 日志。**三者从同一个上下文出发**，这就是"一次埋点、天然对齐"的架构基础，也是相对 javaagent 方案的本质优势。

## 5.2 Exemplar：指标 → trace 的直通车

Prometheus 端点在 exemplar 上输出 trace_id（OpenMetrics 格式），Grafana 里从直方图数据点直接点跳对应 trace。**两个实测前提**：

1. 客户端请求带 `Accept: application/openmetrics-text; version=1.0.0`（抓取端在 Prometheus 的 scrape 配置里加 `metric_name_validation_scheme`/OpenMetrics 协商即可，Prometheus 3.x 默认支持）；
2. Boot 4.2 **没有内置** exemplar 所需的 `SpanContext` bean，需要自己声明（hello-observability `PrometheusExemplarConfig`，把当前 span 的 SpanContext 供给 prometheus registry）。

## 5.3 排障动线：三跳定位

```
Grafana 告警 / SLO 燃烧
   │ ① 指标面：RED 定位到"哪个服务、哪个端点、错误还是慢"
   ▼
http_server_requests P99 突增（uri=/api/orders）
   │ ② 链路面：直方图数据点上的 exemplar → 点跳该 trace；无 exemplar 时按时间窗 + duration>1s 筛
   ▼
trace 树：quote.calc 占 90% 耗时 / risk.check status=ERROR
   │ ③ 日志面：复制 trace_id → Grafana Loki / Kibana 精确检索
   ▼
同 trace 全部日志上下文 → 根因（连接池耗尽 / 下游超时 / 数据量异常）
```

每一跳都有明确入口与出口，团队排障 SOP 按这三跳写死，平均定位时间（MTTR）从"到处翻"降到"三步走"。

### 本章小结

- 统一上下文是整套体系的地基：Observation 一次产出三样东西，谁都不用手工对齐。
- exemplar 打通指标→trace（注意 OpenMetrics 头与自备 SpanContext bean）；trace_id 打通 trace→日志。
- 排障 SOP = 三跳动线：指标定范围 → 链路定环节 → 日志定根因。

---

# 六、问题定位方法论：从告警到根因

## 6.1 总动线

1. **告警触发**（SLO 错误预算燃烧率，见 6.3）——此时只知道"服务 SLO 在烧"。
2. **一跳（指标）**：打开该服务 RED 看板 → 确定 Rate（流量变化？发布？）、Errors（哪类 status）、Duration（P99 还是 P50 突增、全局还是单 uri）。
3. **二跳（链路）**：按时间窗筛 trace（error / duration），span 树直接给出"慢在哪一环、错在哪一环"（下游超时、SQL 慢、MQ 积压一眼可见）。
4. **三跳（日志/Profile）**：trace_id 检索日志上下文；资源类问题（CPU 突刺/内存）补 continuous profiling（Pyroscope，OTel profiles 信号标准化进行中）。
5. **复盘**：把"这次为什么慢"沉淀为新指标或新告警规则——观测体系随事故生长。

## 6.2 场景 playbook

| 现象 | 第一动作 | 定位路径 |
|---|---|---|
| 接口整体变慢，P99 突增 | RED 看板看是否单 uri | exemplar/时间窗筛慢 trace → span 树看耗时在哪个下游 → trace_id 查日志 |
| 错误率升高（5xx） | 按 status/outcome 分组看 | tail sampling 已保留全部错误 trace → 直接看 error span + exception 事件 → 日志上下文 |
| 周期性抖动（如每 5 分钟） | 对齐定时任务时间表 | trace 按时间筛 → 看 GC/连接池指标同窗是否同步抖 |
| CPU 突刺但接口不慢 | USE 资源页 | profiling 火焰图对比前后；trace 确认延迟未受影响（与业务解耦的噪音） |
| 消息消费积压 | Kafka consumer lag 指标 | 链路里看消费 span 的批耗时 → 日志看批内失败 |
| Jaeger 里查不到某操作的 trace | 先查采样率配置（Boot 默认 0.1！） | §4.1.2 纪律①；再查 head 采样是否把它扔了（tail sampling 策略补 latency/error 政策） |
| 指标名在 /actuator/prometheus 缺失 | **不报错，是静默失效** | §2.1.2 切面三规则：开关、bean、同名退让 |
| 日志有 trace_id 但 trace 查不到 | 对照两端 trace_id 采样一致性 | tail sampling 网关决策 vs 日志全量——日志比 trace 多是正常现象（错误 trace 必留除外） |
| span 树断裂/孤儿 span | 跨线程没包上下文 | `Context.wrap`（§4.1.3）；`@Async`/线程池/虚拟线程逐一排查 |
| 时序数量暴涨、Prometheus 内存告警 | 查高基数标签 | `topk` 时序计数；排查新加的标签（sku/orderId 类） |

## 6.3 告警设计：少而准

| 层 | 告警什么 | 例子 |
|---|---|---|
| **SLO（第一优先）** | 错误预算燃烧率 | 5xx 比例 >0.1% 且 5m/1h 双窗口超速 → page |
| 延迟 | P99 超 SLO 目标 | `histogram_quantile(0.99, …) > 500ms` 持续 10m |
| 饱和度 | 连接池/队列/磁盘 | hikari 活跃连接 ≥90%；磁盘 >85% |
| 元健康 | 采集链路本身 | `up`、collector 导出失败计数、日志采集心跳 |
| **禁告** | 日志关键字告警作为第一来源；CPU <80% 预警类噪音 | —— |

SLO 声明可用 OpenSLO 标准 + sloth 生成 rules；燃烧率告警显著减少"看一眼不用管"的噪音告警。

### 本章小结

- 定位方法论 = 三跳动线 + 场景 playbook；每一次事故复盘都把新问题变成新指标/新告警。
- 告警第一来源是 SLO 燃烧率与饱和度，日志关键字只做兜底。
- 最常见的"链路查不到"三兄弟：采样率默认 0.1、head 采样扔掉错误链路、跨线程上下文丢失。

---

# 七、落地路线与容量规划

## 7.1 分阶段实施清单

**阶段一：最小可用（1~2 天/服务，单服务即可开始）**

1. pom：`spring-boot-starter-opentelemetry` + `spring-boot-starter-actuator` + `logstash-logback-encoder`（parent 4.2.0）
2. application.yml：§4.1.2 基线（三条纪律）+ §2.1.4 直方图
3. 埋点：业务关键方法 `@Observed`；切面 bean 按 §2.1.2 声明
4. 后端：docker compose 起 collector + Jaeger（或 Tempo）+ Prometheus + Grafana
5. 验收：curl 一个接口 → Jaeger 有完整 span 树、Grafana 有 RED、日志文件有 trace_id

**阶段二：采集治理（进入多服务时）**

1. Collector 两级部署 + tail sampling（错误/慢 100%，正常 10%）+ memory_limiter
2. spanmetrics connector 派生 RED
3. 日志采集接入（OTLP→Loki 或 Filebeat→ES，按 §3.2 判据）
4. Grafana 看板模板化（每服务一键克隆 RED + 资源页）

**阶段三：统一与深化（服务稳定运行后）**

1. exemplar 打通指标→trace 直跳（含自备 SpanContext bean）
2. SLO 定义（OpenSLO）+ 燃烧率告警替换裸阈值告警
3. continuous profiling（Pyroscope）接入核心服务
4. 存储长期化：Mimir（指标）、对象存储（trace/log）
5. 存量/三方组件补 eBPF 零插桩（Beyla 类），与 SDK 共存但信号去重

## 7.2 容量与成本粗估（供立项参考）

| 项 | 估算口径 |
|---|---|
| 指标 | 每服务 ~2000 活跃时序；30 服务 ≈ 6 万时序，Prometheus 单机可扛，Mimir 按 2 副本起 |
| trace | tail sampling 后 ≈ 错误全量 + 正常 10%；日均 1 亿请求的系统中量级约为全量的 1/5~1/10 |
| 日志 | 全量 JSON（Loki 压缩后约为原始 1/10）；ES 路线按索引量预估，控制 hot 保留期 |
| Collector 网关 | tail sampling 内存 ≈ num_traces × 平均 span 大小 × decision_wait 内并发；50k trace 配 2~4GB |

## 7.3 踩坑速查表（全部 hello-observability 实测）

| # | 坑 | 症状 | 解法 |
|---|---|---|---|
| 1 | Boot 采样率默认 0.1 | 90% trace 消失、无报错 | `management.tracing.sampling.probability` 显式设置 |
| 2 | starter 自带 OTLP metrics/logging 默认开 | 指标/日志双通道重复 | `management.otlp.metrics.export.enabled=false`、`management.logging.export.otlp.enabled=false` |
| 3 | 注解切面不自动装配/开关共管 | `@Observed` 或 `@Timed` 静默失效 | §2.1.2 三规则；验收用 grep 指标端点 |
| 4 | `@WithSpan` 是 agent 专属 | SDK 路径静默失效 | 迁移时全部删除，改手工 span / `@Observed` |
| 5 | MDC key 默认驼峰 | 下游管道字段对不上 | `management.tracing.mdc.trace-id-key` 一次定死 |
| 6 | Boot 4.2 MDC 无 trace_flags | 下游等字段等不到 | 管道契约去掉该字段 |
| 7 | `OTEL_*` 环境变量优先于 yml | yml 改了"不生效" | 这是特性：环境覆盖配置；排查先看容器 env |
| 8 | 自己 new PrometheusMeterRegistry / OpenTelemetrySdk | 端点 200 但内容空 / 双 SDK 分裂链路 | 一律注入 Boot 的 bean |
| 9 | 手工 span 没 makeCurrent/end | 孤儿 span、内存泄漏 | 三原则模板（§4.1.3） |
| 10 | 跨线程上下文丢失 | fanout 后半段 span 断链 | `Context.wrap` |
| 11 | metrics.tags 写 instance | 变成 exported_instance 混乱 | instance 留给抓取器 |
| 12 | `@Timed(percentiles=…)` 静默忽略 | 配了没效果 | 用 histogram/slo bucket |
| 13 | collector 镜像 Docker Hub 停发 | 拉不到 otel/* 老版本 | 改 ghcr.io 官方 releases 源 |
| 14 | exemplar 不输出 | Grafana 跳不了 trace | ①OpenMetrics Accept 协商 ②自备 SpanContext bean |
| 15 | Boot 4 starter-aop 改名 | version missing | `spring-boot-starter-aspectj` |

---

## 附：一页决策卡

- **埋点**：业务方法 `@Observed` 优先；标签只进低基数；切面三 bean 必须自己声明。
- **配置**：三条纪律（采样率显式 / MDC key 定死 / starter 旁门关死）+ `OTEL_*` 环境变量做跨环境覆盖。
- **采集**：应用发 OTLP，Collector 两级做治理；tail sampling = 错误慢全留 + 正常抽样；统计靠 spanmetrics。
- **存储**：指标 Prometheus→Mimir；trace Tempo 3 / Jaeger v2；日志 Loki 优先。
- **排障**：三跳动线（指标定范围 → 链路定环节 → 日志定根因）；告警以 SLO 燃烧率为第一来源。
- **底线**：可观测性不绑架业务——后端全挂，应用照常跑，只多 WARN。
