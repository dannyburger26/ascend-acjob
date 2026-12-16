#!/usr/bin/env bash
# 一键申请 DSpark 训练 + vLLM 容器（各 2 节点，共 4 台 × 16 卡）
#
# 命名规则：tele-<项目>-dspark-yfb-<用途>-<结构>
#   train → tele-xing4-dspark-yfb-train-2node   训练（torchrun 双节点）
#   vllm  → tele-xing4-dspark-yfb-vllm-2node    vLLM（2 台独立单机）
#
# 用法:
#   ./apply-dspark.sh <镜像>
#   IMAGE=<镜像> ./apply-dspark.sh
#   DRY_RUN=1 ./apply-dspark.sh <镜像>      # 只渲染 yaml，不提交
#
# 可覆盖的环境变量:
#   IMAGE        镜像（必填）
#   TRAIN_NAME   训练 acjob 名（默认 tele-xing4-dspark-yfb-train-2node）
#   VLLM_NAME    vLLM acjob 名（默认 tele-xing4-dspark-yfb-vllm-2node）
#   ZONE         zone（默认 nlp-exp，透传给 acjob.sh）

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

IMAGE="${1:-${IMAGE:-}}"
[ -n "$IMAGE" ] || { echo "用法: $0 <镜像>  (或 IMAGE=<镜像> $0)" >&2; exit 1; }
TRAIN_NAME="${TRAIN_NAME:-tele-xing4-dspark-yfb-train-2node}"
VLLM_NAME="${VLLM_NAME:-tele-xing4-dspark-yfb-vllm-2node}"

if [ "${DRY_RUN:-0}" = "1" ]; then
  ./acjob.sh render -p 2node -n "$TRAIN_NAME" -i "$IMAGE"
  ./acjob.sh render -p 2node -n "$VLLM_NAME" -i "$IMAGE"
  exit 0
fi

./acjob.sh create -p 2node -n "$TRAIN_NAME" -i "$IMAGE"
./acjob.sh create -p 2node -n "$VLLM_NAME" -i "$IMAGE"

echo ""
echo "== 申请完成，状态 =="
./acjob.sh status -n "$TRAIN_NAME"
./acjob.sh status -n "$VLLM_NAME"

echo ""
echo "进容器（exec 只进 master，worker 手动 kubectl）:"
echo "  训练 master:  ./acjob.sh exec -n $TRAIN_NAME"
echo "  训练 worker:  kubectl exec -it ${TRAIN_NAME}-worker-0 -n lql -- bash"
echo "  vLLM 节点1:   kubectl exec -it ${VLLM_NAME}-master-0 -n lql -- bash"
echo "  vLLM 节点2:   kubectl exec -it ${VLLM_NAME}-worker-0 -n lql -- bash"
