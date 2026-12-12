# CIM K8s 部署脚本

对应方案文档：`../CIM部署K8S方案.md`（JDK 25 / Spring Boot 4.2 基线）。

## 目录结构

```
k8s/
├── namespaces.yaml          # 集群级：Namespace + ResourceQuota + LimitRange（手工执行一次）
├── base/                    # 通用基线，组间差异不写在这里
│   ├── mes-deployment/      #   MES Deployment 型（MES 主动建连外部系统的组）
│   ├── mes-statefulset/     #   MES StatefulSet 型（外部系统连入长连接的组）
│   └── br/                  #   BR（SM）基线
├── overlays/                # 每组一个 overlay：Namespace、节点池、profile、镜像、副本数
│   ├── mes-opi/             #   Deployment 型
│   ├── mes-tcs/             #   StatefulSet 型 + 外部网段白名单（allow-external.yaml）
│   ├── mes-xms/             #   StatefulSet 型 + 外部网段白名单（allow-external.yaml）
│   ├── mes-rtd/             #   Deployment 型
│   └── br/
└── scripts/
    ├── precheck.sh          #   渲染校验 / dry-run / 组健康检查
    ├── deploy-group.sh      #   diff / apply / 金丝雀 / 解除灰度
    └── bump-image.sh        #   改写镜像 tag（GitOps 下由流水线调用）
```

## 快速开始

```bash
# 0) 确认 kubectl context 指向目标集群
kubectl config current-context

# 1) 首次：创建 Namespace / Quota（手工执行一次）
kubectl apply -f namespaces.yaml

# 2) 本地渲染校验（无集群也能跑）
./scripts/precheck.sh render

# 3) 服务端 dry-run（某组）
./scripts/precheck.sh dry-run mes-tcs

# 4) 预览变更 → 应用
./scripts/deploy-group.sh mes-tcs diff
./scripts/deploy-group.sh mes-tcs apply

# 5) StatefulSet 组（tcs/xms）金丝雀：replicas=6 时先只滚 1 个实例
./scripts/deploy-group.sh mes-tcs canary 5
#   观察 30 分钟（事务成功率/重连风暴/RT P99）后全量：
./scripts/deploy-group.sh mes-tcs uncanary

# 6) 上线后健康检查
./scripts/precheck.sh health mes-tcs
```

## 上线前必须完成的人工项（方案文档 5.7 节）

1. **替换 TODO 网段**：`overlays/mes-tcs/allow-external.yaml`、`overlays/mes-xms/allow-external.yaml` 中的示例 CIDR 换成外部系统真实来源网段。
2. **替换镜像地址**：各 overlay `kustomization.yaml` 中 `newName/newTag` 按实际 Harbor 仓库与版本调整。
3. **节点池标签**：所有 patch 中的 `nodeSelector: nodepool: <组名>` 要求节点池打上对应 label，且 taint `group=<组名>:NoSchedule` 已配置。
4. **长连接改造确认**（tcs/xms 组）：外部系统已配置固定 VIP + 自动重连；应用侧无单实例内存态。
5. **探针端点**：Spring Boot 已开启 `management.endpoint.health.probes.enabled=true`。

## 发布纪律

- 镜像 tag 由 `bump-image.sh` 或流水线统一改写并 **Git 提交**，ArgoCD 同步生效；禁止 `kubectl edit/set-image` 直接改线上。
- 回滚 = `git revert` 镜像变更提交，再 apply；禁止覆盖已发布的 tag。
- MES 组发布必须 `maxUnavailable=0`（base 已固化），先灰度后全量。
- `JAVA_TOOL_OPTIONS`（ZGC/紧凑对象头/堆百分比等）在 base 固化，调整需评审。

## JVM 参数速查（base 固化）

| 参数 | 值 | 说明 |
|------|----|------|
| 堆 | `MaxRAMPercentage=70` | 6G limit → 堆约 4.2G，留堆外给 NIO/线程栈 |
| GC | `-XX:+UseZGC -XX:+ZGenerational` | JDK 25 分代 ZGC，暂停 <1ms |
| 对象头 | `-XX:+UseCompactObjectHeaders` | JDK 25 正式特性，省堆内存 |
| OOM | dump 到 `/diag` 后 `ExitOnOutOfMemoryError` | 让 K8s 重建病态实例 |
| 虚拟线程 | `spring.threads.virtual.enabled=true`（应用侧配置） | 对接型 I/O 密集服务 |
