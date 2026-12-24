# Spring Boot 4.2 + JDK 25 微服务观测体系落地方案

> **文档性质**：面向 `Spring Boot 4.2.0` + `JDK 25` 项目的可观测性落地方案（选型建议 → 配置骨架 → Trace / 日志 / 指标 / Marker 规范 → 生态盘点 → 路线图 → 风险）。
> **时间口径**：2026-12-19。
> **版本基线**：Spring Boot 4.2.0（公开报道 GA 2026-11-19）；工作区 `D:\code\3rd\spring-boot` 快照 `4.2.0-SNAPSHOT`（commit `11778bdc`，2026-10-23）锁定 Micrometer 1.18.0-M2 / Micrometer Tracing 1.8.0-M2（见 `Micrometer.md` 第八章）；Boot 4.2 GA 实际依赖以项目 BOM 解析结果为准；JDK 25（LTS）。
> **证据口径**：Boot 4.2 配置键与模块拆分取自工作区四份文档（一手源码快照）与公开资料（Spring Boot 4.2 release notes 摘要、Spring Boot 官方 Tracing 文档、社区实测文章）；**Boot 4.2 的 `management.observations.conventions` 在 RC 期存在 `open-telemetry` 与 `opentelemetry` 拼写不一致（工作区文档已记录），GA 文档口径为 `open-telemetry`，任何环境启用前请在测试环境启动并核对 `/actuator/metrics` 与配置元数据。**
> **范围**：单服务内埋点与关联 + 经 Collector 到后端的最小拓扑；**补充：微服务运行在 Kubernetes 上**——容器侧采集拓扑、身份注入、资源边界、探针/停机、集群指标与告警见第十一章；多集群、多租户、合规细节仍标注为待确认输入。

---

## 一、诊断结论（先给答案）

1. **推荐主线：`spring-boot-starter-opentelemetry` + Micrometer Observation 作为业务门面 + OTel SDK 作为追踪引擎 + OTLP 到 Collector，日志走 Logback 结构化输出 + MDC 关联，不把 OTel Logs appender 作为默认路径。**
   - 原因：Boot 4 的官方路径就是 Micrometer 做门面、OTel 做追踪与传输（工作区 `Micrometer&OpenTelemetry.md` 形态 B/C）；`spring-boot-starter-opentelemetry` 一个 starter 带齐 API/SDK、桥、OTLP exporter、metrics/observation/tracing 自动配置，但**不含 web、不含 actuator**，需要端点时单独加。
   - 日志侧先让 Logback 输出结构化 JSON 并由平台采集（Filebeat/Fluent Bit/Alloy → Loki/ES）；MDC 里已有 traceId/spanId，平台可做 trace 跳转。OTel Logs 直出（Logback Appender）仅作为可选增强，且必须二选一，禁止与文件采集器双发。
2. **新项目直接采用 OTel 语义约定**：Boot 4.2 起配置 `management.observations.conventions=open-telemetry`（默认 `micrometer`）。代价是 HTTP 指标名与标签整体换成 OTel 命名（`http.server.request.duration`，单位秒；旧 `exception` 标签消失）。**新项目没有历史看板包袱，直接开；存量项目先评估看板/告警迁移成本再切。**
3. **Trace 的边界是"有一个明确边界、值得单独看耗时/错误/调用关系"的业务动作**：HTTP 入口、HTTP 客户端、Kafka、缓存等框架层由 Observation 自动埋；**业务层只在应用服务入口、外部 SDK 调用、消息消费处理、批处理/定时任务、长流程编排、跨线程异步任务这几处新建 Span**。Controller 方法不要再加 `@Observed`（会与框架自动观测重复）。
4. **日志与 Trace 的关联只靠 MDC（`traceId` / `spanId`）与 W3C 上下文传播**：默认键名 `traceId`/`spanId`；Boot 4.2 起可用 `management.tracing.mdc.*` 改键（用于对齐日志平台字段名，改键必须同步改 pattern 与解析规则）。异步/线程池/虚拟线程靠 `spring.task.execution.propagate-context=true`（4.1+）与 `ContextSnapshot`，不要用 `InheritableThreadLocal`；禁止 `MDC.clear()`；禁止手写 traceId 拼接。
5. **日志级别纪律**：`ERROR` = 系统无法自愈、需要人介入；`WARN` = 已降级/可恢复的异常；`INFO` = 关键状态迁移与里程碑（每请求 1~3 条）；`DEBUG` = 仅排障时按需开启；`TRACE` = 仅本地/短时专项。业务校验失败（4xx）不算 ERROR；同一异常只打一次；日志告警优先用 `logback.events` 级别速率而不是逐条 ERROR 告警。
6. **Marker 建议 6 个**：`AUDIT`、`SECURITY`、`INTEGRATION`、`PERFORMANCE`、`COMPLIANCE`、`EXPECTED`。定位是**日志分类与路由/过滤**，不是 trace 上下文；业务维度用 MDC 或 SLF4J 2.x `addKeyValue`。AUDIT 推荐独立 logger + `additivity=false` 单独落盘，不要用全局 TurboFilter `onMismatch=DENY`（会吞掉所有其他日志）。
7. **指标 = 平台指标（自动）+ 依赖指标（部分自动）+ 业务指标（必须自埋）**：JVM、HTTP 服务端/客户端、连接池、缓存、Kafka、TaskExecutor、Logback 事件等多数自动；OkHttp/Apache HttpClient、Feign、gRPC、Hibernate 统计、Druid、非标准线程池等需手动装配；业务成功率/耗时、第三方调用、队列积压必须自己埋。**"Boot 生态组件都自带指标"是错误前提**，必须在 `/actuator/metrics` 上逐项盘点（见第十章）。
8. **三个最容易翻车的点**：① 同时引入 `spring-boot-starter-opentelemetry` 与 OTel Java Agent（双份 span/指标）；② 打开 `open-telemetry` 约定后旧看板/告警静默失效；③ 10% 入口采样把错误链路采没（错误保底必须交给 Collector 的 `tail_sampling`，或自定义错误偏置采样）。
9. **Kubernetes 不是"换个地方部署"，它改变了采集拓扑与多个默认假设（详见第十一章）**：① 采集必须两层——每节点 **DaemonSet Agent**（OTLP 接收、`kubeletstats`/`filelog`、`k8sattributes`、按 traceID 的 `loadbalancing`）+ 集中 **Gateway Deployment**（`tail_sampling`、`spanmetrics`、后端 exporter），尾采样放在 Agent 会看到残缺 trace；② 应用只注入 `service.instance.id`（Pod UID）/`service.version`/`deployment.environment.name`/`k8s.cluster.name`，`k8s.pod.name` 等由 Collector `k8sattributes` 补全，**Pod 名不进指标标签**；③ 容器资源（working set、CPU throttling、OOMKilled/重启）在 kubelet/cAdvisor 与 k8s_cluster/kube-state-metrics 一侧，必须与应用指标对照；④ JVM 默认 `MaxRAMPercentage=25%`，显式调到 60–70% 并给堆外留 30–40%；CPU limit 过低引起 CFS throttling 造成 p99 抖动；⑤ 日志只写 stdout，单行 JSON（ECS/Logstash）从根上解决多行堆栈，AUDIT 独立文件方案要让位给"stdout 字段路由"或"独立 OTLP pipeline"；⑥ 探针、优雅停机、导出 flush 要联动：`preStop sleep` + `server.shutdown=graceful` + `terminationGracePeriodSeconds≈45s`，并丢弃 `/actuator/health*` 探针噪声。

---

## 二、技术栈画像与 4.2 相关变化

| 项 | 取值 / 说明 |
|---|---|
| 应用框架 | Spring Boot 4.2.0（Servlet 栈默认；WebFlux 同理，注意各自自动配置模块） |
| 运行时 | JDK 25（LTS）；虚拟线程可选启用（`spring.threads.virtual.enabled`） |
| 观测门面 | Micrometer Observation（`@Observed` / `Observation` API）+ MeterRegistry |
| 追踪门面 / 引擎 | Micrometer Tracing 门面 → `micrometer-tracing-bridge-otel` → OTel Java SDK |
| 指标出口 | `micrometer-registry-otlp`（starter 自带，HTTP 推送）；可选 `micrometer-registry-prometheus`（pull） |
| 日志 | SLF4J + Logback；Boot 4 内置结构化日志（`ecs` / `gelf` / `logstash`，无需额外依赖） |
| 传输 | OTLP/HTTP 4318（4.2 的 `management.opentelemetry.otlp.endpoint` 公共 base URL 自动补 `/v1/traces`、`/v1/logs`、`/v1/metrics`） |
| 后端建议 | Prometheus/Mimir（指标）、Tempo/Jaeger（链路）、Loki/ES（日志）、Grafana（展示），经 OTel Collector 汇聚 |

**Boot 4.2 与观测直接相关的变更（需纳入方案）**

| 变更 | 影响 | 应对 |
|---|---|---|
| `management.observations.conventions`（`micrometer` / `open-telemetry`） | 一次切换，指标名/标签/单位整体换语言约定 | 新项目直接 `open-telemetry`；存量先评估看板与告警；RC 期拼写不一致，GA 也需先验证 |
| 共享 OTLP 配置 `management.opentelemetry.otlp.*`（4.2+） | endpoint/headers/compression 可被 traces/metrics/logs 共用回退 | 用一个 base URL + 可选 signal 覆盖，减少三份重复配置 |
| 自定义 MDC 键 `management.tracing.mdc.trace-id-key` / `span-id-key`（4.2+） | 可对齐日志平台 / OTel Logs 字段（`trace_id`/`span_id`） | 默认保持 `traceId`/`spanId`；要改必须同步 pattern、结构化字段与平台解析 |
| `@Observed` 等注解切面 | 依赖 `spring-boot-starter-aspectj`，且 `management.observations.annotations.enabled` 默认关闭 | 用 `@Observed` 才加依赖并显式开启 |
| `RestTemplate` 及其 builder 在 4.2 被弃用（Framework 7.1） | 新代码若继续用旧客户端，观测口径与未来移除风险 | 新代码用 `RestClient.Builder`（自动观测）；存量排期迁移 |
| `spring-boot-starter-opentelemetry` 与 web/actuator 解耦 | 缺 actuator 则无 `/actuator/*` 端点；缺 web 则无 HTTP 观测 | 按需补 `spring-boot-starter-web`、`spring-boot-starter-actuator` |
| 上下文传播 `spring.task.execution.propagate-context`（4.1+） | `@Async`/TaskExecutor 内 traceId、MDC 不再丢 | 显式开启并回归验证；自定义线程池自行包装 `ContextSnapshot` |

**JDK 25 注意事项**

- **虚拟线程**：启用 `spring.threads.virtual.enabled=true` 后，MDC 与 Micrometer Tracing 的 ThreadLocal 作用域仍可用；但 **`InheritableThreadLocal` 会为每个虚拟线程复制，不得用于上下文传播**（用 Micrometer Context Propagation / `ContextSnapshot`）。开启前后对比 p99 与 span 完整性。
- **JFR**：JDK 25 自带 JFR，适合按需诊断与低开销持续采样；持续剖析优先用 JFR/Pyroscope 路线，OTel Profiles 仍是 alpha（见既有全景文档 3.5），不要放进关键告警链路。
- **GC 与容器感知**：指标重点看 `jvm.gc.pause`、堆使用与容器内存 limit 的比值；容器内显式设置 `-XX:MaxRAMPercentage`，避免"容器 OOM 但 JVM 堆未满"。
- **JDK 25 不改变观测 API 面**：Micrometer/OTel 对 JDK 25 的适配由版本决定，保持 BOM 统一即可；不要手动混用不同版本的 `opentelemetry-sdk`（由 bridge/starter 传递带入）。

---

## 三、目标架构与依赖清单

### 3.1 目标拓扑

```
应用进程（Spring Boot 4.2 / JDK 25）
  ├─ 埋点门面：Observation API / @Observed / MeterRegistry
  ├─ 追踪引擎：Micrometer Tracing → bridge-otel → OTel SDK（head 采样）
  ├─ 指标出口：micrometer-registry-otlp（HTTP，:4318/v1/metrics）
  ├─ 日志：Logback 结构化 JSON（stdout）+ MDC（traceId/spanId）
  └─ 上下文传播：W3C traceparent / baggage
        │ OTLP（4318）                        │ stdout 日志
        ▼                                     ▼
  OTel Collector（Gateway）             日志采集器（Alloy/Fluent Bit/Filebeat）
  receiver otlp → memory_limiter →        → Loki / Elasticsearch
  k8sattributes → tail_sampling → batch
        ├─ traces → Tempo / Jaeger
        ├─ metrics → Prometheus(remote write) / Mimir
        └─ logs（可选，若走 OTLP）→ Loki
        ▼
  Grafana：指标 ↔ 链路（exemplar） ↔ 日志（traceId 跳转）
```

> 与《微服务观测体系规范与实现全景分析.md》6.1 的推荐拓扑一致；本文只增补 Boot 4.2 的配置与代码规范。
>
> **K8s 运行形态（第十一章）**：上图的 Collector Gateway 在 K8s 里拆成两层——应用把 OTLP 发到**同节点 DaemonSet Agent**（`otlp receiver + k8sattributes + filelog(容器 stdout) + kubeletstats`），trace 经 `loadbalancing`（`routing_key: traceID`）路由到 **Gateway Deployment**（`memory_limiter → tail_sampling → spanmetrics → batch → 后端`）；日志由 Agent 的 `filelog` 从节点 `/var/log/pods` 采集，不再由应用写文件。

### 3.2 Maven 依赖（按需勾选）

```xml
<!-- 必选：Web 应用 -->
<dependency>
  <groupId>org.springframework.boot</groupId>
  <artifactId>spring-boot-starter-web</artifactId>
</dependency>

<!-- 可选但推荐：/actuator/health、/actuator/metrics、loggers 动态调级 -->
<dependency>
  <groupId>org.springframework.boot</groupId>
  <artifactId>spring-boot-starter-actuator</artifactId>
</dependency>

<!-- 观测核心：OTel SDK + Micrometer Tracing 桥 + OTLP exporter + metrics/observation 自动配置 -->
<dependency>
  <groupId>org.springframework.boot</groupId>
  <artifactId>spring-boot-starter-opentelemetry</artifactId>
</dependency>

<!-- 仅当使用 @Observed 注解时需要（切面支持） -->
<dependency>
  <groupId>org.springframework.boot</groupId>
  <artifactId>spring-boot-starter-aspectj</artifactId>
</dependency>

<!-- 仅当需要被 Prometheus 主动抓取 /actuator/prometheus 时 -->
<dependency>
  <groupId>io.micrometer</groupId>
  <artifactId>micrometer-registry-prometheus</artifactId>
  <scope>runtime</scope>
</dependency>
```

| 依赖 | 作用 | 注意 |
|---|---|---|
| `spring-boot-starter-opentelemetry` | 官方 OTel 集成：含 OTel API/SDK、`micrometer-tracing-bridge-otel`、`micrometer-registry-otlp`、`opentelemetry-exporter-otlp`、metrics/observation/tracing 自动配置 | **不含 web、不含 actuator**；不配置 endpoint 时 trace 不会导出 |
| `spring-boot-starter-actuator` | 健康检查、metrics 浏览、`/actuator/loggers` 动态调级、prometheus 端点 | 暴露端点遵循最小权限（勿 `include: *`） |
| `spring-boot-starter-aspectj` | `@Observed`/`@Timed` 等注解切面 | 仅注解埋点需要；开关见第四章 |
| `micrometer-registry-prometheus` | Pull 模式指标暴露 | 与 OTLP 推送可并存；Prometheus 抓取时才带 exemplar（OpenMetrics） |
| **不要加** | OTel 社区 `opentelemetry-spring-boot-starter`；OTel Java Agent；手工 `opentelemetry-sdk` / `opentelemetry-exporter-otlp` 版本 | 与官方 starter 混用 = 双份自动配置/双份埋点/版本漂移；桥已传递带入 SDK |

### 3.3 Collector 最小配置（示意，字段随 Collector 版本核对）

```yaml
receivers:
  otlp:
    protocols:
      http: { endpoint: 0.0.0.0:4318 }
      grpc: { endpoint: 0.0.0.0:4317 }

processors:
  memory_limiter: { check_interval: 1s, limit_mib: 1024, spike_limit_mib: 256 }
  k8sattributes: {}
  batch: {}
  tail_sampling:
    decision_wait: 10s
    policies:
      - name: errors
        type: status_code
        status_code: { status_codes: [ERROR] }
      - name: slow
        type: latency
        latency: { threshold_ms: 800 }
      - name: baseline
        type: probabilistic
        probabilistic: { sampling_percentage: 10 }

connectors:
  spanmetrics: {}

exporters:
  otlp/tempo: { endpoint: tempo:4317, tls: { insecure: true } }
  prometheusremotewrite: { endpoint: http://prometheus:9090/api/v1/write }

service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [memory_limiter, k8sattributes, tail_sampling, batch]
      exporters: [otlp/tempo, spanmetrics]
    metrics:
      receivers: [otlp, spanmetrics]
      processors: [memory_limiter, batch]
      exporters: [prometheusremotewrite]
    logs:
      receivers: [otlp]
      processors: [memory_limiter, k8sattributes, batch]
      exporters: [otlp/tempo]   # 占位：日志应按后端换成 Loki/ES 对应 exporter
```

> 关键点：`tail_sampling` 要求同一 trace 的 span 落到同一 Collector 实例；多副本时前置 `loadbalancing` exporter（按 traceID 路由）。`spanmetrics` 可派生 RED 指标，但注意与客户端已有 HTTP 指标重复计数的问题，二选一。

---

## 四、最小可用配置（application.yml）

```yaml
spring:
  application:
    name: order-service          # 默认映射为 OTel resource 的 service.name
  threads:
    virtual:
      enabled: true              # JDK 25 可用；先在测试环境验证上下文传播
  task:
    execution:
      propagate-context: true    # 4.1+：@Async / TaskExecutor 传播 trace/MDC

management:
  observations:
    conventions: open-telemetry  # 4.2：OTel 语义约定；RC 期拼写曾不一致，启动后核对
    annotations:
      enabled: true              # 启用 @Observed 切面（默认关闭）
  tracing:
    sampling:
      probability: 0.10          # 入口 head 采样 10%；错误全留交给 Collector tail_sampling
    propagation:
      type: W3C                  # 统一 W3C traceparent，禁止混用 B3
    mdc:
      trace-id-key: traceId      # 4.2 可改；改这里必须同步改日志 pattern 与平台解析
      span-id-key: spanId
  opentelemetry:
    resource-attributes:
      deployment.environment.name: prod
      service.version: 1.0.0
    otlp:
      endpoint: http://otel-collector.observability.svc:4318   # 4.2 公共 base URL，自动补 signal 路径
      compression: gzip
      headers:
        authorization: Bearer ${OTEL_TOKEN:}
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus   # 不要写 *
  metrics:
    tags:
      application: ${spring.application.name}
    distribution:
      percentiles-histogram:
        http.server.request.duration: true
        http.client.request.duration: true
      slo:
        http.server.request.duration: 50ms,100ms,250ms,500ms,1s,2s

logging:
  include-application-name: true
  pattern:
    correlation: "[${spring.application.name:-},%X{traceId:-},%X{spanId:-}]"
  structured:
    format:
      console: ecs               # 生产 JSON；开发默认文本即可，用 profile 区分
    ecs:
      service:
        name: ${spring.application.name}
```

| 配置 | 作用 | 说明 / 坑 |
|---|---|---|
| `spring.application.name` | 写入 OTel `service.name` | 与旧 `OTEL_SERVICE_NAME` 混用时确认优先级；K8s 部署统一从环境读取 |
| `management.observations.conventions` | 指标与 span 采用哪套命名 | 新项目 `open-telemetry`；切完核对 `/actuator/metrics` 实际名字与单位（秒） |
| `management.tracing.sampling.probability` | SDK head 采样率 | 默认 0.1；需要固定采样器时用 `management.opentelemetry.tracing.sampler`（值以官方表为准） |
| `management.tracing.propagation.type` | 跨进程传播格式 | 全链路统一 W3C；有遗留 B3 网关时显式列出兼容格式，不要默认混用 |
| `management.tracing.mdc.*` | MDC 键名 | 默认 `traceId`/`spanId`；对齐 `trace_id`/`span_id` 时同步改 pattern / 解析 |
| `management.opentelemetry.otlp.endpoint` | 4.2 公共 OTLP 端点 | HTTP 传输自动追加 `/v1/traces`、`/v1/metrics`、`/v1/logs`；不等同旧 `management.otlp.tracing.endpoint` |
| `management.metrics.distribution.*` | 直方图 / SLO 桶 | `percentiles-histogram` 生成 `_bucket`，才能算 p99；SLO 桶用于快速算达标率；键名随 conventions 变 |
| `logging.structured.format.console` | 内置 JSON 日志 | 支持 `ecs`、`gelf`、`logstash`；只影响 console encoder；文件输出另有 `format.file` |
| `logging.pattern.correlation` | 文本日志里的 traceId/spanId 片段 | 默认已包含 trace/span 区段；改它只是控制文本格式，结构化 JSON 用字段输出 |

> profile 建议：`application-local.yml` 用文本日志 + DEBUG（或默认 INFO）、`probability: 1.0`；`application-prod.yml` 用 ECS/Logstash JSON + `probability: 0.1` + 环境 Resource；不要把 `OTEL_TOKEN` 写进仓库。

---

## 五、Trace 落地：在哪建 Span

### 5.1 已经被自动观测覆盖的（不要重复埋）

| 边界 | 自动观测来源 | 备注 |
|---|---|---|
| HTTP 服务端 | Spring MVC / WebFlux / WebMvc.fn 的 Observation | 每个请求一个 server span，含 method、模板化 URI、状态码 |
| HTTP 客户端 | `RestClient.Builder`、`WebClient.Builder`、`RestTemplateBuilder`（4.2 起弃用）构造的客户端 | `new RestClient()`、`WebClient.create()` 不走自动配置，无观测 |
| 消息 | Spring Kafka 的发送/监听容器（Observation 集成） | 消费重试、批处理逻辑需看是否自动覆盖，未覆盖则手动补 |
| 数据访问 | 默认由 `JdbcTemplate` / R2DBC 等配合 Observation 提供（以项目实际框架栈与 `/actuator/metrics`、导出 span 为准） | 若走 MyBatis / 自建连接池，需自行确认并补埋 |
| 缓存 / 定时任务 / 线程池 | Boot 与 Micrometer 提供的 Observation / 指标 | 定时入口可作为一次执行 span 的候选（见 5.2） |

> 判定方法：先不开任何手工埋点，跑一遍典型请求，导出 trace 看 span 树；缺哪一层再补哪一层。

### 5.2 建议新建 Span 的位置（业务语义节点）

| 位置 | 示例 Span 名 | 用哪种方式 | 为什么值得建 |
|---|---|---|---|
| 应用服务 / 用例入口 | `order.create`、`payment.authorize`、`inventory.reserve` | `@Observed` 或 `Observation.createNotStarted` | Controller 之下第一层业务语义边界；连接指标与业务耗时 |
| 未被自动埋点的外部调用（自研 SDK、SOAP、老客户端、静态资源） | `partner.risk-check`、`sms.send` | 手动 `Observation`（包裹方法） | 这些调用是典型慢点，必须有 span + `peer.service`/`server.address` 类属性 |
| 消息消费的业务处理 | `order.settle`（消费处理方法内再包一层业务 span 时挂在 consumer span 之下） | `@Observed` | 框架只覆盖"收到消息"，不覆盖"这笔消息为什么慢" |
| 批处理 / 定时任务的一次执行 | `report.generate`、`bill.reconcile` | 手动 `Observation`（外层任务）+ `@Observed`（每个分片/批次） | 定时任务是盲区；每次执行一个根 span，内层子 span 定位慢分片 |
| 长流程编排 | `checkout.saga`、`refund.flow` | 手动 `Observation` 包裹编排方法 + 各步骤子 span | 串联多依赖的因果链，便于定位"卡在哪个步骤" |
| 跨线程 / 异步任务 | `notification.async-send` | `ContextSnapshot` 捕获后恢复，或 `@Observed` 包在提交的任务体上 | 否则子线程是孤儿 span |
| 重试 / 降级逻辑 | **不新建 span，改为在父 span 上打 event / attribute** | `observation.event(Observation.Event.of("retry"))` | 重试次数做指标（Counter），单次重试做 span 上事件，避免 span 数量翻倍 |

**代码示例**

```java
// 1) 注解式：切面已通过 management.observations.annotations.enabled=true 开启
@Observed(name = "order.create", contextualName = "create-order",
          lowCardinalityKeyValues = {"channel", "app"})
public Order create(CreateOrderCommand cmd) { ... }

// 2) 编程式：依赖注入的 ObservationRegistry（不要 new）
Observation.createNotStarted("order.create", observationRegistry)
        .contextualName("create-order")
        .lowCardinalityKeyValue("channel", cmd.channel())   // 进指标 + span
        .highCardinalityKeyValue("order.id", cmd.orderId()) // 只进 span，不进指标
        .observe(() -> orderService.create(cmd));
```

### 5.3 不建议建 Span 的地方

- **Controller / 已自动观测的框架入口**：再加 `@Observed` 会出现同层双 span，指标重复计数；
- **循环内**：每个元素建 span 会让 span 数随数据量爆炸；改用 `Counter`（处理条数）或单个 span 上的 event；
- **纯内存方法 / getter / 工具类**：无独立边界、无 I/O；
- **健康检查与指标抓取**：`/actuator/health`、`/actuator/prometheus` 等探针流量用 `ObservationPredicate` 排除或降噪，避免污染 RED 指标；
- **`@Timed` + `@Observed` 叠用**：同一方法双份计时。

### 5.4 命名与属性规范

- Span 名是**低基数**的：`<领域>.<动作>`（`order.create`）或采用 OTel semconv 已定义的操作名；**不要**把订单号、用户名拼进名字；
- 低基数 KeyValue：`channel=app|web|api`、`tenant.tier=gold|silver`（有限枚举）——既进指标标签也进 span；
- 高基数 KeyValue：`order.id`、`trace.scene`——只进 span（`highCardinalityKeyValue`），**绝不进指标标签**；
- 错误：`@Observed` / `Observation` 默认记录异常；注意切 `open-telemetry` 约定后指标侧 `exception` 标签消失（工作区文档 5.2 已证），依赖它的看板要改；
- PII：手机号、证件号、token 不入 span 属性与 **Span 事件**（Event 会带 attributes），必须经脱敏。

### 5.5 采样与 span 预算

- 入口 head 采样 10% 起步；低流量/新上线服务可提高到 50%~100% 并控制成本；
- **错误与慢链路必须保底**：在 Collector 上用 `tail_sampling`（status_code=ERROR、latency 超阈值全留）；SDK 端做不了尾采样；
- 每个请求的 span 目标通常 5~20 个，超过 50 要审查循环/装饰器埋点；span 名基数控制在百级以内。

---

## 六、日志与 Trace 关联

### 6.1 三条路径与选型

| 路径 | 机制 | 适用 | 注意 |
|---|---|---|---|
| A. MDC + 文本日志（默认） | Micrometer Tracing 把 `traceId`/`spanId` 写进 SLF4J MDC；pattern 输出 | 开发 / 小规模 / 文本检索 | 字段化能力弱，日志平台需正则解析 |
| B. MDC + 结构化 JSON（**推荐**） | Boot 内置 `ecs`/`gelf`/`logstash` 编码器把 MDC 字段输出为 JSON；采集器入 Loki/ES | 所有生产环境 | ECS 下 trace 字段通常为 `trace.id`/`span.id`，以实际输出核对；日志平台按字段建索引 |
| C. OTel Logs（Appender → OTLP） | `opentelemetry-logback-appender-1.0` 把日志事件转成 OTel LogRecord，自带 traceId | 需要日志也进 OTel 管道（Collector 统一脱敏/路由） | alpha 组件；与文件采集器二选一；capture-* 全默认关闭；不要在前面套 `AsyncAppender` |

> 本方案选 **B**；若平台要求"三信号都走 OTLP"，再评估 **C**（见 6.5）。

### 6.2 配置要点

- 依赖 `micrometer-tracing`（starter 已带）后，MDC 自动出现 `traceId`、`spanId`；文本 pattern 用：
  ```
  logging.pattern.correlation: "[${spring.application.name:-},%X{traceId:-},%X{spanId:-}]"
  ```
  `%X{key:-}` 的 `:-` 保证未在 span 内打日志时输出空而非字面量；
- 结构化日志：`logging.structured.format.console: ecs`（或 `logstash`/`gelf`），MDC 全部字段会进入 JSON（具体字段映射以实测为准）；
- 4.2 改键：`management.tracing.mdc.trace-id-key: trace_id`、`span-id-key: span_id` 可对齐 OTel 日志语义约定；**改完必须同步** `logging.pattern.correlation`、日志平台索引/提取规则、看板的 trace 字段；
- Baggage：`management.tracing.baggage.remote-fields` 决定哪些业务字段随请求跨服务传播（如 `tenantId`），`management.tracing.baggage.correlation.fields` 决定哪些写进 MDC；只放低敏、多服务都需要的字段，不放 PII。

### 6.3 异步、线程池、虚拟线程、消息

| 场景 | 做法 | 失败现象 |
|---|---|---|
| `@Async` / Boot 自动配置的 `TaskExecutor` | 开启 `spring.task.execution.propagate-context=true`（4.1+） | 子线程日志无 traceId、span 断链 |
| 自建 `ThreadPoolTaskExecutor` / `CompletableFuture` | 用 Micrometer Context Propagation 包装：`ContextSnapshot.captureAll()` → 任务内 `try (var s = snapshot.setThreadLocals()) { ... }`，或 `ContextExecutorService.wrap(executor)` | 同上 |
| Reactor / WebFlux | 使用 `ContextPropagation` 与 `ObservationThreadLocalAccessor`；确保 `context-propagation` 依赖在位 | 切换线程后 MDC 丢失 |
| 虚拟线程 | 同上机制；**禁用 `InheritableThreadLocal`**，用 `ContextSnapshot` | 每个虚拟线程复制上下文导致内存膨胀或串上下文 |
| Kafka / RabbitMQ 消费 | 依赖框架的观测/模板注入 W3C `traceparent` 到消息头；检查消费者 span 是否挂到生产者的 traceId 上 | 生产与消费变成两条断链 |
| 定时任务 | 每次触发创建根 span；任务内日志自然带 traceId；无上游时 traceId 自行生成 | 定时任务日志无 traceId，无法与下游串联 |

### 6.4 平台侧跳转（与后端配合）

- Loki：`derivedFields` 从日志行/JSON 字段提取 `traceId`，配置 `datasourceUid` 指向 Tempo，实现日志行一键跳 trace；
- Elasticsearch：把 `trace.id`（或 `traceId`）映射为 `keyword`，Kibana 配置 trace 链接到 Tempo/Jaeger；Grafana 的 Elasticsearch datasource 同样可配 `dataLinks`；
- Grafana：metrics 的 exemplar 跳 trace（前提：指标带 exemplar），trace 面板跳日志（按 `traceId` 查询 Loki/ES）；
- 反向关联：trace 的 span 上如果是自动观测，`http.route`/`http.response.status_code` 足够定位；业务 span 可额外挂 `log.trace.id` 的引用不必做，统一靠 traceId 检索。

### 6.5 若采用 OTel Logs（路径 C）的注意事项

- 依赖 `io.opentelemetry.instrumentation:opentelemetry-logback-appender-1.0`（alpha，版本用 OTel Instrumentation BOM 对齐，不要与 Boot 管理的版本冲突）；
- 需在应用启动时 `OpenTelemetryAppender.install(openTelemetry)`，并在 `logback-spring.xml` 里引用该 appender；
- **不要在这条 appender 前套 `AsyncAppender`**（会丢上下文/影响安装）；capture 类开关（`capture-arguments`、`capture-key-value-pair-attributes`、`capture-mdc-attributes`、`capture-template` 等）默认全关，按需逐个打开且评估日志体积；
- 与文件/标准输出采集器并存会导致**同一行日志双份**进后端，必须二选一；
- Boot 4.0.x 早期版本在无 actuator 时 OTel 日志导出有问题，4.0.1+ 已修复；使用 4.2 不受影响但升级时仍要回归。

### 6.6 禁止事项

- 禁止 `MDC.clear()`（会清掉 tracing 写入的键）；自定义过滤器 put 的键必须在 `finally` 中 remove；
- 禁止手工拼 `[traceId]` 前缀（那是 tracing 的职责）；
- 禁止把 token、完整证件号、卡号、密码写入日志/MDC/span；
- 禁止在日志中打印完整请求体/响应体（尤其生产）；必要摘要放 DEBUG 且脱敏。

---

## 七、日志级别使用规范

| 级别 | 语义 | 生产默认 | 典型用法 | 反例 |
|---|---|---|---|---|
| **ERROR** | 系统无法自行恢复、需要人介入的失败 | 开 | 依赖不可用导致业务失败、数据一致性风险、后台任务终止、启动失败；必须带异常堆栈 | 用户输入校验失败（4xx）、余额不足、重复提交等预期业务拒绝 |
| **WARN** | 异常但已降级 / 可恢复 / 处于边界 | 开 | 重试成功、熔断回退、配置缺失取默认值、缓存未命中率高、外部接口超时但已有兜底、可疑但被拦截的请求 | 每个重试都 WARN 导致刷屏；用"降级发生"一条 + 指标 |
| **INFO** | 关键状态迁移与业务里程碑 | 开 | 应用启动/停止摘要、配置加载结果、订单状态变更、支付成功、任务开始/结束与汇总耗时；每请求 1~3 条 | 逐字段打印请求体；循环里逐条 INFO；每次缓存命中都 INFO |
| **DEBUG** | 排障细节，默认关闭 | 关（按需开） | 分支决策、外部调用入参/出参摘要（脱敏）、SQL 参数、状态机迁移细节 | 大对象 `toString()` 直接拼；用字符串拼接而非参数化日志 |
| **TRACE** | 最细粒度，逐条/逐帧/每次重试明细 | 关（几乎不开） | 本地联调、协议帧、极端排障窗口（配合动态调级） | 生产长期开 TRACE；循环内 TRACE 无开关保护 |

**规则清单**

1. **参数化**：`log.info("order {} created for {}", orderId, userId)`，不要 `"..." + id`；
2. **异常只打一次**：在能决策的边界（全局异常处理器或应用服务入口）打 ERROR 并带堆栈，下层 catch 后要么继续抛、要么降级记 WARN，不要每层都 `log.error`；
3. **级别与指标对齐**：ERROR 对应可告警的症状指标（5xx 率、失败率）；`logback.events{level="error"}` 的速率突变可作为辅助告警信号；
4. **框架降噪**：`logging.level.org.springframework.web=WARN`、`org.hibernate.SQL=WARN` 等按需压；生产 root 设 INFO；
5. **动态调级**：用 `/actuator/loggers/{name}` 临时开 DEBUG（需认证与审计），排查结束即恢复；切面注解开关 `management.observations.annotations.enabled` 是全局的，不用于临时排障；
6. **条件保护**：DEBUG/TRACE 若涉及昂贵字符串构造，先 `if (log.isDebugEnabled())`，或依赖 SLF4J 参数化延迟求值；
7. **敏感数据**：任何级别都不得输出 PII/凭证；脱敏在日志产生前完成，不依赖采集端；
8. **按环境分 profile**：`local` DEBUG、`test` INFO、`prod` INFO + JSON；不要在生产用 `logging.level.root=DEBUG` 做排障。

```yaml
# 生产降噪示例（按需取用）
logging:
  level:
    root: INFO
    com.example: INFO
    org.springframework.web: WARN
    org.springframework.security: WARN
    org.hibernate.SQL: WARN
```

---

## 八、Marker 体系：建哪些、怎么用

### 8.1 先定位：Marker 是什么、不是什么

- 是 **SLF4J 的日志分类标签**（`org.slf4j.Marker`），与 trace/span 无关，不属于 Micrometer/OTel 规范；
- 适合：**日志路由/过滤**（审计日志单独落盘、安全日志单独索引）、**平台侧按类别检索**（采集端需支持 `%marker` 或 JSON 字段）；
- 不适合：动态值（订单号、traceId）——那些放 MDC 或 `addKeyValue`；**Marker 名称必须是有限、可枚举的枚举集**；
- Boot 内置结构化编码器默认不保证把 Marker 映射成 JSON 字段：要么用 `StructuredLoggingJsonMembersCustomizer` 自定义加入，要么审计日志走独立 appender 输出。

### 8.2 建议创建的 Marker（6 个，够用且可治理）

| Marker | 语义 | 典型日志事件 | 去向 / 动作 |
|---|---|---|---|
| **AUDIT** | 合规/业务审计：谁在何时对什么做了什么 | 订单取消、退款、权限变更、登录、数据导出、审批 | 独立审计 appender/索引；保留期按合规要求（通常长于普通日志）；不可篡改存储 |
| **SECURITY** | 安全相关：认证失败、越权访问、签名/解密失败、风控触发 | 401/403 突增、token 异常、重放攻击嫌疑 | 独立索引 + 告警规则；严禁记录凭证原文 |
| **INTEGRATION** | 外部系统交互异常与降级 | 第三方超时、重试、熔断打开、回调验签失败 | 与依赖指标联动排查；可按合作方建立看板 |
| **PERFORMANCE** | 性能异常事件（非指标替代） | 单次超慢调用、慢 SQL、批处理单批超时 | 仅排查辅助；阈值与采样需控制，避免刷屏 |
| **COMPLIANCE** | 涉及敏感数据/需留痕的操作 | 数据导出、脱敏、加解密、权限授予 | 强制脱敏；访问控制；保留策略 |
| **EXPECTED** | 预期内业务拒绝（4xx 业务异常、重复提交等），用于把"正常失败"与"系统故障"分开 | 参数校验失败、余额不足、库存不足 | 配合日志告警规则抑制，避免噪声；仍按 INFO/WARN 输出 |

> 治理：每个 Marker 指定 owner 与使用场景；新增 Marker 走评审；禁止应用代码用裸字符串 `MarkerFactory.getMarker("xxx")` 散落各处——统一收敛到常量类。

### 8.3 定义与使用

```java
public final class LogMarkers {
    public static final Marker AUDIT       = MarkerFactory.getMarker("AUDIT");
    public static final Marker SECURITY    = MarkerFactory.getMarker("SECURITY");
    public static final Marker INTEGRATION = MarkerFactory.getMarker("INTEGRATION");
    public static final Marker PERFORMANCE = MarkerFactory.getMarker("PERFORMANCE");
    public static final Marker COMPLIANCE  = MarkerFactory.getMarker("COMPLIANCE");
    public static final Marker EXPECTED    = MarkerFactory.getMarker("EXPECTED");

    private LogMarkers() {}
}
```

```java
// 传统 API：Marker 作为第一个参数
log.info(LogMarkers.AUDIT, "order cancelled orderId={} operator={}", orderId, operatorId);

// SLF4J 2.x 流式 API：Marker + 结构化键值一步到位（推荐）
log.atWarn()
   .addMarker(LogMarkers.INTEGRATION)
   .addKeyValue("partner", "risk-check")
   .addKeyValue("retry", attempt)
   .log("partner call timeout, fallback applied");
```

- Marker 支持层次：`Marker parent = MarkerFactory.getMarker("AUDIT"); Marker child = MarkerFactory.getMarker("BILLING"); child.add(parent);` —— `contains(AUDIT)` 可匹配子 Marker，便于"大类 + 子类"过滤；
- 顺序：`log.info(Marker, pattern, args...)` 是 SLF4J 标准重载；流式 API 用 `addMarker`。

### 8.4 路由与落盘（logback-spring.xml 要点）

**推荐：AUDIT 走独立 logger + `additivity=false`**（避免全局过滤影响普通日志）：

```xml
<logger name="AUDIT" level="INFO" additivity="false">
  <appender-ref ref="AUDIT_FILE"/>
</logger>
```

```java
private static final Logger auditLog = LoggerFactory.getLogger("AUDIT");
auditLog.info(LogMarkers.AUDIT, "order cancelled orderId={} operator={}", orderId, operatorId);
```

**若坚持用 Marker 做全局过滤**：Logback 的 `MarkerFilter` 是 **TurboFilter**，挂在全局 logger 链上——`onMismatch` 必须是 `NEUTRAL`，若写成 `DENY` 会把所有非 AUDIT 日志全部吞掉。要多 appender 分流，更稳的是按 logger 名分流，或使用 `EvaluatorFilter`（需 Janino）在每个 appender 内单独配置。

- 审计日志建议独立输出（独立文件或独立 topic/索引），不要与业务日志混在同一 console JSON 流里依赖平台二次分流；
- 结构化输出如需包含 Marker 字段：用 `StructuredLoggingJsonMembersCustomizer` 把 `event.getMarker()` 写入 JSON，或直接改用 `addKeyValue("audit.event", "ORDER_CANCELLED")` 这类字段（平台检索更通用）。

### 8.5 与 MDC / KeyValue 的分工

| 需求 | 用 Marker | 用 MDC | 用 SLF4J 2.x `addKeyValue` |
|---|---|---|---|
| 日志大类路由/过滤 | ✅ | ❌ | ❌ |
| 请求级上下文（tenantId、traceId） | ❌ | ✅（注意清理） | ❌ |
| 单条日志的临时结构化字段 | ❌ | 可用但不推荐（污染线程上下文） | ✅ |
| 平台按类别聚合/告警 | ✅（需字段化） | 视字段 | ✅ 更直接 |

> 如果日志平台只按 JSON 字段检索，Marker 的边际价值下降——建议"**Marker 管路由，KeyValue/MDC 管检索**"。

---

## 九、关键指标清单

### 9.1 设计原则

- **RED**（服务视角）：Rate（请求速率）、Errors（错误率）、Duration（耗时分布）；**USE**（资源视角）：Utilization、Saturation、Errors；
- HTTP/依赖类指标采用 OTel 语义约定（切 `open-telemetry` 后）：服务端 `http.server.request.duration`，客户端 `http.client.request.duration`，单位秒；
- 指标只放**低基数**维度：`http.request.method`、`http.response.status_code`、`http.route`（模板化）、`service.name`、`deployment.environment.name`；禁止 userId、orderId、原始 URL、异常 message 进标签；
- 每个指标定义 owner、用途、单位、标签白名单；新增指标走评审。

### 9.2 平台 / 运行时指标（应为自动）

| 类别 | 关键指标（Micrometer / OTel 名） | 关注点 |
|---|---|---|
| JVM 内存 | `jvm.memory.used`、`jvm.memory.committed`、`jvm.memory.max`（按 `area`/`id`） | 老年代使用率、容器 limit 对比、GC 后残留 |
| JVM GC | `jvm.gc.pause`（count/sum/max 或 histogram）、`jvm.gc.memory.promoted`、`jvm.gc.memory.allocated` | GC 频率与停顿 p99；频繁 Full GC |
| 线程 | `jvm.threads.live`、`jvm.threads.peak`、`jvm.threads.states`、`jvm.threads.daemon` | 线程泄漏、阻塞态线程增长 |
| 类加载 | `jvm.classes.loaded`、`jvm.classes.unloaded` | 类加载泄漏（动态代理/热部署） |
| 进程/系统 | `process.cpu.usage`、`process.uptime`、`system.cpu.usage`、`system.load.average.1m`、`disk.free`、`disk.total`、`process.files.open`、`process.files.max` | 与容器 limit 对照；文件句柄耗尽 |
| 容器 | CPU throttling、RSS、重启次数（K8s/cAdvisor 侧，不在应用内） | 应用内 JVM 指标的补充 |

### 9.3 流量与依赖指标

| 类别 | 指标 | 维度 / 备注 |
|---|---|---|
| HTTP 服务端（RED） | `http.server.request.duration`（histogram + SLO 桶） | method、route、status、error.type（新约定下 `exception` 消失）；另看 5xx 比率、p99 |
| HTTP 客户端 | `http.client.request.duration` | client.name、method、uri（模板）、status、outcome |
| 连接池 | `hikaricp.connections.active`、`idle`、`pending`、`timeout`、`acquire`、`max`、`min`；Tomcat JDBC 对应 `tomcat.jdbc.pool.*` | pending>0 或 acquire 变慢是典型饱和信号 |
| DB 调用 | 若 JDBC 观测生效：DB 耗时与错误（按 `db.system`、`db.operation.name`） | 没有则需对 JdbcTemplate/MyBatis 手动包 Observation |
| 缓存 | `cache.gets`（`result=hit/miss`）、`cache.puts`、`cache.evictions`、缓存大小 | 命中率骤降往往先于延迟告警 |
| Kafka | Producer/Consumer 客户端指标、发送/消费速率与失败、consumer lag（Micrometer 的 `KafkaConsumerMetrics` 提供 lag 类指标，名称按版本核对） | lag 持续增长 = 消费能力不足；批量监听按批处理可能掩盖单条慢 |
| 线程池 / 异步 | `executor.submitted`、`completed`、`queued`、`active`、`pool.size`、`queue.remaining` | `queued` 增长、拒绝次数是线程池耗尽信号 |
| 日志事件 | `logback.events`（按 `level`） | 按级别速率突增做辅助告警；不要用它替代业务错误率 |
| 网关 / 外部依赖 | 第三方成功率、超时率、重试次数（自埋 Counter/Timer） | 按合作方或 endpoint（受控枚举）打标签 |

### 9.4 业务指标（必须自埋，示例）

| 业务域 | 指标示例 | 类型 | 低基数标签示例 |
|---|---|---|---|
| 订单 | `biz.order.created`、`biz.order.create.duration`、`biz.order.create.failed` | Counter / Timer / Counter | channel、order.type、result |
| 支付 | `biz.payment.authorize.duration`、`biz.payment.failed` | Timer / Counter | provider、channel、error.code（受控白名单） |
| 库存 | `biz.inventory.reserve.failed` | Counter | warehouse.zone、reason（枚举） |
| 账号 | `biz.login.attempt`、`biz.login.failed` | Counter | method（password/sso）、result |
| 第三方 | `biz.partner.request.duration`、`biz.partner.failed` | Timer / Counter | partner、operation、result |
| 消息积压 | `biz.mq.backlog`（若无法从客户端拿 lag 则用日志/DB 统计） | Gauge | topic（限枚举） |

```java
// 业务指标埋点：低基数标签在注册时确定；不要在调用点拼高基数
Counter created = Counter.builder("biz.order.created")
        .description("Created orders")
        .tags(Tags.of("channel", "app", "result", "success"))
        .register(meterRegistry);
created.increment();
```

### 9.5 SLO 与告警（示例口径，阈值需按业务校准）

| 告警 | 指标条件（示例） | 级别 / 说明 |
|---|---|---|
| 错误率 | 5xx 占比 > 1% 持续 5m | 症状告警；页面/值班 |
| 延迟 | p99 `http.server.request.duration` > 800ms 持续 10m | 症状告警；按接口分组 |
| 饱和 | Hikari `pending > 0` 持续 2m；Tomcat `busy` 线程 > 80% | 资源预警 |
| GC / 内存 | 容器内存 > limit 90%；GC pause p99 > 200ms | 资源预警 |
| 业务 | 支付成功率 < 99%（5m）；订单创建失败率 > 0.5% | 业务告警，优先于技术指标 |
| 日志辅助 | `logback.events{level="error"}` 速率突增 | 辅助信号，不直接分页（先看是否有对应指标） |

### 9.6 基数护栏

- 统一 common tag：`application=${spring.application.name}`（见第四章配置）；
- URI 模板化：Boot 自动观测默认会用路由模板而非原始 URI，但自定义客户端/自建观测要显式用模板；客户端侧注意 `management.metrics.web.client.max-uri-tags` 的默认上限；
- 熔断闸：`MeterFilter.maximumAllowableTags("http.server.request.duration", "uri", 200, MeterFilter.deny())`（示意，签名以版本为准）或 OTel View `cardinalityLimit`；
- 新指标上线前：估算 `维度组合数 × 时间序列保留基数`，公开面指标禁止引用用户维度。

---

## 十、Spring Boot 生态组件是否都自带指标？

### 10.1 结论：不是"都"，分三档

| 档位 | 含义 | 判定依据 |
|---|---|---|
| **A. 开箱即用** | 依赖在 classpath 时 Boot 自动配置注册 meter / observation | 无需写代码，`/actuator/metrics` 可见 |
| **B. 需手动装配** | 库自带 binder/listener/interceptor，或依赖第三方向量，但 Boot 不自动注册（或需自己创建客户端） | 需要注册 bean / 自定义 builder / 加额外依赖 |
| **C. 需自埋** | 没有任何现成观测，只能业务代码 `Observation` / `MeterRegistry` | 业务指标、自研 SDK、特殊协议 |

### 10.2 A 档（Boot 自动配置覆盖的典型项）

| 组件 / 能力 | 自动产出（示例名称） | 条件 / 备注 |
|---|---|---|
| JVM（内存、GC、线程、类加载、Buffer） | `jvm.memory.used`、`jvm.gc.pause`、`jvm.threads.*`、`jvm.classes.*` | 自动 |
| 系统 / 进程（CPU、load、磁盘、文件句柄） | `system.cpu.usage`、`process.cpu.usage`、`disk.free`、`process.files.open` | 自动（部分依赖 OS） |
| HTTP 服务端（Servlet / WebFlux） | `http.server.requests`（旧约定）/ `http.server.request.duration`（新约定）；容器线程/连接指标 | 依赖 web starter；自动 |
| HTTP 客户端（`RestClient` / `WebClient` / `RestTemplate`） | `http.client.requests` / `http.client.request.duration` | **必须用 Boot 自动配置的 builder/bean**；`new RestClient()`/`WebClient.create()` 无观测；RestTemplate 4.2 已弃用 |
| JDBC 连接池（HikariCP、Tomcat JDBC、DBCP2） | `hikaricp.connections.*`、`tomcat.jdbc.pool.*` | 自动识别标准 pool；其他（Druid 等）不在内 |
| 缓存（Caffeine、EhCache 2、Guava、Hazelcast、JCache） | `cache.gets`、`cache.puts`、`cache.evictions`、`cache.size` | 自动绑定 CacheManager |
| 日志框架（Logback / Log4j2） | `logback.events` / `log4j2.events` | 自动 |
| Spring 管理的 `TaskExecutor` / 线程池 | `executor.submitted`、`executor.completed`、`executor.queued`、`executor.active`、`executor.pool.size` | 仅限交给 Spring 管理的 Executor |
| Kafka（Spring Kafka） | producer / consumer 客户端指标、发送与监听观测 | 需 spring-kafka；具体名称以导出为准 |
| MongoDB（Spring Data MongoDB） | 驱动命令级指标（`mongodb.driver.*` 一类） | 按依赖与版本核对 |
| Spring Integration / Spring Batch | 集成/批处理指标（`spring.integration.*` / batch 指标） | 按对应依赖与版本核对，以 `/actuator/metrics` 为准 |

> 上表是"常见自动档"而非穷举；Boot 4 将观测模块拆分为 `spring-boot-micrometer-metrics`、`-observation`、`-tracing` 等，具体生效项受模块与条件注解影响，**一律以本项目 `/actuator/metrics` 实际输出为准**。

### 10.3 B 档（需手动装配 / 额外依赖）

| 组件 | 现状 | 装配方式（思路） |
|---|---|---|
| OkHttp | Micrometer 提供 `OkHttpMetricsEventListener`，Boot 不自动挂 | 构建 `OkHttpClient` 时加 `eventListener` |
| Apache HttpClient / HttpComponents | Micrometer 提供连接池与请求指标 binder | 手动注册 binder / 用可观测 builder |
| Feign（OpenFeign） | 需 `feign-micrometer` 或 Spring Cloud OpenFeign 的观测集成 | 加依赖并注册 `Capability`/Observation |
| gRPC | Micrometer 有 `grpc` binder；或 OTel gRPC instrumentation | 按服务端/客户端分别装配 |
| Hibernate / JPA 统计 | 需开启 `hibernate.generate_statistics` 并注册 `HibernateMetrics` | 注意统计附带的运行时开销 |
| Redis / Lettuce | Lettuce 客户端提供 Micrometer 指标支持，Boot 是否自动接入随版本变化 | 验证 `/actuator/metrics` 是否出现，否则手动注册 |
| Elasticsearch / OpenSearch client | 默认无自动指标 | 自建拦截器/观测或用 OTel instrumentation |
| Druid / 自研连接池 | Boot 不识别其 MBean | 自写 `MeterBinder` 或换标准池 |
| 自建线程池、`CompletableFuture` 的 executor | 不在 Spring 管理下 → 无 `executor.*` | 包装为 bean 或手动注册 `ExecutorServiceMetrics` |
| RabbitMQ / AMQP 1.0 / Pulsar | Boot 4.2 刚引入 AMQP 1.0 与 starter 重组，Pulsar 已移交并弃用 | 按依赖核对是否自动；未自动则手动挂 listener / binder |

### 10.4 C 档（必须自建）

- 业务指标（第 9.4 节）；
- 未被框架自动观测的第三方 SDK / 自研 RPC / TCP 客户端；
- 队列积压（当客户端指标不可得时）；
- 端到端业务 SLA（如"下单到支付成功"的跨服务完成率）——需在业务侧或通过指标派生。

### 10.5 10 分钟盘点法（在测试环境执行）

```bash
# 1) 看有哪些指标（需 actuator；生产用只读账号或临时端口）
curl -s http://localhost:8080/actuator/metrics | jq -r '.names[]' | sort > metrics.txt
grep -E '^(jvm|system|process|disk|http|hikaricp|tomcat|cache|logback|executor|kafka|mongodb)' metrics.txt

# 2) 看某个指标的标签维度，确认没有高基数
curl -s http://localhost:8080/actuator/metrics/http.server.request.duration | jq '.availableTags'

# 3) 看实际值/单位（切 open-telemetry 后确认是秒）
curl -s http://localhost:8080/actuator/metrics/http.server.request.duration | jq '.measurements'

# 4) 抓一次真实请求，确认 trace 是否导出（OTLP 端点 + Collector 接收日志）
#    或临时在 Collector 加 debug exporter 观察 span
```

判定法：请求链路里每经过一层的组件（Web、HTTP client、连接池、缓存、Kafka、线程池），去 `metrics.txt` 查对应前缀；**没有就说明不在 A 档**，按 B/C 档处理。

### 10.6 与 starter-opentelemetry 的分工

- `spring-boot-starter-opentelemetry` 已带 metrics / observation / tracing 自动配置和 OTLP registry；**但 `/actuator/metrics`、`/actuator/loggers`、`/actuator/prometheus` 端点在 actuator 里**，需要时补 `spring-boot-starter-actuator`；
- Prometheus **抓取** 与 OTLP **推送** 可并存：试验/迁移期两种都开，确认指标名与单位后再决定保留哪条路径。

---

## 十一、Kubernetes 环境专项（微服务运行在 K8s 上）

> **适用前提**：微服务以 Pod 形态部署在 Kubernetes 集群。本章把第三章的"应用进程 → Collector → 后端"细化成 K8s 两层采集形态，并补齐容器化带来的身份、资源、日志、探针、停机与集群层指标问题；多集群、服务网格、托管 K8s 的差异列入 11.10。
> **证据口径**：Collector 组件与拓扑取自 OpenTelemetry 官方 Kubernetes 文档（kube-stack chart presets、kubeletstats / filelog / k8sattributes / k8s_cluster / k8s_objects、agent-to-gateway 与 loadbalancing/tail_sampling 组合）；Resource 属性合并规则取自 Spring Boot 官方 `OpenTelemetryResourceAttributes`（3.5 起，4.2 延续）；具体指标名、配置键随版本核对。

### 11.1 结论先行：K8s 改变了哪 7 件事

| # | 非 K8s 的隐含假设 | K8s 现实 | 方案动作 |
|---|---|---|---|
| 1 | 主机名 / IP 稳定，实例身份可用主机名 | Pod 名带随机后缀、IP 重建即变、滚动发布新旧版本并存 | `service.instance.id` 用 **Pod UID**（downward API）；`k8s.pod.*` 由 Collector `k8sattributes` 补全，应用不写；**Pod 名 / UID 不进指标标签**，只作下钻 |
| 2 | 应用内 JVM 指标足以判断资源健康 | 容器 limit、OOMKilled、CPU throttling、重启次数都在 kubelet/cAdvisor 与集群对象里，JVM 看不见 | 采 **kubeletstats（或 cAdvisor）+ k8s_cluster / kube-state-metrics**，做"应用 ↔ 容器"对照（11.4） |
| 3 | 一个 Collector 或单层网关即可 | 日志、节点/Pod 资源必须在节点本地采（DaemonSet）；尾采样必须看到完整 trace（Gateway） | **两层拓扑**：Agent DaemonSet + Gateway Deployment；trace 用 `loadbalancing` 按 traceID 路由（11.3） |
| 4 | 进程常驻，重启是异常事件 | 探针会摘流/重启、滚动发布会替换实例、SIGTERM 有时限后 SIGKILL | 三探针分离 + `server.shutdown=graceful` + `preStop` + `terminationGracePeriodSeconds≈45s`（11.2.4 / 11.7） |
| 5 | JVM 能看到整机内存/CPU | cgroup 限额：默认 `MaxRAMPercentage=25%`；CPU limit 触发 CFS throttling；超限是 OOMKilled（exit 137）而非 JVM OOM | 显式 `-XX:MaxRAMPercentage=60~70`、给堆外留 30–40%；CPU limit 不设或留余量；`ExitOnOutOfMemoryError`（11.2.3 / 11.6） |
| 6 | 日志写本地文件由采集器读 | 应用日志只应写 stdout/stderr，由运行时落到节点 `/var/log/pods`；节点采集器看不到容器 rootfs / emptyDir 里的文件 | stdout-only + 单行 JSON（ECS/Logstash）；节点 `filelog`/Fluent Bit 采集；AUDIT 独立文件方案按容器改造（11.5） |
| 7 | 埋点入口由团队自选 | 平台常直接开 Operator 自动注入，与 `spring-boot-starter-opentelemetry` 撞车产生双份埋点 | 两条路线**明确二选一**：starter 路线就关闭 `inject-java`；Agent 路线就去掉 starter / bridge 冲突项 |

### 11.2 应用侧：身份（Resource）、容器参数与探针配置

#### 11.2.1 Resource 属性：谁写什么

| 属性 | 示例 | 写入方 | 备注 |
|---|---|---|---|
| `service.name` | `order-service` | `spring.application.name`（默认） | 逻辑名，**不带环境后缀**（环境放 `deployment.environment.name`），否则同一服务跨环境无法聚合 |
| `service.namespace` | `trade` | yml / env | 团队或域，用于多团队聚合与权限隔离 |
| `deployment.environment.name` | `prod` / `gray` | env（Deployment / ConfigMap） | 新语义约定名，不要用旧 `deployment.environment` |
| `service.version` | `1.4.2` | env（CI 与镜像 tag 同源写入） | 发布对比、按版本看板与回滚判定 |
| `service.instance.id` | Pod UID | env（downward API `metadata.uid`） | SDK 默认是**进程随机 UUID**，每次重启都变；用 Pod UID 才能与 K8s 对象、事件、日志对齐 |
| `k8s.cluster.name` | `cn-prod-1` | env 或 Collector `resource` processor | 多集群唯一标识 |
| `k8s.pod.name` / `k8s.namespace.name` / `k8s.node.name` / `k8s.deployment.name` / `k8s.container.name` | — | **Collector `k8sattributes`**（按 Pod IP / 连接匹配后写入 Resource） | 应用手写会与 enrichment 冲突或随部署漂移；且 `k8s.*` 属于必须由平台补的拓扑维度 |

> Boot 官方 `OpenTelemetryResourceAttributes` 会合并 `OTEL_RESOURCE_ATTRIBUTES`、`OTEL_SERVICE_NAME` 与用户配置（`management.opentelemetry.resource-attributes`），**用户配置项优先于环境变量**，并以 `spring.application.name` 作为 `service.name` 默认值。因此同一个 key **不要两处都写**：随环境/发布变化的值放 env，yml 只放与部署无关的固定值。

#### 11.2.2 Deployment 关键片段（可直接改写）

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: order-service
  labels:
    app.kubernetes.io/name: order-service
    app.kubernetes.io/version: "1.4.2"
    team: trade
spec:
  replicas: 3
  strategy:
    rollingUpdate: { maxUnavailable: 0, maxSurge: 1 }   # 发布期容量不缩水
  template:
    metadata:
      labels:
        app.kubernetes.io/name: order-service
        app.kubernetes.io/version: "1.4.2"
        team: trade
    spec:
      terminationGracePeriodSeconds: 45
      containers:
        - name: app
          image: registry.example.com/trade/order-service:1.4.2
          ports:
            - { containerPort: 8080, name: http }
          env:
            - name: POD_UID
              valueFrom: { fieldRef: { fieldPath: metadata.uid } }
            - name: POD_NAME
              valueFrom: { fieldRef: { fieldPath: metadata.name } }
            - name: NODE_NAME
              valueFrom: { fieldRef: { fieldPath: spec.nodeName } }
            - name: SERVICE_VERSION
              value: "1.4.2"                       # 与镜像 tag 同一流水线写入
            - name: DEPLOY_ENV
              value: "prod"
            - name: OTEL_RESOURCE_ATTRIBUTES      # $(VAR) 由 K8s 展开，变量须定义在其前
              value: "service.instance.id=$(POD_UID),service.version=$(SERVICE_VERSION),deployment.environment.name=$(DEPLOY_ENV),k8s.cluster.name=cn-prod-1"
            - name: MANAGEMENT_OPENTELEMETRY_OTLP_ENDPOINT
              value: "http://otel-agent.observability.svc.cluster.local:4318"
            - name: JAVA_TOOL_OPTIONS
              value: "-XX:MaxRAMPercentage=65 -XX:+ExitOnOutOfMemoryError"
          resources:
            requests: { cpu: "1", memory: "4Gi" }
            limits:   { memory: "4Gi" }            # CPU limit 策略见 11.6
          startupProbe:
            httpGet: { path: /actuator/health/liveness, port: 8080 }
            periodSeconds: 5
            failureThreshold: 24                   # 覆盖最长冷启动 120s
          readinessProbe:
            httpGet: { path: /actuator/health/readiness, port: 8080 }
            periodSeconds: 5
            failureThreshold: 3
          livenessProbe:
            httpGet: { path: /actuator/health/liveness, port: 8080 }
            periodSeconds: 10
            timeoutSeconds: 2
            failureThreshold: 6                    # 至少连续失败 60s 才重启
          lifecycle:
            preStop:
              exec: { command: ["sh", "-c", "sleep 5"] }   # 等 Endpoint 摘除传播
```

要点：

- `OTEL_RESOURCE_ATTRIBUTES` 的值里 `$(POD_UID)` 等引用**只能引用它前面已定义的 env**；顺序别乱。
- **不要给 Controller 或业务代码再注入 `k8s.pod.name`**：由 `k8sattributes` 统一补；若确实需要（未部署 Collector enrichment 的过渡期）才用 downward API 注入，并接受与 enrichment 二选一。
- `SERVICE_VERSION` 与镜像 tag 必须同一流水线生成；手改 yml 打错版本会让发布对比、回滚判断失真。
- 可把 actuator 放在独立管理端口（`management.server.port`）便于 NetworkPolicy 与探针隔离，但**不改变探针请求会产生观测噪声**这一事实（见 11.2.4）。
- 探针请求不要打到业务端口路径之外的自定义接口——统一用 Boot 的 `liveness` / `readiness` 组，避免自写健康接口与生命周期状态脱节。

#### 11.2.3 容器内 JVM 参数

| 参数 / 项 | 建议 | 说明 |
|---|---|---|
| `-XX:MaxRAMPercentage` | **60–70** | **默认只有 25%**（4Gi limit 默认堆约 1Gi，很多人以为已给足）；余下 30–40% 留给 Metaspace、CodeCache、线程栈、DirectBuffer、GC 结构、JVM 自身 |
| `-XX:+ExitOnOutOfMemoryError` | 开启 | JVM 级 OOM 后快速退出由 K8s 重启，好于僵死；容器里重启是正常恢复手段 |
| `-XX:+HeapDumpOnOutOfMemoryError` / `-XX:HeapDumpPath=/var/dump` | **仅排障临时开** | 大堆 dump 慢且占空间，可能在 `terminationGracePeriodSeconds` 内写不完就被 SIGKILL；写进 `emptyDir{sizeLimit}` 还可能触发驱逐。要用就挂独立卷并评估耗时 |
| `-XX:+UseContainerSupport` | 不用写（默认开） | JDK 25 默认容器感知，`Runtime.availableProcessors()` 与默认堆上限按 limit 计算 |
| `-XX:ActiveProcessorCount` | 不要用来"掩盖" limit 过小 | limit 1.5 核时 JDK 可能按 1 个 CPU 计算；根因是 CPU limit 设置，去改 limit（11.6） |
| GC 选择 | 默认 G1；大堆低延迟再评估 ZGC | ZGC 并发线程吃 CPU，在 CPU limit 紧的容器里必须先压测；不要为"尝鲜"切换 |
| 虚拟线程（若开启） | 重新评估堆预算与 CPU limit | 虚拟线程栈在**堆**里，`jvm.threads.*` **看不到虚拟线程数**（不能拿它判断虚拟线程泄漏）；carrier 线程数默认 = 可用处理器数（受 CPU limit 约束），CPU 密集无收益；JDK 24+（JEP 491）已解决 `synchronized` 固定 carrier 的问题；仍禁用 `InheritableThreadLocal`（第 2 章） |
| `-XX:NativeMemoryTracking=summary` | 排障时临时开 | 配合 `jcmd <pid> VM.native_memory summary` 定位堆外（Direct、线程、Metaspace）增长；有约 5–10% 开销，不宜常驻 |
| JFR | 按需 `jcmd JFR.start` 或启动参数 | 容器内输出到 emptyDir / PVC，注意文件大小与退出前是否落盘；优于 OTel Profiles（仍是 alpha） |

#### 11.2.4 探针与健康端点（与观测互相影响）

```yaml
# application.yml 增量（K8s profile；与第四章合并）
server:
  shutdown: graceful
spring:
  lifecycle:
    timeout-per-shutdown-phase: 25s
management:
  endpoint:
    health:
      probes:
        enabled: true        # 本地/测试抹平与 K8s 的差异
      show-details: never    # 不在探针响应暴露组件与版本细节
      group:
        readiness:
          include: readinessState   # 默认只含 readinessState；不建议把弱依赖放进来
```

- Spring Boot 在检测到 Kubernetes 环境（存在 `KUBERNETES_SERVICE_HOST` 等）时默认启用 `liveness` / `readiness` 组，非 K8s（本地、CI）默认不开 → **显式写上**避免环境差异。
- **liveness 绝不能包含外部依赖健康检查**：DB/下游抖动 → 所有副本同时重启 → 雪崩式故障。依赖检查放 readiness（且只放真正决定"此刻能不能接流量"的强依赖），或干脆只保留 `readinessState`。
- 探针阈值见 11.2.2 与 11.7；核心原则：**startup 宽松覆盖冷启动，liveness 宽松且只看自身，readiness 灵敏但只摘流**。
- **探针与抓取噪声**：kubelet 每 5–10 秒请求探针，`/actuator/prometheus` 每次抓取也是一次 HTTP 请求 → 会被 HTTP 服务端观测记成 span 和 RED 指标，稀释真实请求口径。处理：在应用侧用 `ObservationRegistry` 的 `ObservationPredicate`（或 `MeterFilter`）按路径/observation 名跳过 `/actuator/health*`、`/actuator/prometheus`；或 Collector `filter` processor 兜底丢弃。**优先在源头过滤**（Collector 过滤时 span 仍已生成，成本已发生；且目前探针 span 都是独立 root span，丢掉不影响业务 trace 树）。
- 探针失败、重启、OOMKilled 的根因要看 **K8s Events / kubelet 侧信号**（11.4），不要指望应用 ERROR 日志（进程被 SIGKILL 时来不及写）。

### 11.3 Collector 的 K8s 形态：Agent DaemonSet + Gateway Deployment

#### 11.3.1 为什么必须两层

```
应用 Pod ──OTLP 4317/4318──▶ 节点 DaemonSet Agent（每节点 1 个）
                              otlp receiver
                              k8sattributes（补 k8s.pod/namespace/node/deployment）
                              filelog（/var/log/pods，采 stdout 日志）
                              kubeletstats :10250（节点/Pod/容器资源）
                              filter（去探针噪声、脱敏）
                                ├─ traces ──loadbalancing(routing_key: traceID)──▶ Gateway Deployment（2+ 副本，headless Service）
                                ├─ metrics ───────────────────────────────────────▶ Gateway（或直达 remote write）
                                └─ logs ──────────────────────────────────────────▶ Gateway / 日志后端
                              Gateway：otlp receiver → memory_limiter → tail_sampling → [spanmetrics] → batch → 后端
```

- **按节点采的东西必须 DaemonSet**：`kubeletstats`（只能看所在节点 kubelet）、`filelog`（只能读所在节点 `/var/log/pods`）、`hostmetrics`。同一节点跑两份就重复采集。
- **尾采样与派生指标必须在 Gateway**：`tail_sampling` 要拿到一条 trace 的**全部** span 才能判断错误/慢；span 分散在多个节点、多个服务 Pod，Agent 本地看到的是残片 → 决策错误、`spanmetrics` 重复计数。
- **多副本 Gateway 必须按 traceID 路由**：Agent 的 `loadbalancing` exporter 设 `routing_key: traceID`，resolver 指向 Gateway 的 **headless Service**（`clusterIP: None`）以解析到每个 Pod IP；不要用普通 ClusterIP 轮询，否则同一条 trace 的 span 被分到不同 Gateway 副本。
- **集群级组件必须单写者**：`k8s_cluster` receiver、`k8s_objects` receiver、Prometheus receiver 抓集群组件，只能一个副本产出（leader election 或独立单副本 Deployment），否则指标翻倍。OTel 官方 `opentelemetry-kube-stack` chart 的 presets（`kubernetesAttributes`、`kubeletMetrics`、`hostMetrics`、`clusterMetrics`、`logsCollection`、`kubernetesEvents`）已处理 RBAC、卷挂载与 leader election，**推荐从它起步**而不是手拼所有 YAML。
- **应用只认识本节点 Agent**：给 Agent 的 Service 配 `internalTrafficPolicy: Local`（或每节点 hostPort），应用的 `OTLP endpoint` 指向该 Service；请求落在同节点 Agent，链路最短、便于 `k8sattributes` 按连接匹配 Pod，也避免跨节点流量。
- **Agent 要覆盖所有节点**：DaemonSet 默认不调度到带 taint 的节点（master、GPU、spot 专用池）；按需加 `tolerations`，否则这些节点上的 Pod 是**采集盲区**。
- 托管 K8s 若不支持 DaemonSet（如 Fargate / 部分 Serverless 节点）才考虑 sidecar；常规节点不要默认 sidecar（采集器数量随 Pod 数线性膨胀）。

#### 11.3.2 Agent（DaemonSet）配置骨架

```yaml
# ConfigMap 片段（示意；字段随 Collector 版本核对）
receivers:
  otlp:
    protocols:
      grpc: { endpoint: 0.0.0.0:4317 }
      http: { endpoint: 0.0.0.0:4318 }
  kubeletstats:
    collection_interval: 20s
    auth_type: serviceAccount
    endpoint: "https://${env:K8S_NODE_NAME}:10250"   # env 由 downward API 注入 spec.nodeName
    insecure_skip_verify: true                       # 生产可挂节点 CA 校验
    metric_groups: [node, pod, container]
  filelog:
    include: [/var/log/pods/*/*/*.log]
    exclude: [/var/log/pods/observability_*/*/*.log] # 排除采集器自身日志
    start_at: end
    include_file_path: true
    storage: file_storage                            # checkpoint，防重启重复/丢尾
    operators:
      - type: container
        id: container-parser

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 400
    spike_limit_mib: 100
  k8sattributes:
    auth_type: serviceAccount
    extract:
      metadata:
        - k8s.namespace.name
        - k8s.pod.name
        - k8s.pod.uid
        - k8s.node.name
        - k8s.deployment.name
        - k8s.container.name
      labels:
        - { key: app.kubernetes.io/name, tag_name: app }
        - { key: team, tag_name: team }
    pod_association:
      - [{ from: resource_attribute, name: k8s.pod.ip }]
      - [{ from: connection }]
  filter/drop-probe-noise:
    error_mode: ignore
    traces:
      span:
        - 'IsMatch(name, "GET /actuator/health.*")'

exporters:
  loadbalancing:
    routing_key: traceID
    protocol: { otlp: { tls: { insecure: true } } }
    resolver:
      dns: { hostname: otel-gateway.observability.svc.cluster.local }   # headless Service
  otlphttp/metrics:
    endpoint: "http://otel-gateway.observability.svc.cluster.local:4318"
  otlphttp/logs:
    endpoint: "http://otel-gateway.observability.svc.cluster.local:4318"

extensions:
  file_storage: { directory: /var/lib/otelcol/file_storage }
  health_check:  { endpoint: 0.0.0.0:13133 }

service:
  telemetry:
    metrics: { address: 0.0.0.0:8888 }   # Collector 自身指标，必须接入监控
  pipelines:
    traces:
      receivers: [otlp]
      processors: [memory_limiter, k8sattributes, filter/drop-probe-noise]
      exporters: [loadbalancing]
    metrics:
      receivers: [kubeletstats, otlp]
      processors: [memory_limiter, k8sattributes]
      exporters: [otlphttp/metrics]
    logs:
      receivers: [filelog, otlp]
      processors: [memory_limiter, k8sattributes]
      exporters: [otlphttp/logs]
```

配套清单要点：

- 挂载：`hostPath /var/log/pods`（只读）、`hostPath /var/lib/otelcol`（`file_storage` checkpoint，DaemonSet Pod 重建不重读/不丢尾）、节点 CA 或 `insecure_skip_verify`。
- downstream 的 `otlphttp/metrics|logs` 是否也发 Gateway 由你决定：**traces 必须按 traceID 去 Gateway**；metrics 与 logs 可直达 Gateway 的同一 Service（普通 ClusterIP 即可，不需要 trace 亲和）。
- RBAC 最小集（Agent）：

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: otel-agent }
rules:
  - apiGroups: [""]
    resources: ["pods", "namespaces", "nodes", "nodes/stats"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["apps"]
    resources: ["replicasets"]
    verbs: ["get", "list", "watch"]
```

（`k8s_cluster`、`k8s_objects`、Prometheus 服务发现另需 `events`、`deployments`、`services`、`endpoints` 等，按 receiver 文档补；用 Operator/Chart 会自动生成。）

#### 11.3.3 Gateway（Deployment）配置骨架

```yaml
receivers:
  otlp:
    protocols:
      grpc: { endpoint: 0.0.0.0:4317 }
      http: { endpoint: 0.0.0.0:4318 }

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 1400          # 约为容器 memory limit 的 70–80%
    spike_limit_mib: 350
  k8sattributes: {}          # Agent 已补全时可省略；多集群汇聚时在这层统一补
  tail_sampling:
    decision_wait: 15s       # ≥ 主要业务链路 P99 时长的显著部分，避免早判
    num_traces: 200000       # 与 expected_new_traces_per_sec × decision_wait 匹配
    expected_new_traces_per_sec: 5000
    policies:
      - { name: errors, type: status_code, status_code: { status_codes: [ERROR] } }
      - { name: slow,   type: latency,     latency: { threshold_ms: 800 } }
      - { name: baseline, type: probabilistic, probabilistic: { sampling_percentage: 10 } }
  batch: {}

connectors:
  spanmetrics:              # 可选：只为没有 SDK 埋点的服务派生 RED，避免与 9.3 的应用指标双算
    histogram: { buckets: [10ms, 50ms, 100ms, 500ms, 1s, 2s, 5s] }

exporters:
  otlp/tempo:
    endpoint: tempo:4317
    tls: { insecure: true }
  prometheusremotewrite:
    endpoint: "http://prometheus:9090/api/v1/write"
    # resource_to_telemetry_conversion 保持 false（默认）：否则 k8s.pod.name/uid 会变成指标标签 → 时序爆炸
  otlphttp/loki:
    endpoint: "http://loki:3100/otlp"

extensions:
  health_check: { endpoint: 0.0.0.0:13133 }

service:
  telemetry:
    metrics: { address: 0.0.0.0:8888 }
  pipelines:
    traces:
      receivers: [otlp]
      processors: [memory_limiter, tail_sampling, batch]
      exporters: [otlp/tempo]
    metrics:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [prometheusremotewrite]
    logs:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [otlphttp/loki]
```

- Gateway 部署：`kind: Deployment` + **headless Service**（`clusterIP: None`），readiness/liveness 走 `:13133/health` 或 Collector 自身健康端点；每副本 `resources.limits.memory` 必须设置，且 `memory_limiter.limit_mib` 低于容器 limit（留 GC/GC 结构余量），必要时设 `GOMEMLIMIT`。
- **HPA 与尾采样**：扩缩容瞬间，新副本接管/释放 trace，`decision_wait` 窗口内的少量 trace 会不完整。缓解：Gateway 设最小副本 ≥2、HPA 基于 CPU/内存并留缓冲、避免大促/发布同时抖动；或短期先固定副本数并靠纵向扩容。把 `otelcol_processor_tail_sampling_*` 指标接入看板，观察早判/丢弃。
- `tail_sampling` 与 `spanmetrics` 的维度不含高基数业务属性；`spanmetrics` 一旦与 Micrometer 应用指标同时入同一后端，RPS 会翻倍——**二选一**。
- 采集器自身是单点盲区源：`health_check` 失败、`otelcol_exporter_queue_size` 逼近容量、`otelcol_exporter_send_failed_*` > 0、`otelcol_receiver_refused_*` > 0（说明 `memory_limiter` 在丢数据）都必须告警（11.4.3）。
- 若已运行 **kube-prometheus-stack**：K8s 组件指标（kubelet/cAdvisor、kube-state-metrics）由 Prometheus Operator 抓，应用侧走 OTLP → Collector → remote write 进同一个 Prometheus/Mimir，**不要 kubeletstats 与 Prometheus kubelet 抓取双写**；全新集群可全走 OTel（kubeletstats + k8s_cluster + k8s_objects），少维护一套组件。

### 11.4 应用指标 ↔ 容器指标对照，与 K8s 层告警

#### 11.4.1 采集分工

| 类别 | 来源 | 指标示例（名字随版本核对） |
|---|---|---|
| Pod / 对象状态 | `k8s_cluster` receiver（OTel 原生）或 kube-state-metrics（Prom） | OTel：`k8s.pod.phase`、`k8s.container.restarts`、`k8s.deployment.available`、`k8s.deployment.desired`、`k8s.node.condition_ready`、`k8s.pod.status_reason`、`k8s.container.status.reason`；Prom：`kube_pod_status_phase`、`kube_pod_container_status_restarts_total`、`kube_pod_container_status_last_terminated_reason`、`kube_pod_container_status_last_terminated_timestamp`、`kube_deployment_status_replicas_available`、`kube_node_status_condition` |
| 节点 / Pod / 容器资源 | `kubeletstats` receiver（OTel）或 cAdvisor / kubelet（Prom） | OTel：`k8s.node.cpu.usage`、`k8s.node.memory.working_set`、`k8s.pod.cpu.usage`、`k8s.pod.memory.working_set`、`k8s.container.*`（及 `*_limit_utilization` 类）；Prom：`container_cpu_usage_seconds_total`、`container_memory_working_set_bytes`、`container_spec_memory_limit_bytes`、`container_cpu_cfs_throttled_periods_total`、`container_cpu_cfs_periods_total`、`container_oom_events_total` |
| K8s 事件 | `k8s_objects` receiver（kubernetesEvents）或平台事件采集 | OOMKilled、探针失败、调度失败、卷挂载失败、驱逐 —— **指标缺口的解释常常在这里** |
| 应用侧 | 第九章清单 | `http.server.request.duration`、`jvm.*`、`hikaricp.*`、`logback.events`、业务指标 |
| 采集器自身 | Collector internal metrics + health_check | 见 11.3.3 |

> 注意：**CPU throttling 指标（`container_cpu_cfs_throttled_*`）在 cAdvisor/Prometheus 侧成熟；`kubeletstats` 的默认指标集是否包含它随版本不同**，落地前在测试集群 `curl :8888/metrics` 或到后端查一次，没有就用 cAdvisor 路径补齐。

#### 11.4.2 三组必须做的"对照"

1. **内存**：`container_memory_working_set_bytes / container_spec_memory_limit_bytes` 与 `jvm.memory.used` 同图看。差值 = 堆外（Metaspace、DirectBuffer、线程栈、native）。working set 逼近 limit 而堆不高 → 查堆外（NMT / JFR）或线程/DNS 泄漏，而不是盲目调大堆。
2. **CPU**：应用 `process.cpu.usage` 与 `container_cpu_usage_seconds_total` 对不上是正常的（后者含 JIT 编译、GC、JVM 内其他线程）；同时看节流比例。
3. **重启**：`k8s.container.restarts` / `kube_pod_container_status_restarts_total` 增量 + `last_terminated_reason=OOMKilled`（exit 137）↔ 应用侧日志断层、trace 断尾、counter 归零/阶跃（PromQL `rate`/`increase` 会处理 counter 重置，但看板要标注发布/重启窗口）。

#### 11.4.3 K8s 层告警（示例口径，阈值按业务校准）

```promql
# 1) CPU 节流比例（>25% 且持续 → p99 抖动的常见根因）
sum by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="trade",container!=""}[5m]))
/
sum by (pod) (rate(container_cpu_cfs_periods_total{namespace="trade",container!=""}[5m]))

# 2) 容器内存接近 limit（OOMKilled 前兆；limit=0 表示未设 limit，需排除）
container_memory_working_set_bytes{namespace="trade",container!=""}
/
(container_spec_memory_limit_bytes{namespace="trade",container!=""} > 0)

# 3) 重启增量（排除发布窗口：按 pod 创建时间过滤或忽略新 Pod）
increase(kube_pod_container_status_restarts_total{namespace="trade"}[30m]) > 2

# 4) 最近 30 分钟内发生过 OOMKilled（kube-state-metrics 版本支持该指标时）
(kube_pod_container_status_last_terminated_reason{namespace="trade",reason="OOMKilled"} == 1)
and on (namespace, pod, container)
((time() - kube_pod_container_status_last_terminated_timestamp{namespace="trade",container!=""}) < 1800)

# 5) 可用副本不足
kube_deployment_status_replicas_available{namespace="trade"}
< kube_deployment_spec_replicas{namespace="trade"}
```

| 告警 | 条件（示例） | 级别 / 说明 |
|---|---|---|
| 容器 OOMKilled | 最近 30 分钟内 `last_terminated_reason=OOMKilled`（或 `k8s.container.status.reason` 等价项） | P1，附 Pod 内存曲线与 limit 对照 |
| 频繁重启 | `increase(restarts[30m]) > 2`，排除滚动发布窗口 | P1，CrashLoopBackOff 单独一条 |
| 内存逼近 limit | working set / limit > 90% 持续 5m | P1（OOM 前兆） |
| CPU 节流 | 节流比例 > 25% 持续 10m，且用量接近 limit | P2（调限流/看 GC 与线程） |
| 副本不足 | available < spec 持续 2m | P1 |
| 卡在 Pending / 拉镜像失败 | `kube_pod_status_phase{phase="Pending"}` 持续 5m；`waiting_reason` 为 ImagePullBackOff 等 | P1/P2 |
| 节点压力 | 磁盘可用 < 15%、inode > 85%、MemoryPressure=True | P2 |
| HPA 打满 | `kube_horizontalpodautoscaler_status_current_replicas >= spec_max_replicas` 持续 10m | P2（容量问题，不一定故障） |
| 采集器不健康 | `otelcol_exporter_queue_size` 逼近容量、`otelcol_exporter_send_failed_*` 增长、`otelcol_receiver_refused_*` > 0、health_check 失败 | P2（**盲区预警**，优先修采集器） |

### 11.5 日志在 K8s 里怎么采、怎么带上下文

#### 11.5.1 日志链路事实

1. 应用只写 **stdout / stderr**（Logback `ConsoleAppender`），不写业务文件；
2. 容器运行时把它落到节点文件：`/var/log/pods/<namespace>_<pod>_<uid>/<container>/N.log`（CRI 格式：时间戳 + stream + tag + 内容），由 kubelet 轮转（`containerLogMaxSize` 默认 10Mi、`containerLogMaxFiles` 默认 5）；
3. 节点上的采集器（OpenTelemetry `filelog` receiver / Fluent Bit / Alloy / Vector）通过 hostPath 读取、补 K8s 元数据、送到 Loki / ES / 日志服务；
4. **应用写容器 rootfs 或 `emptyDir` 的文件默认不会被节点采集器看到**（除非另挂卷 + sidecar / 专用配置）；而且写 rootfs 计入节点磁盘用量，可能触发驱逐。

#### 11.5.2 落地要点

- **单行 JSON 是 K8s 下最重要的日志配置**：Boot 4.2 `logging.structured.format.console: ecs`（或 `logstash`/`gelf`）输出一行一条 JSON，异常堆栈整体进 `error.stack_trace` 字段 → **从根上消除多行堆栈被拆散**。若仍输出文本堆栈，采集器必须开多行合并（Fluent Bit `multiline.parser`、filelog `multiline`），否则每个 `\tat ...` 都是一条日志；两者选一，不要依赖正则逐行猜。
- **filelog / 采集器配置细节**：
  - `storage: file_storage` + hostPath checkpoint 目录：采集器 Pod 重启后不重读旧日志、不丢尾部 offset（11.3.2 已配）；没有 checkpoint 的 Agent 重启后要么重复发、要么漏行。
  - `include: /var/log/pods/*/*/*.log` 并排除采集器自身；`start_at: end` 避免首次启动回灌节点上全部历史日志（几十 GB）。
  - `container` operator 解析 CRI 时间与 stream；`include_file_path` 便于定位。
  - 若走 OTel Logs appender 直发（路径 C），必须从 filelog 排除该应用容器 —— 与第 10 条反模式同一问题。
- **字段规范（平台侧）**：

| 来源 | 字段 | 要求 |
|---|---|---|
| 应用 JSON | `@timestamp`、`log.level`、`message`、`log.logger`、`error.stack_trace`、`service.name`、`service.version`、`deployment.environment.name`、`trace.id`（或 `traceId`，全公司统一一种）、`span.id` | 由 Boot 结构化编码器 + MDC 产出；MDC 改键需同步改解析（第 4/6 章） |
| 采集器补充 | `k8s.namespace.name`、`k8s.pod.name`、`k8s.container.name`、`k8s.node.name`、`k8s.pod.uid`、Pod labels（`app.kubernetes.io/name`、`team`） | 由 k8sattributes / K8s filter 补；Pod 名只作筛选，**不作聚合主键** |
| 平台存储 | Loki：label 只放**低基数**（namespace、app、env、level）；`trace_id` 放 structured metadata 或行内字段；ES：data stream 按 `service.name`+`env`，`trace.id` 映射 keyword | **禁止把 `pod_name`、`trace_id`、`user_id` 做 Loki label / 索引标签**（每个 traceId 一条新流/新索引 = 爆炸） |

- **与 Trace 关联**：第 6 章的 MDC 路径在 K8s 完全适用（`traceId` 一律由应用输出，不靠采集器拼）；日志平台配 trace 跳转（Tempo/Jaeger）。网关/服务网格也在链路上时，统一传播头并用同一 `trace.id` 命名。
- **AUDIT / 合规日志（对接第八章）**：容器无持久本地盘，第八章"独立文件 + `additivity=false`"需要按容器改造，三选一：
  1. **独立 logger 写 stdout**，输出固定 JSON 字段（如 `log.type=audit` 或把 Marker 字段化），节点采集器按字段路由到独立索引/只增不删存储（最常用，审计行天然进入节点采集管道）；
  2. **OTel Logs appender 直发** Collector 的独立 logs pipeline（此时该容器的 stdout 必须不被 filelog 二次采集，否则双发）；
  3. 必须落文件：挂 PVC（持久卷）由 sidecar 或专用采集器发送（成本最高）。
  **不要依赖 `emptyDir`（Pod 删除即丢）或节点轮转文件（很快被覆盖）；审计日志留存期需与合规确认。**
- **反压与成本**：容器 stdout 是管道，节点磁盘写满或采集器卡住会反压应用线程（阻塞日志写 → 请求变慢）；因此禁止高频大 JSON 打日志、禁止请求级 DEBUG 常开；对日志量大的服务设每日预算，并用 `logback.events` 级别速率 + 采集器 dropped/queue 指标监控采集侧丢失。

### 11.6 资源边界：requests / limits 策略与 JVM 的对应

| 资源 | 建议 | 理由 |
|---|---|---|
| **memory** | `requests = limits`（Guaranteed 内存）；值 = 实测 working set P99 + 30% 余量 | limit 是硬上限，设了才防单 Pod 打爆节点；request=limit 的 Pod 在节点内存紧张时优先保留，减少被驱逐概率；值需结合 §11.2.3 的堆占比反推（堆 = limit × 60–70%） |
| **cpu** | `requests` = 稳态用量；**`limits` 不设，或设 ≥ 2–3× request** | CPU 可压缩；硬 limit 造成 CFS quota 用尽 → 线程被节流，GC/唤醒/网络处理全部延后，表现是"平均 CPU 不高但 p99 抖动、偶发超时"。用 requests 控制调度密度，用节点容量规划保底；必须设 limit 时用 11.4.3 的节流告警兜底 |
| **ephemeral-storage** | 有临时文件/堆转储/本地缓存时设 requests + limits | 防写爆节点磁盘触发驱逐；没限额时异常日志/转储可能把节点拖垮 |

- 内存组成核对：`堆（MaxRAMPercentage×limit） + Metaspace（256–512Mi，动态类/代理多时更高） + DirectBuffer（Netty/HTTP client/压缩；注意 Netty 直接内存上限默认跟随最大堆，需显式评估） + 线程栈（平台线程 1MB × 线程数；虚拟线程栈在堆） + CodeCache + JVM 自身` ≤ limit。**永远不要把 `-Xmx` 设成等于 limit。**
- 超卖与隔离：cgroup v2 下 JDK 25 原生支持；节点上 `stat -fc %T /sys/fs/cgroup` 确认 `cgroup2fs`（K8s 1.25+ 默认）；cgroup v1 节点 JDK 仍兼容但 CPU/内存统计口径需核对。
- 这些资源的直接观测信号就是 11.4 的容器指标；应用内 `system.cpu.usage` / `jvm.memory.max` **不能替代**容器侧指标（前者是整机/进程视角，后者才是 cgroup 视角）。
- 与发布联动：滚动发布 `maxUnavailable: 0, maxSurge: 1`（或按容量放大），HPA `minReplicas ≥ 2` 且避免与发布同时触发扩容，减少容量抖动被误判成性能退化。

### 11.7 探针、优雅停机与 Trace 完整性

停机时序（一次 `kubectl delete pod` / 滚动发布 / 缩容）：

1. Pod 进入 Terminating，EndpointSlice 异步移除该 Pod（kube-proxy、Ingress、网关各自 watch，存在**传播延迟**）；
2. kubelet 执行 `preStop`（`sleep 5`，等摘流传播完成）；
3. kubelet 发 **SIGTERM** → JVM 关闭钩子 → Spring 上下文关闭：
   - `server.shutdown=graceful`：Tomcat 停止接新请求、处理在途请求（≤ `spring.lifecycle.timeout-per-shutdown-phase`）；
   - `AvailabilityState` 变 REFUSING_TRAFFIC，readiness 探针先行失败（双保险）；
   - Micrometer/OTel SDK 与 meter registry 关闭并 flush —— **必须实测最后一笔 span/指标是否发出**：不同 exporter/registry 的关闭刷新行为不同（异步导出器、step 聚合窗口），关键一次性业务指标不要只押在停机瞬间上报；
4. 超过 `terminationGracePeriodSeconds` → **SIGKILL**，未 flush 的 span / 日志直接丢 → trace 表现为断尾、缺叶子 span。

参数联动：

- `terminationGracePeriodSeconds ≥ preStop(5s) + timeout-per-shutdown-phase(25s) + flush 余量(5s) + 缓冲` ≈ **45s**（默认 30s 在"preStop 5 + graceful 25"下不够）；
- 若在途请求超时可能超过 25s，调大 `timeout-per-shutdown-phase` 并同步调大 grace，或接受这部分请求被中断并确认业务可重试；
- `preStop` 用 `sleep` 还是调 `/actuator/shutdown`：Boot 的 graceful 已由 SIGTERM 触发，`preStop sleep` 只负责"等摘流"，最简单可靠；不要指望 preStop 里的 curl 一定成功（依赖应用自身线程状态）。
- 停机/重启的观测约定：重启后 counter 归零（PromQL `rate`/`increase` 自动处理重置，但看板要标出重启时间线）；发布窗口内 5xx 应为 0、trace 断尾率应不升高——这是 11.9 必须演练验收的两项。

### 11.8 K8s 场景反模式（补充第十三章）

| # | 反模式 | 现象 | 处置 |
|---|---|---|---|
| K1 | 用 Pod 名 / Pod UID / Pod IP 当指标标签，或看板按 Pod 聚合 | HPA 扩容、滚动发布 → 时间序列爆炸、看板抖动、成本飙升 | 指标只按 service / deployment / version / 环境聚合；Pod 级只在排障时即时查询（PromQL 不下沉到长期存储） |
| K2 | `prometheusremotewrite` 开 `resource_to_telemetry_conversion: true` 且保留 `k8s.pod.name/uid` | 每条指标 × Pod 数 → 基数灾难 | 保持关闭（默认）；必须开时先 `transform` 删掉 Pod 级高基数资源属性 |
| K3 | 在 DaemonSet Agent 上做 `tail_sampling` / `spanmetrics` | 同 trace span 分散在各节点 → 采样看到残缺 trace（错误/慢判断漏掉）、spanmetrics 重复计数 | 尾采样与派生指标集中 Gateway；Agent 只做 `loadbalancing(routing_key: traceID)` |
| K4 | 多副本 Gateway 挂普通 ClusterIP 轮询 + 尾采样 | 同一条 trace 的 span 被切到不同副本 → 采样决策错、trace 不完整 | headless Service + Agent 侧 `loadbalancing` 按 traceID 路由 |
| K5 | 集群级 receiver（`k8s_cluster`/`k8s_objects`/Prometheus 抓取）多副本 | 指标翻倍、重复告警 | 单写者 + leader election，或拆到独立单副本 Deployment |
| K6 | Operator 自动注入 Java Agent + 应用已有 `spring-boot-starter-opentelemetry` | 双份 span、指标翻倍、trace 重复 | 二选一：starter 路线关闭 `instrumentation.opentelemetry.io/inject-java`；Agent 路线移除 starter 相关依赖 |
| K7 | 所有 Pod 注入 sidecar Collector | 采集器数量随 Pod 数线性膨胀、每 sidecar 看不到完整 trace、资源翻倍 | 常规节点一律 DaemonSet；仅 Serverless/Fargate 或强隔离需求才 sidecar |
| K8 | liveness 探测里包含 DB/第三方依赖检查，或超时/阈值过短 | 依赖抖动 → 全副本同时重启 → 雪崩；冷启动被误杀 | liveness 只看自身状态且阈值宽松；依赖检查只进 readiness；必须配 startupProbe |
| K9 | 应用写本地文件（rootfs / emptyDir）日志等采集器来收 | 节点采集器看不到、日志丢失；写 rootfs 还可能触发磁盘驱逐 | stdout-only；必须文件则挂持久卷 + sidecar 采集 |
| K10 | 把 `pod_name` / `trace_id` 做成 Loki label 或 ES 索引标签 | 流/索引数量爆炸、写入失败 | 低基数 label + 行内字段 / structured metadata；ES 用 data stream |
| K11 | 只部署 Agent 没部署 Gateway，或只开 10% 入口采样无尾采样 | 错误 trace 全丢（第 3 条风险的 K8s 变体） | Gateway 必须有 `tail_sampling`，错误/慢保底（11.3.3） |
| K12 | Collector 不设 `memory_limiter` 与容器 limit | 流量高峰 Collector 自身 OOMKilled → 全链路监控盲区 | `memory_limiter` < limit×0.8；给 Collector 自己也建告警（11.4.3） |
| K13 | 只看应用指标，不看 kubeletstats / 重启 / OOMKilled | 把容器 OOM 或 throttling 误判为"应用代码慢"；重启当成普通发布 | 双源对照看板（11.4.2）；OOMKilled 单独告警 |
| K14 | 停机窗口过短（默认 30s）、无 preStop、不验证 flush | 发布/缩容期间 trace 断尾、尾段日志与指标丢失 | 按 11.7 参数联动并演练；监控断尾率 |
| K15 | 探针/抓取流量不降噪 | `/actuator/health*` 的 span/指标稀释真实 RED 口径、噪声占 span 配额 | 源头 `ObservationPredicate`/`MeterFilter` 过滤，Collector `filter` 兜底 |

### 11.9 K8s 上线验收清单（一页）

| 域 | 检查项 | 验收方式 |
|---|---|---|
| 应用 | `OTEL_RESOURCE_ATTRIBUTES` 注入 `service.instance.id`(Pod UID)/`service.version`/环境/集群；未手写 `k8s.*`；`MaxRAMPercentage` 60–70；`ExitOnOutOfMemoryError`；`probes.enabled` + `show-details: never`；三探针 + `preStop` + `graceful` + grace ≥ 45s；探针噪声已过滤 | 抽查后端一条 trace 的 Resource 属性；`kubectl exec` 看 `/actuator/metrics`；`kill -TERM` 演练 |
| Agent（DaemonSet） | 所有节点都有采集 Pod（含 taint 池）；Service `internalTrafficPolicy: Local` 且应用可达 4317/4318；kubeletstats RBAC 与端点通；filelog 有 checkpoint（hostPath）；`k8sattributes` 字段/标签白名单正确；脱敏规则（删 `process.command_line`、PII）生效；自身日志已排除 | `kubectl get ds -o wide`；后端抽查 Resource 含 `k8s.pod.name/namespace/node.name`；重启 Agent Pod 后无重复日志 |
| Gateway（Deployment） | ≥2 副本 + headless Service；`loadbalancing routing_key: traceID`；`tail_sampling` 错误/慢/基线三策略；`memory_limiter` + 容器 limits + health_check；internal metrics 已入看板与告警；`resource_to_telemetry_conversion` 关闭 | 构造一条错误请求 + 一条慢请求，确认在 10% 入口采样下仍被保留；看 Gateway 队列与拒绝指标 |
| 指标 | kubeletstats/cAdvisor + k8s_cluster/kube-state-metrics + 应用指标进同一后端；容器↔应用对照看板；11.4.3 告警上线 | 触发一次内存/CPU 压测，告警按时触发并带对根因字段 |
| 日志 | stdout 单行 JSON；多行方案验证；Loki/ES 字段映射与 trace 跳转；AUDIT 通道单独确认；`trace.id` 可从日志跳 trace | 任取一条 ERROR 日志跳到完整 trace；审计日志独立索引/流可检索 |
| 必做演练 | ① 滚动发布期间业务 0 5xx、trace 无断尾；② `kubectl delete pod` 无 5xx、指标不断档；③ 调低 limit 或压测制造 OOMKilled → 告警 ≤1 分钟；④ CPU 压测 → throttling 告警；⑤ 停 Agent 5 分钟 → 队列/失败指标可见，恢复后无重复日志（checkpoint） | 演练记录归档；未通过项回到对应小节修配置 |

### 11.10 K8s 待确认输入（并入第十四章）

补充以下信息后可把本章的配置与阈值进一步钉死：

- **K8s 发行形态与版本**：自建还是托管（ACK / TKE / EKS / GKE / AKS 等）、K8s 1.2x–1.3x、是否 cgroup v2、Pod Security/Admission 限制（hostPath / hostNetwork / 特权）；
- **现有监控栈**：是否已部署 Prometheus Operator / kube-prometheus-stack / kube-state-metrics / 现有 Collector（Operator 还是 Helm chart，版本）、能否使用 `opentelemetry-kube-stack` chart；
- **服务网格与入口**：Istio / Linkerd / 无 mesh；Ingress 类型（NGINX / ALB / 网关）——决定 `traceparent` 是否被透传、是否出现重复 span；
- **日志采集现状**：Fluent Bit DaemonSet / Vector / 云日志服务（CLS 等）与后端（Loki / ES）；容器运行时与轮转参数；
- **节点池形态**：GPU / Spot / ARM / 混合架构、是否有 Fargate / Serverless 节点（不支持 DaemonSet 时需 sidecar）；
- **网络策略与配额**：NetworkPolicy 是否放行 Pod→Agent 4317/4318、Agent→Gateway、Gateway→后端；namespace ResourceQuota / LimitRange 是否限制 Collector 资源；
- **多集群 / 多区域**：是否要跨集群 trace 汇聚、统一观测量与跨集群 `k8s.cluster.name` 命名规范。

---

## 十二、分阶段落地路线图

| 阶段 | 动作 | 产出 / 验收 |
|---|---|---|
| **P0 清理与止血** | 移除 Sleuth/Brave 遗留；确认只留一套埋点路径（starter 或 Agent 二选一）；`RestTemplate` 新代码改 `RestClient`；统一 W3C 传播 | 依赖树无冲突；trace 无双份；跨服务 traceId 连续 |
| **P1 指标 + 看板** | 按第三章依赖与第四章配置上线；补齐业务指标；按第九章建"服务 RED + JVM + 连接池 + 线程池"看板；用 10.5 盘点缺口 | `/actuator/metrics` 盘点表；基础看板；柱状图 p99 可算；高基数无爆表 |
| **P1.5 K8s 采集基线** | 部署 Agent DaemonSet + Gateway Deployment（11.3）；应用补 downward API 资源属性、`MaxRAMPercentage`、三探针、`preStop`+`graceful`（11.2）；日志改 stdout 结构化 JSON + 节点 filelog；接入 kubeletstats + k8s_cluster/kube-state-metrics；上线 11.4.3 告警；保持 `resource_to_telemetry_conversion` 关闭 | 11.9 清单通过；滚动发布 0 5xx 且 trace 不断尾；OOMKilled / throttling 告警可触发；Collector 自身有监控与告警 |
| **P2 追踪** | 入口采样 10%；开启 `open-telemetry` 约定；按 5.2 补业务 span；Collector 配 `tail_sampling`（错误/慢全留）与 `memory_limiter` | 典型请求 span 树完整；错误请求必有 trace；span 命名评审通过 |
| **P3 日志关联** | 生产切结构化 JSON；MDC/pattern 校验；异步传播开关验证；AUDIT 独立 logger；平台配 traceId 跳转 | 任意日志能跳 trace、任意 trace 能查日志；审计日志独立可检索 |
| **P4 治理与精细化** | 基数熔断、SLO 错误预算、日志级别与噪声治理、Marker 评审机制、Profiles/JFR 试点、exemplar 验证 | 指标基数受控；告警误报下降；成本（span/日志量）可度量 |

---

## 十三、风险与反模式

> K8s 容器环境特有的 15 条反模式见 **11.8**（Pod 名做指标标签、Agent 上做尾采样、Operator 注入与 starter 撞车、探针雪崩、日志落文件等）。

| # | 风险 / 反模式 | 现象 | 处置 |
|---|---|---|---|
| 1 | starter + Java Agent 并存；或 Sleuth 残留 | 双份 span、指标翻倍、traceId 两套 | 只留一套；清理旧依赖与旧配置 |
| 2 | 切 `open-telemetry` 前后未迁移看板 | 指标查询为空、告警静默失效（`exception` 标签消失、指标名/单位变化） | 先在测试环境对比指标清单；看板与告警按新名重建 |
| 3 | 只开 10% head 采样、无尾采样 | 线上报错却查不到 trace | Collector `tail_sampling` 保底错误/慢请求 |
| 4 | `management.observations.annotations.enabled` 未开 / 缺 aspectj | `@Observed` 静默无效，无 span/指标 | 显式开启开关并加切面依赖；上线做一次验证 |
| 5 | `new RestClient()` / `WebClient.create()` | 客户端无 span、无 `http.client.*` 指标 | 用注入的自动配置 builder |
| 6 | `@Observed` 打在 Controller 或与 `@Timed` 叠用 | 同层双 span、计时重复 | 只对业务边界埋；代码评审检查 |
| 7 | 高基数标签（userId、原始 URL、异常 message） | Prometheus 时间序列飙升、内存/成本失控 | 模板化 URI；`maximumAllowableTags`/View 上限；低/高基数严格分流 |
| 8 | `MDC.clear()` 或手写 traceId 拼接 | 日志无 traceId 或与真实链路不一致 | 禁止；用 tracing 自动注入；过滤器只清理自己的键 |
| 9 | 异步/虚拟线程未传播上下文 | 子线程日志无 traceId、span 断链 | `propagate-context` + `ContextSnapshot`；禁用 `InheritableThreadLocal` |
| 10 | 日志双发（stdout 采集 + OTel Logs appender） | 同一行日志进后端两次，成本翻倍 | 二选一；若走 OTel Logs，移除文件采集或反之 |
| 11 | 生产开 DEBUG / 循环内打 INFO | 日志量暴涨、磁盘/索引压力 | 级别规范 + 动态调级（带认证与到期恢复） |
| 12 | Marker 滥用（动态名、全局 `onMismatch=DENY`） | 过滤失效或吞日志 | 固定枚举；独立 logger/`additivity=false`；TurboFilter 谨慎 |
| 13 | 单位/口径不一致（毫秒 vs 秒） | 看板数值差 1000 倍 | 切约定后核对 `measurements` 单位；`OtlpMeterRegistry` 历史默认毫秒需留意 |
| 14 | 4.2 配置键沿用旧文档 | endpoint 不生效、无数据 | 以 4.2 键为准（`management.opentelemetry.*`）；启动后检查 `/actuator/configprops` 或导出日志 |
| 15 | 只上 OTLP、未部署 Collector | 无尾采样、无脱敏、无扇出，后端切换成本高 | 至少一个 Gateway Collector；`memory_limiter` + `batch` + 多副本 |

---

## 十四、待确认输入（补充后可给出更精确的方案）

> 与 K8s 环境相关的补充项见 **11.10**（集群形态、现有监控栈、mesh/Ingress、日志采集器、节点池、NetworkPolicy、多集群）。

- 服务规模与流量（QPS、峰值、平均 span 预算）；是否多集群/多区域；
- 现有后端与合同（Prometheus/Mimir、Tempo/Jaeger、Loki/ES、Grafana 或商业 APM）；是否已部署 Collector；
- 现有 Spring Boot 版本与迁移计划（3.x 升 4.2 的时间点）；是否已有 Sleuth/Brave/Zipkin 存量；
- 日志平台字段规范（ECS / Logstash / 自建；按 `traceId` 还是 `trace_id` 检索）；
- 合规要求（数据出境、审计日志保留期、PII 范围）；
- 团队运维人力与值班模型（决定告警阈值与 SLO 的严格程度）。

---

## 十五、与工作区文档及公开来源的对应

| 主题 | 详读来源 |
|---|---|
| Boot 4.2 模块拆分、Micrometer 1.18 快照、Metrics/Observation 自动配置源码 | `Micrometer.md` 第八章 |
| Micrometer 与 OTel 五种组合形态、Boot 4.2 conventions 开关的 RC 期差异、OTLP 单位/命名坑 | `Micrometer&OpenTelemetry.md` 4.2 / 5.x / 八章 |
| Observation 抽象、低/高基数 KeyValue、`@Observed` 扩展点 | `Micrometer&Tracing抽象设计.md` |
| Micrometer Tracing 门面、OTel 桥、MDC 事件总线（traceId/spanId）、baggage 关联 | `Micrometer Tracing.md` 7.5 |
| 观测规范全景、实现全景、主流判定、参考架构 | `微服务观测体系规范与实现全景分析.md` 三、四、六章 |
| **K8s 容器环境落地**（两层采集、Resource 注入、探针/停机、集群层指标与告警、日志采集） | **本文第十一章** |

**公开来源（访问 2026-12-19）**：Spring Boot 4.2 Release Notes 摘要（`management.observations.conventions`、共享 OTLP 配置、`management.tracing.mdc.*`、RestTemplate 弃用）；Spring Boot 官方 *Tracing* 文档（默认 10% 采样、`management.tracing.sampling.probability`、OTel sampler）；Spring Boot 官方 *Structured Logging* 文档（ECS/GELF/Logstash）；Spring Boot 4.2 迁移文章与社区配置实测（`spring-boot-starter-opentelemetry` 含/不含内容、`spring.task.execution.propagate-context`、`spring-boot-starter-aspectj`）；Spring Boot `OpenTelemetryResourceAttributes`（`OTEL_RESOURCE_ATTRIBUTES` / `OTEL_SERVICE_NAME` 与用户配置合并规则，3.5+）；OpenTelemetry 官方 *Kubernetes* 文档（`opentelemetry-kube-stack` chart presets 与 leader election、kubeletstats / filelog / k8sattributes / k8s_cluster / k8s_objects receiver 及 RBAC、agent-to-gateway 两层拓扑与 `loadbalancing`(traceID) + `tail_sampling` 组合）。

> 注：公开文章中配置键的层级与命名在不同小版本间有调整（尤其 `management.opentelemetry.tracing.*` 与 `management.tracing.*`），本文凡涉及具体键名均以 4.2 GA 官方元数据为准，落地前请在测试环境核对一次。
