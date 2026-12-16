#!/usr/bin/env bash
# ascend-acjob —— 申请 / 释放 AscendJob（MindXDL）容器的命令行工具
#
#   ./acjob.sh create  -n my-job -i <镜像>          # 申请（1 Master + N Worker）
#   ./acjob.sh status  -n my-job                    # 看 acjob + pod
#   ./acjob.sh why     -n my-job                    # Pending 时看调度器事件
#   ./acjob.sh exec    -n my-job                    # 进 Master 容器
#   ./acjob.sh delete  -n my-job                    # 释放
#   ./acjob.sh render  -n my-job -i <镜像>          # 只渲染 yaml，不提交
#   ./acjob.sh ls                                   # 列出 namespace 下所有 acjob
#   ./acjob.sh free   -z <zone>                     # 列出该 zone 里整机空闲的节点
#
# 优先级（从低到高）：
#   内置默认 < profiles/default.env < --profile <name> < 环境变量 ACJOB_* < 命令行参数
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="${PROFILE_DIR:-$SCRIPT_DIR/profiles}"

VARS="ACJOB_NAME ACJOB_NAMESPACE ACJOB_IMAGE ACJOB_SP_BLOCK ACJOB_MIN_AVAILABLE \
ACJOB_WORKER_REPLICAS ACJOB_NPU_PER_POD ACJOB_QUEUE ACJOB_ZONE ACJOB_ACCELERATOR_TYPE \
ACJOB_ACCELERATOR ACJOB_HOST_ARCH ACJOB_PRIORITY_CLASS ACJOB_DSHM_SIZE ACJOB_HPFS_PATH \
ACJOB_COMMAND_MASTER ACJOB_COMMAND_WORKER ACJOB_WORKING_DIR_MASTER ACJOB_WORKING_DIR_WORKER \
ACJOB_PATCH_FILE ACJOB_PATCH_DIR"

usage() {
  cat <<'EOF'
用法: acjob.sh <命令> [选项]

命令:
  create      申请 acjob（1 Master + N Worker）
  delete      释放 acjob（pod 一起删）
  recreate    先删后建（换镜像 / 改规格时用）
  render      只渲染 yaml 打印出来，不提交（等价于 create --dry-run）
  status      看 acjob + pod 状态
  why         Pending 时看 Master pod 的调度事件
  exec        进 Master 容器（<name>-master-0）
  ls          列出该 namespace 下所有 acjob
  free        列出指定 zone 里没有被任何 pod 占用的节点

选项:
  -n, --name <name>          acjob 名字（k8s 名字规则：小写字母/数字/连字符，≤63）
  -N, --namespace <ns>       namespace
  -i, --image <image>        容器镜像
  -w, --workers <n>          Worker 副本数（默认 3 → 共 4 台）
  -b, --sp-block <n>         sp-block（默认 = NPU/节点 × (1+workers)）
  -a, --min-available <n>    minAvailable（默认 = 1+workers）
  -z, --zone <zone>          nodeSelector 的 zone
  -p, --profile <name>       额外加载 profiles/<name>.env
  -k, --kubectl <cmd>        kubectl 命令（默认 kubectl；需要提权时用 "sudo kubectl"）
      --no-default-profile   不加载 profiles/default.env
      --dry-run              只渲染，不提交
  -h, --help                 显示本帮助

环境变量: ACJOB_NAME ACJOB_NAMESPACE ACJOB_IMAGE ACJOB_SP_BLOCK ACJOB_MIN_AVAILABLE
          ACJOB_WORKER_REPLICAS ACJOB_NPU_PER_POD ACJOB_QUEUE ACJOB_ZONE
          ACJOB_ACCELERATOR_TYPE ACJOB_ACCELERATOR ACJOB_HOST_ARCH ACJOB_PRIORITY_CLASS
          ACJOB_DSHM_SIZE ACJOB_HPFS_PATH ACJOB_COMMAND_MASTER ACJOB_COMMAND_WORKER
          ACJOB_WORKING_DIR_MASTER ACJOB_WORKING_DIR_WORKER ACJOB_TEMPLATE KUBECTL
          ACJOB_PATCH_FILE（容器内 patch 路径，设了就自动打）ACJOB_PATCH_DIR（默认 /vllm-workspace/vllm-ascend）
EOF
}

# ---------- 解析参数 ----------
CMD="${1:-}"
[ -n "$CMD" ] || { usage; exit 1; }
shift || true
case "$CMD" in -h|--help|help) usage; exit 0 ;; esac

PROFILE=""; NO_DEFAULT_PROFILE=0; DRY_RUN=0
FLAG_NAME=""; FLAG_NS=""; FLAG_IMAGE=""; FLAG_WORKERS=""
FLAG_SP_BLOCK=""; FLAG_MIN_AVAIL=""; FLAG_ZONE=""; FLAG_KUBECTL=""
while [ $# -gt 0 ]; do
  case "$1" in
    -n|--name)          FLAG_NAME="$2"; shift 2 ;;
    -N|--namespace)     FLAG_NS="$2"; shift 2 ;;
    -i|--image)         FLAG_IMAGE="$2"; shift 2 ;;
    -w|--workers)       FLAG_WORKERS="$2"; shift 2 ;;
    -b|--sp-block)      FLAG_SP_BLOCK="$2"; shift 2 ;;
    -a|--min-available) FLAG_MIN_AVAIL="$2"; shift 2 ;;
    -z|--zone)          FLAG_ZONE="$2"; shift 2 ;;
    -p|--profile)       PROFILE="$2"; shift 2 ;;
    -k|--kubectl)       FLAG_KUBECTL="$2"; shift 2 ;;
    --no-default-profile) NO_DEFAULT_PROFILE=1; shift ;;
    --dry-run)          DRY_RUN=1; shift ;;
    -h|--help)          usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 1 ;;
  esac
done

# ---------- profile 加载（只认 ACJOB_* / KUBECTL，不执行任意代码） ----------
is_set() { eval "[ -n \"\${$1+x}\" ]"; }

load_profile() {
  local f="$1" line key val
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    key="$(printf '%s' "$key" | tr -d '[:space:]')"
    case "$key" in ACJOB_*|KUBECTL) ;; *) continue ;; esac
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    # 调用时已经导出的环境变量优先，profile 不覆盖
    if is_set "$key"; then continue; fi
    eval "$key=\$val"
    export "$key"
  done < "$f"
}

if [ "$NO_DEFAULT_PROFILE" -eq 0 ]; then load_profile "$PROFILE_DIR/default.env"; fi
if [ -n "$PROFILE" ]; then
  [ -f "$PROFILE_DIR/$PROFILE.env" ] || { echo "profile 不存在: $PROFILE_DIR/$PROFILE.env" >&2; exit 1; }
  load_profile "$PROFILE_DIR/$PROFILE.env"
fi

# ---------- 内置默认值（只填还没设置的） ----------
set_default() { if ! is_set "$1"; then eval "$1=\$2"; export "$1"; fi; }

set_default ACJOB_NAME ""
set_default ACJOB_NAMESPACE lql
set_default ACJOB_IMAGE ""
set_default ACJOB_SP_BLOCK ""
set_default ACJOB_MIN_AVAILABLE ""
set_default ACJOB_WORKER_REPLICAS 3
set_default ACJOB_NPU_PER_POD 16
set_default ACJOB_QUEUE default
set_default ACJOB_ZONE nlp-exp
set_default ACJOB_ACCELERATOR_TYPE module-a3-16
set_default ACJOB_ACCELERATOR huawei-Ascend910
set_default ACJOB_HOST_ARCH huawei-arm
set_default ACJOB_PRIORITY_CLASS system-cluster-critical
set_default ACJOB_DSHM_SIZE 500Gi
set_default ACJOB_HPFS_PATH /hpfs
set_default ACJOB_COMMAND_MASTER 'echo 1; sleep Infinity;'
set_default ACJOB_COMMAND_WORKER 'echo 1; sleep Infinity;'
set_default ACJOB_WORKING_DIR_MASTER ""
set_default ACJOB_WORKING_DIR_WORKER ""
set_default ACJOB_PATCH_FILE ""
set_default ACJOB_PATCH_DIR "/vllm-workspace/vllm-ascend"
set_default KUBECTL kubectl
TEMPLATE="${ACJOB_TEMPLATE:-$SCRIPT_DIR/templates/ascendjob.yaml}"

# ---------- 命令行参数覆盖（优先级最高） ----------
if [ -n "$FLAG_NAME" ];     then ACJOB_NAME="$FLAG_NAME"; fi
if [ -n "$FLAG_NS" ];       then ACJOB_NAMESPACE="$FLAG_NS"; fi
if [ -n "$FLAG_IMAGE" ];    then ACJOB_IMAGE="$FLAG_IMAGE"; fi
if [ -n "$FLAG_WORKERS" ];  then ACJOB_WORKER_REPLICAS="$FLAG_WORKERS"; fi
if [ -n "$FLAG_SP_BLOCK" ]; then ACJOB_SP_BLOCK="$FLAG_SP_BLOCK"; fi
if [ -n "$FLAG_MIN_AVAIL" ]; then ACJOB_MIN_AVAILABLE="$FLAG_MIN_AVAIL"; fi
if [ -n "$FLAG_ZONE" ];     then ACJOB_ZONE="$FLAG_ZONE"; fi
if [ -n "$FLAG_KUBECTL" ];  then KUBECTL="$FLAG_KUBECTL"; fi

# ---------- 派生值 ----------
TOTAL_PODS=$((1 + ACJOB_WORKER_REPLICAS))
TOTAL_NPU=$((TOTAL_PODS * ACJOB_NPU_PER_POD))
if [ -z "$ACJOB_SP_BLOCK" ];      then ACJOB_SP_BLOCK="$TOTAL_NPU"; fi
if [ -z "$ACJOB_MIN_AVAILABLE" ]; then ACJOB_MIN_AVAILABLE="$TOTAL_PODS"; fi

# workingDir 必须是宿主机上真实存在的目录（hostPath 挂载），否则 pod 起不来
if [ -z "$ACJOB_WORKING_DIR_MASTER" ]; then
  if [ -d "$SCRIPT_DIR/pnode" ]; then ACJOB_WORKING_DIR_MASTER="$SCRIPT_DIR/pnode"; else ACJOB_WORKING_DIR_MASTER="$SCRIPT_DIR"; fi
fi
if [ -z "$ACJOB_WORKING_DIR_WORKER" ]; then
  if [ -d "$SCRIPT_DIR/dnode" ]; then ACJOB_WORKING_DIR_WORKER="$SCRIPT_DIR/dnode"; else ACJOB_WORKING_DIR_WORKER="$SCRIPT_DIR"; fi
fi

for v in $VARS; do export "$v"; done
KUBECTL_CMD=($KUBECTL)

# ---------- nodeSelector：只渲染非空项 ----------
# 旧集群/新集群标签不同（比如旧集群只有 zone=nlp-others，没有 accelerator-type），
# 填空值会要求节点带空标签导致 NodeAffinity 失败，所以空项直接不输出。
ACJOB_NODE_SELECTOR=""
for kv in "accelerator-type=$ACJOB_ACCELERATOR_TYPE" "accelerator=$ACJOB_ACCELERATOR" "host-arch=$ACJOB_HOST_ARCH" "zone=$ACJOB_ZONE"; do
  k="${kv%%=*}"; v="${kv#*=}"
  if [ -n "$v" ]; then
    ACJOB_NODE_SELECTOR="${ACJOB_NODE_SELECTOR}            ${k}: ${v}
"
  fi
done
export ACJOB_NODE_SELECTOR

# ---------- 可选：容器启动时自动打 patch ----------
# ACJOB_PATCH_FILE  容器内可见的 patch 路径（必须落在已挂载的 /hpfs 上）
#                   只给文件名时，自动解析成 <仓库>/patches/<文件名>
# ACJOB_PATCH_DIR   打 patch 的目标目录（默认 /vllm-workspace/vllm-ascend）
# 优先 git apply，失败再退回 patch -p1 -N（已打过会跳过）；任何失败都不阻止容器起来，
# 结果看 kubectl logs <pod> 里的 [acjob-patch] 行。
if [ -n "$ACJOB_PATCH_FILE" ]; then
  if [[ "$ACJOB_PATCH_FILE" != */* ]]; then
    ACJOB_PATCH_FILE="$SCRIPT_DIR/patches/$ACJOB_PATCH_FILE"
  fi
  if [ ! -f "$ACJOB_PATCH_FILE" ]; then
    echo "[warn] patch 文件不存在: $ACJOB_PATCH_FILE" >&2
  fi
  case "$ACJOB_PATCH_FILE" in
    "$ACJOB_HPFS_PATH"/*) ;;
    *) echo "[warn] patch 不在 $ACJOB_HPFS_PATH 下，容器里可能读不到: $ACJOB_PATCH_FILE" >&2 ;;
  esac
  PATCH_PREFIX="echo 1; cd $ACJOB_PATCH_DIR && { git apply $ACJOB_PATCH_FILE || patch -p1 -N < $ACJOB_PATCH_FILE || echo [acjob-patch] FAILED; }; echo [acjob-patch] done; "
  ACJOB_COMMAND_MASTER="${PATCH_PREFIX}${ACJOB_COMMAND_MASTER}"
  ACJOB_COMMAND_WORKER="${PATCH_PREFIX}${ACJOB_COMMAND_WORKER}"
  export ACJOB_COMMAND_MASTER ACJOB_COMMAND_WORKER
fi

require() {
  if [ -z "$2" ]; then
    echo "缺少必填参数 $1（用 $3 指定）" >&2
    exit 1
  fi
}

render() {
  [ -f "$TEMPLATE" ] || { echo "模板不存在: $TEMPLATE" >&2; exit 1; }
  envsubst < "$TEMPLATE"
}

case "$CMD" in
  render|apply)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    require ACJOB_IMAGE "$ACJOB_IMAGE" "-i/--image"
    render
    ;;

  create)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    require ACJOB_IMAGE "$ACJOB_IMAGE" "-i/--image"
    if [ "$ACJOB_SP_BLOCK" != "$TOTAL_NPU" ]; then
      echo "[warn] sp-block=$ACJOB_SP_BLOCK 与 NPU 总数 $TOTAL_NPU 不一致，调度可能凑不出 super-pod" >&2
    fi
    if [ "$DRY_RUN" -eq 1 ]; then render; else render | "${KUBECTL_CMD[@]}" create -f -; fi
    ;;

  delete)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    render | "${KUBECTL_CMD[@]}" delete -f - --ignore-not-found
    ;;

  recreate)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    require ACJOB_IMAGE "$ACJOB_IMAGE" "-i/--image"
    if [ "$DRY_RUN" -eq 1 ]; then render; exit 0; fi
    render | "${KUBECTL_CMD[@]}" delete -f - --ignore-not-found
    render | "${KUBECTL_CMD[@]}" create -f -
    ;;

  status)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    echo "== AscendJob =="
    "${KUBECTL_CMD[@]}" get ascendjob "$ACJOB_NAME" -n "$ACJOB_NAMESPACE" 2>/dev/null || echo "（acjob $ACJOB_NAME 不存在）"
    echo "== Pods =="
    { "${KUBECTL_CMD[@]}" get pod -n "$ACJOB_NAMESPACE" -o wide 2>/dev/null | head -1
      "${KUBECTL_CMD[@]}" get pod -n "$ACJOB_NAMESPACE" -o wide 2>/dev/null | grep -- "$ACJOB_NAME" || echo "（没有 pod）"; }
    ;;

  why)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    "${KUBECTL_CMD[@]}" describe pod "${ACJOB_NAME}-master-0" -n "$ACJOB_NAMESPACE" 2>/dev/null | tail -25 \
      || echo "（pod ${ACJOB_NAME}-master-0 不存在）"
    ;;

  exec)
    require ACJOB_NAME "$ACJOB_NAME" "-n/--name"
    "${KUBECTL_CMD[@]}" exec -it "${ACJOB_NAME}-master-0" -n "$ACJOB_NAMESPACE" -- bash
    ;;

  ls|list)
    "${KUBECTL_CMD[@]}" get ascendjob -n "$ACJOB_NAMESPACE"
    ;;

  free)
    comm -23 \
      <("${KUBECTL_CMD[@]}" get node -l "zone=$ACJOB_ZONE" -o name | cut -d/ -f2 | sort) \
      <("${KUBECTL_CMD[@]}" get pod -A -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
    ;;

  *)
    echo "未知命令: $CMD" >&2
    usage
    exit 1
    ;;
esac
