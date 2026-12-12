#!/usr/bin/env bash
# CIM K8s 发布镜像 Tag 变更脚本：改写对应 overlay 的镜像 newTag（Git 提交后由 ArgoCD 同步生效）
# 用法:
#   ./bump-image.sh <group> <new-tag>
# 示例:
#   ./bump-image.sh mes-tcs 1.2.0
# 说明: 走 GitOps 时由流水线自动改写，本脚本供人工触发发布的场景使用。
#       禁止复用/覆盖已有 tag，回滚 = Git revert。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GROUP="${1:-}"
TAG="${2:-}"
# mes 组清单在 ../mes/overlays/<group>/，其他应用在 ../<app>/
case "${GROUP}" in
  mes-*) KFILE="${SCRIPT_DIR}/../mes/overlays/${GROUP}/kustomization.yaml" ;;
  *)     KFILE="${SCRIPT_DIR}/../${GROUP}/kustomization.yaml" ;;
esac

usage() { echo "用法: $0 <br|mes-opi|mes-tcs|mes-xms|mes-rtd> <new-tag>"; exit 1; }
[[ -n "${GROUP}" && -n "${TAG}" ]] || usage
[[ -f "${KFILE}" ]] || { echo "错误: 未找到 ${KFILE}"; exit 1; }

# 只允许语义化版本或带 sha 后缀的 tag
if ! [[ "${TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9a-f]{7,12})?$ ]]; then
  echo "错误: tag 必须为 semver 或 {version}-{git-sha} 形式，当前: ${TAG}"
  exit 1
fi

if sed --version >/dev/null 2>&1; then
  sed -i -E "s/(newTag: ).*/\1${TAG}/" "${KFILE}"
else
  sed -i.bak -E "s/(newTag: ).*/\1${TAG}/" "${KFILE}" && rm -f "${KFILE}.bak"
fi

echo "== ${GROUP} 镜像已更新为: ${TAG} =="
grep -A2 "images:" "${KFILE}" | head -4
echo "== 确认无误后提交 Git（ArgoCD 将自动同步）；如需立即生效: deploy-group.sh ${GROUP} apply =="
