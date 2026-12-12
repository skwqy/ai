#!/usr/bin/env bash
# CIM K8s 上线前/上线后检查脚本：对应方案文档第 5.7 节上线检查清单的平台侧项目
# 用法:
#   ./precheck.sh render            # 本地渲染所有 overlay，验证 Kustomize 语法
#   ./precheck.sh dry-run <group>   # 服务端校验（需集群连通）
#   ./precheck.sh health  <group>   # 检查组内工作负载/PDB/HPA/Quota/Pod 状态
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_ROOT="${SCRIPT_DIR}/.."
# 渲染校验范围：mes 组 overlays + 其他应用目录（br 等）
TARGETS=(mes/overlays/mes-opi mes/overlays/mes-tcs mes/overlays/mes-xms mes/overlays/mes-rtd br)

ACTION="${1:-}"
GROUP="${2:-}"

banner() { echo "=================================================================="; echo "== $*"; echo "=================================================================="; }

render_all() {
  command -v kubectl >/dev/null || { echo "错误: 未找到 kubectl"; exit 1; }
  local fail=0
  for t in "${TARGETS[@]}"; do
    banner "渲染校验: ${t}"
    if kubectl kustomize "${K8S_ROOT}/${t}" > /dev/null 2>&1; then
      echo "OK"
    else
      echo "FAIL: ${t}"
      kubectl kustomize "${K8S_ROOT}/${t}" > /dev/null
      fail=1
    fi
  done
  banner "渲染校验完成（${fail} 组失败）"
  exit ${fail}
}

dry_run_group() {
  [[ -n "${GROUP}" ]] || { echo "用法: $0 dry-run <group>"; exit 1; }
  case "${GROUP}" in
    mes-*) T="${K8S_ROOT}/mes/overlays/${GROUP}" ;;
    *)     T="${K8S_ROOT}/${GROUP}" ;;
  esac
  banner "服务端 dry-run: ${GROUP}"
  kubectl apply -k "${T}" --dry-run=server
}

health_group() {
  [[ -n "${GROUP}" ]] || { echo "用法: $0 health <group>"; exit 1; }
  local ns="${GROUP}"

  banner "[1/5] 工作负载状态（${ns}）"
  kubectl get deploy,sts -n "${ns}" -o wide 2>/dev/null || true

  banner "[2/5] Pod 状态（非 Running/未就绪将标红提示）"
  local bad
  bad=$(kubectl get pods -n "${ns}" --no-headers 2>/dev/null \
        | awk '$3 != "Running" || $2 != "1/1" {print}' || true)
  if [[ -n "${bad}" ]]; then
    echo "异常 Pod:"; echo "${bad}"
  else
    echo "全部 Pod 正常"
  fi

  banner "[3/5] PDB（ disruptionsAllowed 不得为 0）"
  kubectl get pdb -n "${ns}" 2>/dev/null || true

  banner "[4/5] HPA 当前值（targets 未 UNKNOWN 才算探针正常）"
  kubectl get hpa -n "${ns}" 2>/dev/null || true

  banner "[5/5] ResourceQuota 余量（Hard vs Used）"
  kubectl get resourcequota -n "${ns}" 2>/dev/null || true

  banner "健康检查完成，请人工确认以上各项"
}

case "${ACTION}" in
  render)   render_all ;;
  dry-run)  dry_run_group ;;
  health)   health_group ;;
  *) echo "用法: $0 <render|dry-run|health> [group]"; exit 1 ;;
esac
