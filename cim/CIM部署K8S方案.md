# CIM 系统 Kubernetes 部署方案

> 适用对象：CIM 平台团队（开发 + 运维）
> 技术基线：Spring Boot 4.2 / JDK 25（LTS）/ Kubernetes 1.32+
> 关联设计：`CIM架构.drawio`（MES 按外部系统分组：OPI、TCS、XMS、RTD）

## 如何读这份文档

- **只想看结论**：读「总览」+ 第 4 章（MES 分组部署设计）+ 第 5 章（MES 部署建议）。
- **要动手落地**：按第 1 → 2 → 3 → 4 章顺序执行，第 11 章是实施路线图。
- **负责运维与排障**：重点读第 7 章（发布与生命周期）、第 9 章（可观测性）。
- 文档中的 YAML 均为**模板示例**，镜像名、副本数、资源配额需按实际环境替换。

---

# 总览

## 一句话定位

将 CIM 系统中的 MES（按外部系统分为 4 组，每组 5–10 实例）与 BR 部署到**单个 K8s 集群**，通过 Namespace 实现分组隔离，通过节点池 + 资源配额实现组间资源隔离，通过统一的镜像、探针、发布策略实现全生命周期自动化。

## 设计原则

1. **分组即故障域**：延续现有"一组 MES 服务一个外部系统"的隔离思路，在 K8s 中以 Namespace 为边界落地，组间网络用 NetworkPolicy 隔离。
2. **长连接优先考虑**：MES 对 TCS/XMS/RTD/EAP 存在 HSMS/TCP 长连接，部署形态（StatefulSet/Service 暴露方式）围绕"连接稳定、迁移可排空"设计。
3. **JVM 适配容器**：JDK 25 容器感知 + 堆外预留 + 优雅停机，杜绝 OOMKill 与在途事务丢失。
4. **声明式一切**：所有部署物（镜像、YAML、配置）入库管理，禁止手工 kubectl 改线上状态。

## 部署全景

```
                        ┌─────────────────────────────────────────────┐
                        │              K8s 集群（单集群）               │
                        │                                             │
  外部系统               │  ┌─────────┐ ┌─────────┐ ┌────────┐ ┌──────┐ │   ┌────────┐
  OPI/CDT ──────────────┼─▶│ ns:mes- │ │ ns:mes- │ │ ns:mes-│ │ns:mes│ │   │ ns:br  │
                        │  │ opi     │ │ tcs     │ │ xms    │ │-rtd  │ │◀──│ (SM)   │
  TCS/EAP ──────────────┼─▶│ 5-10 pod│ │ 5-10 pod│ │ 5-10pod│ │5-10  │ │   │        │
                        │  └─────────┘ └─────────┘ └────────┘ └──────┘ │   └────────┘
  XMS/MCS ──────────────┼─▶        ▲ 各自独立节点池 + NetworkPolicy       │
                        │          │                                   │
  RTD/FDC ──────────────┼─▶  ┌─────┴──────────────────────────────┐    │
                        │    │ infra ns: monitoring / registry /  │    │
                        │    │          logging / cert-manager    │    │
                        │    └────────────────────────────────────┘    │
                        └─────────────────────────────────────────────┘
```

## 全文章节地图

| 章节 | 内容 | 读者 |
|------|------|------|
| 1 | 集群与基础设施规划 | 运维 |
| 2 | Namespace 与隔离设计 | 全体 |
| 3 | 镜像构建与 JDK 25 适配 | 开发 |
| 4 | MES 分组部署设计 | 全体 |
| 5 | MES 部署建议（重点） | 架构/开发 |
| 6 | BR 部署 | 开发 |
| 7 | 发布与生命周期管理 | 运维 |
| 8 | 配置与密钥 | 开发/运维 |
| 9 | 可观测性 | 运维 |
| 10 | 安全与网络隔离 | 运维/安全 |
| 11 | 实施路线图 | 全体 |

---

# 1. 集群与基础设施规划

## 1.1 版本选型

| 组件 | 版本 | 说明 |
|------|------|------|
| Kubernetes | ≥ 1.32 | 使用内置的 PodLifecycleGate、增强的就地资源调整 |
| 容器运行时 | containerd ≥ 1.7 | 不再使用 dockershim |
| CNI | Calico 或 Cilium | 需要 NetworkPolicy；Cilium 自带可观测性更强 |
| Ingress | NGINX Ingress / APISIX | 仅 HTTP 流量（BR、Actuator、管理端）；长连接不走 Ingress |
| 镜像仓库 | Harbor（厂内私有） | 带漏洞扫描（Trivy），镜像签名 |

## 1.2 节点规划

**控制面**：3 台 master（8C16G，独立于业务）。

**业务节点池**——按 MES 分组划设独立节点池，配合 taint/toleration 实现组间资源物理隔离：

| 节点池 | taint | 节点数（初始） | 单节点规格 | 部署内容 |
|--------|-------|----------------|------------|----------|
| pool-mes-opi | `group=opi` | 3 | 8C32G | mes-opi 组实例 |
| pool-mes-tcs | `group=tcs` | 3 | 8C32G | mes-tcs 组实例 |
| pool-mes-xms | `group=xms` | 3 | 8C32G | mes-xms 组实例 |
| pool-mes-rtd | `group=rtd` | 3 | 8C32G | mes-rtd 组实例 |
| pool-br | `group=br` | 2 | 8C32G | BR（SM） |
| pool-infra | 无 | 3 | 8C32G | 监控/日志/中间件 |

- 每节点按 2C/4G×限容器约可承载 5–6 个 MES 实例（留 30% 余量），3 节点可容纳 10 实例 + 滚动发布缓冲。
- 节点池内跨至少 2 个故障域（机架/交换机），节点加拓扑分布约束。

## 1.3 存储

- MES/BR 无状态化：业务数据落外部 DB/中间件（不进集群），Pod 只挂日志 EmptyDir/PVC。
- 日志：节点级 DaemonSet 采集，不需持久卷绑定 Pod。

## 本章小结

单集群 + 3 master；MES 四组各自独立节点池并用 taint 钉住，组间资源隔离在节点层面成立；业务数据不进集群，Pod 保持无状态。

---

# 2. Namespace 与隔离设计

## 2.1 Namespace 划分

| Namespace | 内容 | ResourceQuota（CPU/Mem 上限） |
|-----------|------|------------------------------|
| mes-opi | OPI 组 MES | 24C / 96Gi |
| mes-tcs | TCS 组 MES | 24C / 96Gi |
| mes-xms | XMS 组 MES | 24C / 96Gi |
| mes-rtd | RTD 组 MES | 24C / 96Gi |
| br | BR（SM） | 16C / 64Gi |
| infra | Prometheus/Grafana/Loki/Registry 探针组件 | 24C / 96Gi |

> Quota 上限 = 单实例 limit × 最大副本数 × 1.2（发布 surge 缓冲），按实际压测调整。

## 2.2 三层隔离叠加

1. **Namespace + RBAC**：每组一个运维账号，只能操作本组 Namespace。
2. **NetworkPolicy（默认拒绝）**：每组入口只放行对应外部系统网段与 BR/infra，组间互不直达。
3. **节点池 taint**：资源隔离不靠调度器自觉，靠 taint 硬隔离。

## 本章小结

Namespace 是分组的管理边界，NetworkPolicy 是网络边界，taint 节点池是资源边界——三层叠加后，"一组 MES 影响另一组"在平台层面被结构性排除。

---

# 3. 镜像构建与 JDK 25 适配

## 3.1 基础镜像

- 基础层：`eclipse-temurin:25-jre-noble`（JDK 25 为 LTS，运行期只需 JRE）。
- 统一由公司级基础镜像二次封装（加入时区 Asia/Shanghai、中文 locale、诊断工具 jcmd/jmap）。

## 3.2 Dockerfile 模板（分层 + CDS）

```dockerfile
FROM eclipse-temurin:25-jre-noble AS extract
WORKDIR /app
COPY target/mes-app.jar app.jar
# Spring Boot 4 分层解包，加速镜像重建与缓存
RUN java -Djarmode=tools -jar app.jar extract --layers --destination layers

FROM eclipse-temurin:25-jre-noble
WORKDIR /app
COPY --from=extract /app/layers/dependencies/ ./
COPY --from=extract /app/layers/spring-boot-loader/ ./
COPY --from=extract /app/layers/snapshot-dependencies/ ./
COPY --from=extract /app/layers/application/ ./
ENV TZ=Asia/Shanghai JAVA_TOOL_OPTIONS=""
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
```

## 3.3 JVM 参数（JDK 25 容器适配——关键）

通过 Deployment 的 `JAVA_TOOL_OPTIONS` 注入：

```text
# 内存：堆按容器内存百分比，不写死 -Xmx
-XX:MaxRAMPercentage=70
-XX:InitialRAMPercentage=50
# GC：MES 低延迟要求优先 ZGC，实例堆 > 8G 或追求吞吐可用 G1
-XX:+UseZGC -XX:+ZGenerational
# JDK 25 正式特性：紧凑对象头，降低小对象内存占用（对常驻缓存型 MES 收益明显）
-XX:+UseCompactObjectHeaders
# 故障诊断：容器内 OOM 自动堆 dump 到挂载目录
-XX:+HeapDumpOnOutOfMemoryError
-XX:HeapDumpPath=/diag
-XX:+ExitOnOutOfMemoryError
# 虚拟线程由 Spring Boot 开关控制（见 3.4），此处不加 -XX 参数
```

要点说明：

| 参数 | 为什么 |
|------|--------|
| `MaxRAMPercentage=70` | 留 30% 给元空间、JIT、线程栈、直接内存（长连接 NIO 缓冲区），避免容器 OOMKill |
| `ExitOnOutOfMemoryError` | JVM 病态时自杀，让 K8s 重建，而不是僵尸实例占着长连接 |
| `ZGenerational ZGC` | JDK 25 分代 ZGC 已稳定，暂停 <1ms，契合 MES 对事务延迟敏感的场景 |

## 3.4 Spring Boot 4.2 应用侧配置

```yaml
server:
  shutdown: graceful                    # 优雅停机：先停止接新请求，排空在途
spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
  threads:
    virtual:
      enabled: true                     # JDK 25 虚拟线程：I/O 密集的对接型服务收益显著
management:
  endpoint.health.probes.enabled: true  # 启用 liveness/readiness 独立探针端点
```

## 本章小结

JDK 25 + Spring Boot 4.2 的容器化要点是：堆用百分比不写死、ZGC + 紧凑对象头吃满新版本红利、虚拟线程处理长连接 I/O、OOM 自杀换重生、优雅停机保在途事务。

---

# 4. MES 分组部署设计（核心）

## 4.1 工作负载类型选择

| 组 | 对接对象 | 连接形态 | 工作负载 | 理由 |
|----|----------|----------|----------|------|
| mes-opi | OPI/CDT | HTTP/MQ 为主 | Deployment | 无状态，滚动发布最灵活 |
| mes-tcs | TCS（EAP→EQP） | HSMS/TCP 长连接 | **StatefulSet** | 实例需稳定网络标识，外部侧常配固定地址 |
| mes-xms | XMS（MCS/AMHS） | 长连接/MQ | **StatefulSet** | 同上 |
| mes-rtd | RTD/FDC | HTTP + 事件流 | Deployment 或 StatefulSet | 视 RTD 侧是否回调固定地址 |

判断口诀：**谁主动建连谁自由**——MES 作为客户端主动连外部系统的组（连接由 MES 发起，目标地址在配置里），用 Deployment 即可；外部系统主动连 MES 的组，用 StatefulSet + 稳定 Service 暴露。

## 4.2 Deployment 模板（以 mes-opi 组为例）

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mes-opi
  namespace: mes-opi
  labels: { app: mes, group: opi }
spec:
  replicas: 6
  strategy:
    rollingUpdate: { maxSurge: 1, maxUnavailable: 0 }   # 发布期间容量不缩水
  selector: { matchLabels: { app: mes, group: opi } }
  template:
    metadata:
      labels: { app: mes, group: opi }
    spec:
      terminationGracePeriodSeconds: 60                  # ≥ 优雅停机超时 + preStop 缓冲
      nodeSelector: { nodepool: mes-opi }
      tolerations: [ { key: group, operator: Equal, value: opi, effect: NoSchedule } ]
      topologySpreadConstraints:                         # 实例打散到不同节点
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector: { matchLabels: { app: mes, group: opi } }
      containers:
        - name: mes
          image: harbor.cim.local/mes/mes-opi:1.0.0
          ports: [ { containerPort: 8080, name: http } ]
          resources:
            requests: { cpu: "2", memory: 4Gi }
            limits:   { cpu: "4", memory: 6Gi }
          env:
            - name: JAVA_TOOL_OPTIONS
              value: "-XX:MaxRAMPercentage=70 -XX:+UseZGC -XX:+ZGenerational -XX:+UseCompactObjectHeaders -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/diag -XX:+ExitOnOutOfMemoryError"
            - name: SPRING_PROFILES_ACTIVE
              value: "opi,k8s"
          lifecycle:
            preStop:
              exec: { command: ["sh", "-c", "sleep 10"] }   # 等 endpoint 摘除 + 长连接排空
          readinessProbe:
            httpGet: { path: /actuator/health/readiness, port: 8080 }
            initialDelaySeconds: 20
            periodSeconds: 5
            failureThreshold: 3
          livenessProbe:
            httpGet: { path: /actuator/health/liveness, port: 8080 }
            initialDelaySeconds: 60
            periodSeconds: 10
            failureThreshold: 3
          startupProbe:                                      # JVM 冷启动保护
            httpGet: { path: /actuator/health/liveness, port: 8080 }
            failureThreshold: 30
            periodSeconds: 5
          volumeMounts:
            - { name: diag, mountPath: /diag }
      volumes:
        - name: diag
          emptyDir: {}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: mes-opi-pdb, namespace: mes-opi }
spec:
  minAvailable: 2            # 任意时刻至少存活 2 实例（按组容量 ≥ 25% 取整）
  selector: { matchLabels: { app: mes, group: opi } }
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: mes-opi-hpa, namespace: mes-opi }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: mes-opi }
  minReplicas: 5
  maxReplicas: 10
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 70 } }
    - type: Resource
      resource: { name: memory, target: { type: Utilization, averageUtilization: 80 } }
```

## 4.3 Service 暴露方式（按连接方向）

| 场景 | 方案 |
|------|------|
| BR/平台内部调 MES | ClusterIP Service + 负载均衡（组内自动分发） |
| 外部系统主动连 MES（长连接） | StatefulSet + **headless Service**（每 Pod 稳定 DNS `mes-0.mes-tcs.ns.svc`），或每组 1 个 LoadBalancer/NodePort 固定 VIP；**外部系统白名单配置 VIP，不配 Pod IP** |
| MES 主动连外部系统 | 无需暴露，出方向由 NetworkPolicy 控制 |

长连接的滚动发布（外部连入型）：

1. preStop 中调用应用自身的 `/internal/drain`（或关闭 listener），让外部系统触发重连/故障转移；
2. `terminationGracePeriodSeconds` 给足重连迁移时间（建议 ≥ 120s，按外部系统重连间隔实测）；
3. 外部系统侧必须配置多地址/自动重连——**这一条是应用层设计要求，K8s 无法替代**。

## 4.4 副本数与容量基线

- 每组副本数下限 5（满足"任意 2 实例故障仍满容量"的冗余口径需按实际压测校准）、上限 10；
- 单实例建议：request 2C/4G，limit 4C/6G，堆 4G（70% × 6G ≈ 4.2G）；
- 每节点 Pod 数 ≤ 5，避免同节点实例过多放大故障半径。

## 本章小结

MES 分组在 K8s 中落地为"一组一 Namespace + 一节点池 + 一套 Deployment/StatefulSet"。主动建连的组用 Deployment 享受自由调度；被动接长连接的组用 StatefulSet + 固定 VIP，发布靠排空而非硬切。PDB 保底、HPA 弹性、拓扑打散防同节点共振。

---

# 5. MES 部署建议（重点）

结合 CIM 场景对 MES 组逐条给出落地建议：

## 5.1 分组骨架保持，隔离升级为三层

现状"一组服务一个外部系统"是对的，落 K8s 后把它加固为 **Namespace（管理）+ NetworkPolicy（网络）+ taint 节点池（资源）** 三层。特别提醒：组与组之间除 NetworkPolicy 默认拒绝外，还要显式放行 BR → 各 MES 组、各 MES 组 → DB/中间件的必要通路，白名单式管理，避免"默认拒绝上线后业务莫名不通"。

## 5.2 长连接是部署方案的胜负手

- **先盘点每组连接方向**（MES 连出去 vs 外部连进来），逐组决定 Deployment/StatefulSet，不要一刀切；
- 外部连进来的组（大概率是 TCS 组对 EAP/EQP、XMS 组对 MCS）：外部系统侧配置必须从"固定实例 IP"改为"固定 VIP + 多地址重连"，这是**上线前的硬性清单项**，提前和设备自动化组、搬运系统厂商确认重连行为；
- MES 主动连外部系统的组：在应用层加连接健康检查（半开连接探测）+ 自动重连，K8s 的 readiness 才能真实反映"对接可用"而不只是"进程活着"。

## 5.3 发布策略：先灰度实例，再全量滚动

- 每组发布先替换 1 个实例（灰度），观察 30 分钟（事务成功率、长连接重连风暴、RT 指标）后再放行全量滚动；
- 实现：发布流水线中先 `kubectl scale` 临时 +1 副本跑新版本，或用 Argo Rollouts 的 canary 步骤；
- **禁止** maxUnavailable > 0 的暴力滚动——MES 少一个实例都可能积压对接队列。

## 5.4 停机排空是应用层责任

K8s 只保证"先摘流量、等一段时间、再杀进程"，**排空业务逻辑必须应用自己实现**：

- HTTP 面：`server.shutdown=graceful`；
- MQ 面：停消费后等待本地队列清空（或把未 ack 消息还回去）；
- 长连接面：preStop 里通知对端/关闭 listener，等待对端迁移；
- `terminationGracePeriodSeconds` 按"最长一笔在途事务 + 排空时间"设定，建议 60–120s 起步。

## 5.5 有状态数据坚决外移

MES 的会话恢复、事务幂等、序列号管理等状态放 DB/Redis/消息中间件，保证任意 Pod 重建后能无感接管。若当前代码里存在"单实例内存态"（如 HSMS 会话上下文、本地缓存唯一真源），**必须先改造再上 K8s**，否则滚动发布即事故。

## 5.6 资源与容量建议

| 项 | 建议值 | 说明 |
|----|--------|------|
| 单实例 request | 2C / 4G | 调度依据 |
| 单实例 limit | 4C / 6G | 堆 4G（RAMPercentage 70%）+ 堆外余量 |
| 每组副本 | 5–10，HPA CPU 70% | 与现有分组规模一致 |
| PDB | minAvailable=2 | 防节点维护/驱逐打穿容量 |
| 节点池 | 每组独立，3 × 8C32G | taint 硬隔离 |
| 单节点 Pod 上限 | ≤ 5 | 控制故障半径 |

## 5.7 上线前置检查清单（每组一条不落）

- [ ] 连接方向已盘点，StatefulSet/Deployment 选型确认
- [ ] 外部系统侧已配置 VIP + 自动重连（连入型组）
- [ ] 应用无单实例内存态依赖（状态已外移）
- [ ] graceful shutdown + preStop 排空验证通过（演练：发布中杀交易验证零丢失）
- [ ] readiness 探针覆盖对接健康度（DB/队列/长连接状态）
- [ ] PDB / HPA / ResourceQuota 已配置
- [ ] 堆 dump / GC 日志落 /diag 且采集到日志平台
- [ ] 灰度发布流程演练一次

## 本章小结

MES 上 K8s 的成败不在 YAML，而在三件事：长连接的稳定暴露与自动重连、发布时的业务级排空、单实例内存态的清除。第 5.7 清单是每组上线的验收标准。

---

# 6. BR 部署

- Namespace `br`，Deployment（HTTP 无状态），副本 3 起，HPA 3–8；
- 部署在独立节点池 `pool-br`，与 MES 隔离；
- 同样适用第 3 章镜像与 JVM 配置、第 7 章发布策略；
- BR → 各 MES 组的调用走 ClusterIP Service，NetworkPolicy 放行 `br → mes-*` 单向。

## 本章小结

BR 是纯 HTTP 服务，直接套用标准 Deployment 模板即可，是验证平台能力的首选试点对象。

---

# 7. 发布与生命周期管理

## 7.1 CI/CD 流水线

```
代码合并 → Maven 构建（分层 jar）→ Buildah/Kaniko 出镜像
  → Trivy 扫描 + 镜像签名 → 推 Harbor（带 tag：{version}-{git-sha}）
  → 更新 GitOps 仓库（Kustomize overlay 按组区分）
  → ArgoCD 同步 → 按组灰度（1 实例）→ 观察闸门 → 全量滚动
```

- 采用 **GitOps（ArgoCD）**：集群真实状态以 Git 为准，杜绝手工改；
- 每组一个 Kustomize overlay（`overlays/mes-opi`、`overlays/mes-tcs`…），副本数/资源/配置差异收敛在 overlay。

## 7.2 回滚

- ArgoCD 一键回退到上一 Git 修订（镜像 tag 不复用、不覆盖）；
- JVM 侧无需回滚热更——MES 发布以"新镜像新版本"为唯一形态。

## 7.3 日常运维操作规范

| 操作 | 方式 |
|------|------|
| 扩容 | 改 overlay replicas → Git 提交 → ArgoCD 同步（HPA 负责临时弹性） |
| 临时进容器排障 | `kubectl debug`（临时容器），只读优先 |
| 堆 dump / 线程 dump | 进 /diag 挂载目录取文件，禁止阻塞式操作超过 60s |
| 节点维护 | drain + PDB 自动限速，MES 组逐节点进行 |

## 本章小结

发布链路：GitOps 驱动、按组灰度、镜像不可变。回滚是 Git 回退而非重建。人工干预一律走声明式变更。

---

# 8. 配置与密钥

| 内容 | 载体 | 说明 |
|------|------|------|
| 非敏感配置（对接地址、池大小） | ConfigMap / Spring profiles | 每组一个 ConfigMap，`SPRING_PROFILES_ACTIVE=opi,k8s` 激活 |
| 密码、密钥、token | External Secrets（对接厂内 Vault/KMS）或 Secret | **不入 Git**；`*-local.yml` 加入 .gitignore |
| 环境差异（测试/生产） | Kustomize overlay | 测试集群与生产集群同构不同参 |
| 动态开关 | 应用配置中心（如 Nacos/Apollo，部署于 infra 或集群外） | K8s 管"部署态"，配置中心管"运行态"，不混用 |

## 本章小结

配置分两层：K8s 管部署态（环境变量、profiles），配置中心管运行态（动态开关）。密钥走 External Secrets 注入，任何 secret 不落 Git。

---

# 9. 可观测性

## 9.1 指标（Metrics）

- Prometheus + Grafana（infra ns）；
- Spring Boot Actuator `/actuator/prometheus`（Micrometer），核心看板按组分：
  - 业务：事务成功率、单事务 RT P99、对接队列积压深度；
  - JVM：堆使用、GC 暂停（ZGC 应 <1ms）、虚拟线程挂载数；
  - 平台：Pod 重启次数、长连接数、5xx 率。

## 9.2 告警（分级）

| 级别 | 触发示例 | 通知 |
|------|----------|------|
| P1 | 组可用实例 < 3、事务成功率 < 99%、Pod CrashLoop | 电话 + 群 |
| P2 | HPA 顶到 max、RT P99 翻倍、长连接重连风暴 | 群 |
| P3 | 容量趋势、证书到期 | 日报 |

## 9.3 日志与链路

- 日志：Loki（或厂内 ELK），DaemonSet 采集 stdout，按 `namespace/group/pod` 打标；
- 链路：OpenTelemetry Java Agent 自动埋点，TraceId 贯穿 BR → MES → 外部对接日志；
- 堆 dump/GC 日志统一落 `/diag`（EmptyDir）并由采集器搬运，Pod 销毁前抢救窗口由 preStop 内的收集脚本保证。

## 本章小结

指标按"业务 + JVM + 平台"三层建看板，告警分级到人，TraceId 让跨系统对接问题可端到端追踪——MES 对接类故障的定位时间从小时级压到分钟级。

---

# 10. 安全与网络隔离

## 10.1 NetworkPolicy 基线（默认拒绝）

```yaml
# 每组 ns 通用：默认拒绝所有入站，白名单放行
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-ingress, namespace: mes-tcs }
spec:
  podSelector: {}
  policyTypes: [ Ingress ]
---
# 放行：BR 与本组 Service 网段（示例）
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-br-and-vip, namespace: mes-tcs }
spec:
  podSelector: { matchLabels: { app: mes, group: tcs } }
  policyTypes: [ Ingress ]
  ingress:
    - from:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: br } }
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: mes-tcs } }
    - from:
        - ipBlock: { cidr: 10.60.0.0/16 }   # 外部系统经 VIP 转发来源网段
```

## 10.2 其他基线

- **RBAC**：按组最小权限，发布账号只授权本组 ns；
- **镜像安全**：Harbor Trivy 扫描 + 签名准入（Kyverno 校验只允许签名镜像）；
- **Pod 安全**：`restricted` 级别（非 root、去 capabilities、seccomp RuntimeDefault）；
- **审计**：K8s audit log 接入日志平台，留存 ≥ 180 天。

## 本章小结

网络默认拒绝 + 白名单放行；镜像签名准入；Pod 跑在 restricted 安全标准下；所有平台操作留审计。

---

# 11. 实施路线图

| 阶段 | 内容 | 验收标志 |
|------|------|----------|
| 一期：平台搭建 | 集群 + 节点池 + Harbor/ArgoCD/监控日志落地；BR 上线试点 | BR 在 K8s 稳定运行一个迭代 |
| 二期：MES 低风险组先行 | 选连接形态最简单的组（建议 OPI 组）迁移 | 灰度发布演练通过、5.7 清单全绿 |
| 三期：长连接组迁移 | TCS/XMS/RTD 组逐组迁移，每组迁移前完成外部系统重连改造确认 | 每组滚动发布中零事务丢失 |
| 四期：常态化 | HPA 调优、混沌演练（杀 Pod/断节点）、容量复盘 | 月度演练机制建立 |

迁移原则：**一次一组、可回退（老环境虚机保留两周）、按 5.7 清单验收**。

## 本章小结

先用 BR 试点铺平平台，再从低风险 MES 组开始逐组迁移，长连接组放最后且外部系统改造前置。全程可回退，禁止一次性切换。

---

## 附录 A：单实例资源速查

| 项 | 值 |
|----|----|
| JDK | 25（LTS），JRE 镜像 |
| 堆 | 4G（MaxRAMPercentage=70） |
| GC | 分代 ZGC |
| 虚拟线程 | 开启（spring.threads.virtual.enabled=true） |
| request / limit | 2C/4G — 4C/6G |
| 停机排空 | graceful 30s + preStop 10s + TerminationGrace 60–120s |
