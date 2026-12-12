#!/usr/bin/env bash
# CIM K8s 部署脚本：按组部署 / 预览 / 金丝雀灰度
# 用法:
#   ./deploy-group.sh <group> diff    # 预览变更（kubectl diff）
#   ./deploy-group.sh <group> apply   # 应用变更
#   ./deploy-group.sh <group> canary [partition]   # StatefulSet 组金丝雀：只滚动 partition 之后的实例
#   ./deploy-group.sh <group> uncanary             # 解除灰度限制，全量滚动
# group 取值: br | mes-opi | mes-tcs | mes-xms | mes-rtd
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 目录布局：mes 组在 ../mes/overlays/，其他应用（如 br）各自在 ../<app>/
resolve_overlay() {
  case "$1" in
    mes-*) echo "${SCRIPT_DIR}/../mes/overlays/$1" ;;
    *)     echo "${SCRIPT_DIR}/../$1" ;;
  esac
}

usage() { echo "用法: $0 <group> <diff|apply|canary|uncanary> [partition]"; exit 1; }

GROUP="${1:-}"
ACTION="${2:-}"
PARTITION="${3:-}"

case "${GROUP}" in
  br|mes-opi|mes-tcs|mes-xms|mes-rtd) ;;
  *) usage ;;
esac

OVERLAY="$(resolve_overlay "${GROUP}")"
NS="${GROUP}"

[[ -d "${OVERLAY}" ]] || { echo "错误: overlay 不存在: ${OVERLAY}"; exit 1; }
command -v kubectl >/dev/null || { echo "错误: 未找到 kubectl"; exit 1; }

# 确认当前 kubectl context 指向目标集群，防止误操作
CTX="$(kubectl config current-context)"
echo "== 当前 context: ${CTX}（目标 namespace: ${NS}）=="

case "${ACTION}" in
  diff)
    kubectl diff -k "${OVERLAY}" || true
    ;;
  apply)
    kubectl apply -k "${OVERLAY}"
    echo "== 部署完成，等待就绪 =="
    if kubectl get statefulset -n "${NS}" --no-headers 2>/dev/null | grep -q .; then
      kubectl rollout status statefulset/mes -n "${NS}" --timeout=600s
    else
      kubectl rollout status deployment/mes -n "${NS}" --timeout=600s 2>/dev/null \
        || kubectl rollout status deployment/br -n "${NS}" --timeout=600s
    fi
    ;;
  canary)
    [[ -n "${PARTITION}" ]] || usage
    # 仅适用于 StatefulSet 组（mes-tcs / mes-xms）：置 partition 后只滚动序号 >= partition 的实例
    echo "== 置灰度 partition=${PARTITION} =="
    kubectl patch statefulset mes -n "${NS}" --type merge \
      -p "{\"spec\":{\"updateStrategy\":{\"rollingUpdate\":{\"partition\":${PARTITION}}}}}"
    kubectl rollout status statefulset/mes -n "${NS}" --timeout=600s || true
    echo "== 金丝雀实例已更新，观察 30 分钟（事务成功率/重连风暴/RT P99）后执行: $0 ${GROUP} uncanary =="
    ;;
  uncanary)
    echo "== 解除灰度 partition=0，全量滚动 =="
    kubectl patch statefulset mes -n "${NS}" --type merge \
      -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":0}}}}'
    kubectl rollout status statefulset/mes -n "${NS}" --timeout=900s
    ;;
  *)
    usage
    ;;
esac
