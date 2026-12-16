# ascend-acjob

申请 / 释放 **AscendJob（MindXDL）** 容器的命令行工具 —— 把「1 Master + N Worker 占几台 NPU 机器」这件事做成一条命令。

容器默认只是 `sleep Infinity`：**申请到 NPU 配额但不占显存**，之后 `acjob.sh exec` 进去自己起服务（vLLM / 训练 / 评测都行）。

## 依赖

- `bash`（3.2+）、`envsubst`（gettext）、`kubectl`（能访问集群；需要提权时用 `-k "sudo kubectl"`）
- 集群里已装 MindXDL（`ascendjobs.mindxdl.gitee.com` CRD）+ volcano 调度器

## 快速开始

```bash
# 申请 4 台（1 Master + 3 Worker，每台 16 卡）
./acjob.sh create -n my-job -i taphub.ai.com/library/vllm-ascend:0.32-tokenizer-cache-xing4

./acjob.sh status -n my-job          # 看 acjob + pod
./acjob.sh exec   -n my-job          # 进 Master 容器
./acjob.sh delete -n my-job          # 释放
```

先看渲染出来的 yaml 再提交：

```bash
./acjob.sh render -n my-job -i <镜像> | head -40
./acjob.sh create -n my-job -i <镜像> --dry-run
```

## 申请训练 + vLLM（DSpark 场景）

一键申请 4 台（2 训练 + 2 vLLM，各 2 节点），命名 `tele-<项目>-dspark-yfb-<用途>-2node`：

```bash
# 先看渲染 yaml（不提交）
DRY_RUN=1 ./apply-dspark.sh taphub.ai.com/library/vllm-ascend:0.27-xxx

# 提交
./apply-dspark.sh taphub.ai.com/library/vllm-ascend:0.27-xxx
```

- `tele-xing4-dspark-yfb-train-2node`：训练（1 Master + 1 Worker，torchrun 双节点）
- `tele-xing4-dspark-yfb-vllm-2node`：vLLM（2 台独立单机）

脚本会打印进容器命令（exec master / kubectl worker）。也可手动分别 create：

```bash
./acjob.sh create -p 2node -n tele-xing4-dspark-yfb-train-2node -i <镜像>
./acjob.sh create -p 2node -n tele-xing4-dspark-yfb-vllm-2node  -i <镜像>
```

> `apply-dspark.sh` 支持 `IMAGE` / `TRAIN_NAME` / `VLLM_NAME` 环境变量覆盖默认命名。

## 命令

| 命令 | 作用 |
|---|---|
| `create` | 申请 acjob（pod 一起建） |
| `delete` | 释放（`--ignore-not-found`，不存在也不报错） |
| `recreate` | 先删后建 —— **换镜像 / 改规格用这个** |
| `render` | 只渲染 yaml 打印，不提交 |
| `status` | acjob + pod 状态 |
| `why` | Pending 时看 Master pod 的调度事件（`describe` 尾部） |
| `exec` | 进 `<name>-master-0` |
| `ls` | 列出该 namespace 下所有 acjob |
| `free` | 列出该 zone 里**没有被任何 pod 占用**的节点（判断还能不能凑出 4 台） |

## 常用选项

| 选项 | 说明 | 默认 |
|---|---|---|
| `-n, --name` | acjob 名字（k8s 规则：小写字母 / 数字 / 连字符，≤63；**创建后不能改**） | 必填 |
| `-i, --image` | 容器镜像 | 必填 |
| `-N, --namespace` | namespace | `lql` |
| `-w, --workers` | Worker 副本数（总节点数 = 1 + workers） | `3` |
| `-b, --sp-block` | sp-block | `NPU/节点 × (1+workers)` |
| `-a, --min-available` | minAvailable | `1 + workers` |
| `-z, --zone` | nodeSelector 的 zone | `nlp-exp` |
| `-p, --profile` | 额外加载 `profiles/<name>.env` | — |
| `-k, --kubectl` | kubectl 命令 | `kubectl` |
| `--no-default-profile` | 不加载 `profiles/default.env` | — |
| `--dry-run` | 只渲染不提交 | — |

**优先级（从低到高）**：内置默认 → `profiles/default.env` → `--profile <name>` → 环境变量 `ACJOB_*` → 命令行参数。

```bash
# 用 2 节点 profile（sp-block 32，比 4 节点好调度）
./acjob.sh create -p 2node -n my-job-2n -i <镜像>

# 提权
./acjob.sh ls -k "sudo kubectl"

# 环境变量写法（脚本里常用）
ACJOB_NAME=my-job ACJOB_IMAGE=<镜像> ACJOB_WORKER_REPLICAS=1 ./acjob.sh create
```

## 可配置项（环境变量 / profile）

| 变量 | 默认 | 说明 |
|---|---|---|
| `ACJOB_NAMESPACE` | `lql` | namespace |
| `ACJOB_QUEUE` | `default` | volcano 队列 |
| `ACJOB_ZONE` | `nlp-exp` | nodeSelector `zone` |
| `ACJOB_ACCELERATOR_TYPE` | `module-a3-16` | nodeSelector `accelerator-type` |
| `ACJOB_ACCELERATOR` | `huawei-Ascend910` | nodeSelector `accelerator` |
| `ACJOB_HOST_ARCH` | `huawei-arm` | nodeSelector `host-arch` |
| `ACJOB_NPU_PER_POD` | `16` | 每个 pod 的 `huawei.com/Ascend910`（requests = limits） |
| `ACJOB_DSHM_SIZE` | `500Gi` | `/dev/shm`（Memory emptyDir） |
| `ACJOB_PRIORITY_CLASS` | `system-cluster-critical` | priorityClassName |
| `ACJOB_HPFS_PATH` | `/hpfs` | hostPath + 容器内挂载点 |
| `ACJOB_COMMAND_MASTER` / `_WORKER` | `echo 1; sleep Infinity;` | 容器启动命令（**别用双引号**） |
| `ACJOB_WORKING_DIR_MASTER` / `_WORKER` | `<repo>/pnode`、`<repo>/dnode`（不存在则用仓库根） | `workingDir`，**必须是宿主机上真实存在的目录** |
| `ACJOB_TEMPLATE` | `templates/ascendjob.yaml` | 模板路径 |
| `ACJOB_PATCH_FILE` | 空（不打 patch） | 容器启动时自动应用的 patch，**必须是容器内可见的路径**（放 `/hpfs` 上） |
| `ACJOB_PATCH_DIR` | `/vllm-workspace/vllm-ascend` | 打 patch 的目标目录（patch 里的 `a/` `b/` 前缀按 `-p1` 处理） |

## 容器启动时自动打 patch

设了 `ACJOB_PATCH_FILE`，容器起来后会**先打 patch 再 `sleep Infinity`**（Master / Worker 都会打）：

```bash
# patch 放在仓库的 patches/ 目录里（已随仓库提交，容器通过 /hpfs 挂载能直接读到）
# 只给文件名即可，脚本自动解析成 <仓库>/patches/<文件名>
ACJOB_PATCH_FILE=0001-fix-tree-use-torch.argmax-to-bypass-buggy-block-redu.patch \
  ./acjob.sh create -w 1 -b 32 -a 2 -n my-job -i <镜像> -k "sudo kubectl"
```

仓库自带 patch：

| 文件 | 作用 |
|---|---|
| `patches/0001-fix-tree-use-torch.argmax-to-bypass-buggy-block-redu.patch` | 修 tree spec decode：用 `torch.argmax` 绕过有 bug 的 Triton block reduction（`vllm_ascend/worker/v2/spec_decode/rejection_sampler_utils.py`） |

> 也可以给绝对路径（必须落在 `/hpfs` 下，容器才读得到）；脚本会在不满足时打 `[warn]`。

实际执行的命令（拼在 `ACJOB_COMMAND_*` 前面）：

```bash
echo 1; cd $ACJOB_PATCH_DIR && { git apply $ACJOB_PATCH_FILE || patch -p1 -N < $ACJOB_PATCH_FILE || echo [acjob-patch] FAILED; }; echo [acjob-patch] done; echo 1; sleep Infinity;
```

| 点 | 说明 |
|---|---|
| 优先 `git apply` | 失败（已打过 / 上下文不匹配）再退回 `patch -p1 -N`（`-N` = 已应用的 hunk 跳过） |
| **不会阻止容器启动** | 失败只打印 `[acjob-patch] FAILED`，容器照常 `sleep Infinity`，方便进去排查 |
| 看结果 | `kubectl logs <pod> -n <ns> \| grep acjob-patch` |
| 验证是否生效 | `kubectl exec <pod> -n <ns> -- bash -c 'cd /vllm-workspace/vllm-ascend && git diff --stat'` |
| 镜像要求 | 目标目录要存在（0.27 / 0.35 镜像都是 `/vllm-workspace/vllm-ascend`）；`git` 或 `patch` 至少有一个 |
| 想换目标目录 | 用 `ACJOB_PATCH_DIR=/path/to/repo` |

## 常见问题

**1. pod 一直 `Pending`**

```bash
./acjob.sh why  -n my-job     # 看 FailedScheduling 原文
./acjob.sh free -z nlp-exp    # 看还剩几台整机空闲
```

- `Insufficient huawei.com/Ascend910` → 空闲整机不够
- 提到 `sp-block` / super-pod → 凑不出**同一个 super-pod** 的 N 台（`sp-block` 要求这些卡同属一个 super-pod）→ 等别人释放，或改用 `-p 2node`

**2. 想换镜像**

Pod 的镜像字段虽然可以 `kubectl set image`，但我们的 pod 是 `restartPolicy: Never`，容器被 kill 后 kubelet 可能不重启；而且 AscendJob operator 可能把 spec 刷回去。**稳妥做法是 `recreate`**：

```bash
./acjob.sh recreate -n my-job -i <新镜像>
```

（会短暂释放 NPU 再重新申请，节点紧张时可能抢不回来；注意 IP 会变。）

**3. acjob 删了但 pod 还在**

```bash
kubectl get pod -n <ns> | grep <name>          # 看是 Terminating 还是残留
kubectl delete pod -n <ns> <pod 名>            # 残留就手动删
```

**4. `workingDir` 不存在 → `CreateContainerConfigError`**

`workingDir` 走 hostPath，宿主机上必须真实存在。默认用仓库下的 `pnode` / `dnode`，没有就用仓库根目录；也可以显式指定 `ACJOB_WORKING_DIR_MASTER=/hpfs/xxx`。

**5. `sp-block` 怎么算**

`sp-block = 每节点 NPU 数 × (1 + Worker 数)`。4 台 × 16 卡 = `64`；2 台 × 16 卡 = `32`。填错会在调度时凑不出 super-pod（脚本会 warn）。

## 目录结构

```
ascend-acjob/
├── acjob.sh                  # CLI 入口
├── apply-dspark.sh           # 一键申请 DSpark 训练 + vLLM 容器（各 2 节点）
├── templates/ascendjob.yaml  # AscendJob 模板（envsubst 渲染）
└── profiles/
    ├── default.env           # 默认 profile（集群/节点/资源）
    └── 2node.env             # 2 节点示例
```

## 安全说明

- profile 文件只按 `KEY=VALUE` 解析、只接受 `ACJOB_*` / `KUBECTL`，**不会 source 执行任意代码**
- 仓库里不要放任何凭据（kubeconfig / token / 私有仓库密码）；镜像拉取凭据走集群的 imagePullSecret
