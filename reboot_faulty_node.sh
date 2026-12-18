#!/usr/bin/env bash
set -euo pipefail

# ================= 可按需调整的配置 =================
NAMESPACE="${NAMESPACE:-default}"
SSH_USER="${SSH_USER:-user}"
SSH_PASS="${SSH_PASS:-Admin@9000}"
ROUTER_PORT="${ROUTER_PORT:-30002}"
WORKER_PORT="${WORKER_PORT:-8000}"
DEFAULT_PREFILL_LABEL="glm51_1_prefill"

# 超时配置（秒）
PENDING_TIMEOUT=180
REBOOT_TIMEOUT=600
DEVICE_PLUGIN_TIMEOUT=180
SCHEDULE_TIMEOUT=90
POD_READY_TIMEOUT=600
# ====================================================

log()  { echo -e "[$(date '+%F %T')] [INFO]  $*"; }
warn() { echo -e "[$(date '+%F %T')] [WARN]  $*" >&2; }
err()  { echo -e "[$(date '+%F %T')] [ERROR] $*" >&2; }

LABEL_REMOVED=0
LABEL_RESTORED=0
NODE_NAME=""
DEPLOY_LABEL=""

on_exit() {
    local rc=$?
    if (( rc != 0 && LABEL_REMOVED == 1 && LABEL_RESTORED == 0 )); then
        err "脚本异常退出 (exit=${rc})！注意：节点 ${NODE_NAME} 的 deployment 标签尚未打回！"
        err "如需手动恢复标签，可执行："
        err "  kubectl label node ${NODE_NAME} deployment=${DEPLOY_LABEL} --overwrite"
    fi
}
trap on_exit EXIT

# 1. 检查参数：是否输入故障机器名
if [[ $# -lt 1 || -z "${1:-}" ]]; then
    err "请指定出现问题的机器名（K8s Node 名称），例如："
    echo "  $0 wdcc03"
    exit 1
fi
NODE_NAME="$1"

# 2. 检查运行环境依赖
if ! command -v kubectl >/dev/null 2>&1; then
    err "当前环境没有安装 kubectl，请先配置好 kubectl 后再运行此脚本。"
    exit 1
fi

for cmd in curl sshpass python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        err "当前环境缺少依赖命令: $cmd，请先安装后再运行。"
        exit 1
    fi
done

# 检查 Node 是否存在并获取节点 IP
if ! kubectl get node "${NODE_NAME}" >/dev/null 2>&1; then
    err "集群中未找到节点: ${NODE_NAME}"
    kubectl get node -o wide
    exit 1
fi

NODE_IP="$(kubectl get node "${NODE_NAME}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
if [[ -z "${NODE_IP}" ]]; then
    err "无法从 kubectl get node 获取节点 ${NODE_NAME} 的 InternalIP。"
    exit 1
fi
log "目标故障节点: ${NODE_NAME} (IP: ${NODE_IP})"

# 3. 检查节点上的 sglang worker Pod 类型（全量扫描，防止混布漏检 decode）
log "检查节点 ${NODE_NAME} 上运行的 sglang Pod..."
WORKER_PODS="$(kubectl get pod -n "${NAMESPACE}" \
    --field-selector "spec.nodeName=${NODE_NAME}" \
    -o custom-columns='NAME:.metadata.name' --no-headers \
    | grep -E 'workers.*(prefill|decode)' || true)"

if [[ -z "${WORKER_PODS}" ]]; then
    err "在节点 ${NODE_NAME} (namespace: ${NAMESPACE}) 上未找到正在运行的 sglang prefill/decode Pod（如果此前已摘除标签导致 Pod 处于 Pending，请先确认状态）。"
    log "当前集群 sglang Pod 分布如下："
    kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|workers|router' || true
    exit 1
fi

if printf '%s\n' "${WORKER_PODS}" | grep -q 'decode'; then
    DECODE_POD="$(printf '%s\n' "${WORKER_PODS}" | grep 'decode' | head -n 1)"
    err "节点 ${NODE_NAME} 运行着 decode Pod (${DECODE_POD})！"
    err "当前集群为 3p1d 架构，下线 decode 节点会直接导致整个服务不可用。"
    err "请勿使用单机故障重启脚本，请直接调用【重启整个集群服务】的脚本 (restart_cluster.sh)。"
    exit 1
fi

PREFILL_COUNT="$(printf '%s\n' "${WORKER_PODS}" | grep -c 'prefill' || true)"
if (( PREFILL_COUNT != 1 )); then
    err "节点 ${NODE_NAME} 上匹配到 ${PREFILL_COUNT} 个 prefill Pod，预期为 1 个，脚本中止以防误操作："
    printf '%s\n' "${WORKER_PODS}"
    exit 1
fi

SGLANG_POD="$(printf '%s\n' "${WORKER_PODS}" | grep 'prefill' | head -n 1)"
OLD_POD_UID="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.metadata.uid}')"
OLD_POD_IP="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.status.podIP}')"
log "确认节点 ${NODE_NAME} 为 prefill 节点，对应 Pod: ${SGLANG_POD} (IP: ${OLD_POD_IP:-未知}, UID: ${OLD_POD_UID})"

# 记录当前节点上的 deployment 标签值（用于重启后打回）
ORIG_DEPLOY_LABEL="$(kubectl get node "${NODE_NAME}" -o jsonpath='{.metadata.labels.deployment}')"
if [[ -z "${ORIG_DEPLOY_LABEL}" ]]; then
    warn "节点 ${NODE_NAME} 当前没有 deployment 标签，重启后将使用默认值: ${DEFAULT_PREFILL_LABEL}"
    DEPLOY_LABEL="${DEFAULT_PREFILL_LABEL}"
else
    DEPLOY_LABEL="${ORIG_DEPLOY_LABEL}"
    log "记录原节点标签: deployment=${DEPLOY_LABEL}"
fi

# 获取 Running 且非 Terminating 的 Router IP
ROUTER_IP="${ROUTER_IP:-$(kubectl get pod -n "${NAMESPACE}" \
    -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,IP:.status.podIP,DEL:.metadata.deletionTimestamp' \
    --no-headers \
    | awk '$1 ~ /router/ && $2=="Running" && $3!="<none>" && $4=="<none>" {print $3; exit}')}"

if [[ -z "${ROUTER_IP}" ]]; then
    err "未能自动获取到运行中的 sglang router Pod IP，请检查 router 状态或通过环境变量 ROUTER_IP 指定。"
    exit 1
fi
ROUTER_BASE_URL="http://${ROUTER_IP}:${ROUTER_PORT}"
log "检测到 Router 地址: ${ROUTER_BASE_URL}"

# 3.1 从 Router 查询并删除对应 worker（优先按 pod-name 匹配，其次按 POD_IP / NODE_IP）
log "从 Router 查询 worker 列表 (${ROUTER_BASE_URL}/workers)..."
WORKERS_JSON="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 30 "${ROUTER_BASE_URL}/workers")"

WORKER_INFO="$(python3 -c '
import json, sys
from urllib.parse import urlparse

pod_name = sys.argv[1]
pod_ip = sys.argv[2]
node_ip = sys.argv[3]
default_port = sys.argv[4]
raw = sys.stdin.read().strip()
data = json.loads(raw) if raw else []
workers = data.get("workers", []) if isinstance(data, dict) else data

target_ips = {ip for ip in (pod_ip, node_ip) if ip}
matched = None
for w in workers:
    labels = w.get("labels") or {}
    if labels.get("smg.ai/pod-name") == pod_name:
        matched = w
        break
if not matched:
    for w in workers:
        url = str(w.get("url", ""))
        parsed = urlparse(url if "://" in url else f"http://{url}")
        if parsed.hostname in target_ips:
            matched = w
            break

if not matched:
    print("NOT_FOUND")
else:
    wid = str(matched.get("id") or "")
    url = str(matched.get("url") or f"http://{pod_ip or node_ip}:{default_port}")
    bport = matched.get("bootstrap_port")
    if bport is None and isinstance(matched.get("metadata"), dict):
        bport = matched["metadata"].get("bootstrap_port")
    if bport is None and isinstance(matched.get("worker_type"), dict):
        bport = matched["worker_type"].get("bootstrap_port")
    print(f"{wid}|{url}|{'' if bport is None else bport}")
' "${SGLANG_POD}" "${OLD_POD_IP}" "${NODE_IP}" "${WORKER_PORT}" <<< "${WORKERS_JSON}")"

WORKER_URL="http://${OLD_POD_IP:-${NODE_IP}}:${WORKER_PORT}"
BOOTSTRAP_PORT=""

if [[ "${WORKER_INFO}" == "NOT_FOUND" ]]; then
    warn "Router 中未找到 ${SGLANG_POD} (${OLD_POD_IP:-${NODE_IP}}) 对应的 worker（可能此前已被摘除），跳过 DELETE 步骤。"
else
    IFS='|' read -r WORKER_ID WORKER_URL BOOTSTRAP_PORT <<< "${WORKER_INFO}"
    if [[ -z "${WORKER_ID}" ]]; then
        err "匹配到 worker (${WORKER_URL}) 但缺少 id 字段，无法执行 DELETE，请检查 /workers 响应。"
        exit 1
    fi
    log "找到 Router worker: id=${WORKER_ID}, url=${WORKER_URL}, bootstrap_port=${BOOTSTRAP_PORT:-auto}"
    log "正在从 Router 摘除该 worker..."
    DEL_RESP="$(curl --noproxy '*' -sS --connect-timeout 10 --max-time 30 -w '\n%{http_code}' -X DELETE "${ROUTER_BASE_URL}/workers/${WORKER_ID}")"
    DEL_CODE="$(printf '%s\n' "${DEL_RESP}" | tail -n 1)"
    DEL_BODY="$(printf '%s\n' "${DEL_RESP}" | sed '$d')"
    if [[ ! "${DEL_CODE}" =~ ^2 ]]; then
        err "从 Router 摘除 worker 失败 (HTTP ${DEL_CODE}): ${DEL_BODY}"
        exit 1
    fi
    log "已从 Router 摘除 worker (${WORKER_ID})，响应 (HTTP ${DEL_CODE}): ${DEL_BODY}"
fi

# 3.2 删除节点上的 deployment 标签（不吞错，删后复查）
if [[ -n "${ORIG_DEPLOY_LABEL}" ]]; then
    log "删除节点 ${NODE_NAME} 的 deployment 标签..."
    kubectl label node "${NODE_NAME}" deployment-
    CHECK_LABEL="$(kubectl get node "${NODE_NAME}" -o jsonpath='{.metadata.labels.deployment}')"
    if [[ -n "${CHECK_LABEL}" ]]; then
        err "节点 ${NODE_NAME} 的 deployment 标签删除后仍存在 (${CHECK_LABEL})，中止以防 Pod 重调回本机。"
        exit 1
    fi
    LABEL_REMOVED=1
fi

# 3.3 删除 sglang Pod
log "删除 sglang Pod: ${SGLANG_POD}..."
kubectl delete pod -n "${NAMESPACE}" "${SGLANG_POD}" --wait=false

# 4. 等待旧 Pod 销毁、新 Pod 重建且处于未调度的 Pending 状态
log "等待 ${SGLANG_POD} 重建并进入未调度的 Pending 状态（超时 ${PENDING_TIMEOUT}s）..."
elapsed=0
while true; do
    POD_STATE="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" \
        -o jsonpath='{.metadata.uid}|{.metadata.deletionTimestamp}|{.spec.nodeName}|{.status.phase}' 2>/dev/null || true)"
    IFS='|' read -r CUR_UID CUR_DEL CUR_NODE CUR_PHASE <<< "${POD_STATE}"
    if [[ -n "${CUR_UID}" && "${CUR_UID}" != "${OLD_POD_UID}" && -z "${CUR_DEL}" && -z "${CUR_NODE}" && "${CUR_PHASE}" == "Pending" ]]; then
        log "新 Pod ${SGLANG_POD} (UID: ${CUR_UID}) 已重建并处于未调度的 Pending 状态。"
        break
    fi
    if (( elapsed >= PENDING_TIMEOUT )); then
        err "等待 Pod ${SGLANG_POD} 重建并进入 Pending 超时（当前: uid=${CUR_UID:-无}, node=${CUR_NODE:-无}, phase=${CUR_PHASE:-NotFound}）。"
        kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o wide || true
        exit 1
    fi
    sleep 3
    elapsed=$((elapsed + 3))
done

# 4.1 SSH 登录故障机记录 boot_id 并执行 reboot（密码不进入远程命令行）
SSH_OPTS=(
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=10
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=3
    -o LogLevel=ERROR
)

log "通过 SSH 连接 ${SSH_USER}@${NODE_IP} 获取当前 boot_id..."
OLD_BOOT_ID="$(SSHPASS="${SSH_PASS}" sshpass -e ssh "${SSH_OPTS[@]}" "${SSH_USER}@${NODE_IP}" "cat /proc/sys/kernel/random/boot_id")"
log "重启前 boot_id: ${OLD_BOOT_ID}"

log "在 ${NODE_NAME} (${NODE_IP}) 上执行 sudo reboot..."
if ! printf '%s\n' "${SSH_PASS}" | SSHPASS="${SSH_PASS}" sshpass -e ssh "${SSH_OPTS[@]}" "${SSH_USER}@${NODE_IP}" \
    "sudo -S -p '' sh -c 'nohup sh -c \"sleep 2; /sbin/reboot || systemctl reboot\" </dev/null >/dev/null 2>&1 &'"; then
    err "在 ${NODE_NAME} (${NODE_IP}) 上执行 sudo reboot 失败，请检查 SSH 用户/sudo 密码或权限。"
    exit 1
fi
log "已下发 reboot 命令，等待机器重启..."

# 5. 等待机器重启完成（直到拿到全新的 boot_id）
log "等待 ${NODE_NAME} (${NODE_IP}) 完成重启并恢复 SSH 连接（超时 ${REBOOT_TIMEOUT}s）..."
sleep 15
elapsed=15
while true; do
    NEW_BOOT_ID="$(SSHPASS="${SSH_PASS}" sshpass -e ssh "${SSH_OPTS[@]}" "${SSH_USER}@${NODE_IP}" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true)"
    if [[ -n "${NEW_BOOT_ID}" && "${NEW_BOOT_ID}" != "${OLD_BOOT_ID}" ]]; then
        log "节点已重启完成，SSH 已恢复（新 boot_id: ${NEW_BOOT_ID}）。"
        break
    fi
    if (( elapsed >= REBOOT_TIMEOUT )); then
        err "等待节点 ${NODE_NAME} (${NODE_IP}) 重启超时（${REBOOT_TIMEOUT}s）。"
        exit 1
    fi
    sleep 10
    elapsed=$((elapsed + 10))
done

# 等待 K8s 节点 kubelet 重新上报新的 bootID 且状态 Ready
log "等待 K8s 节点 ${NODE_NAME} 同步新 bootID 并变为 Ready..."
elapsed=0
while true; do
    NODE_STATE="$(kubectl get node "${NODE_NAME}" \
        -o jsonpath='{.status.nodeInfo.bootID}|{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    IFS='|' read -r K8S_BOOT_ID NODE_READY <<< "${NODE_STATE}"
    if [[ "${NODE_READY}" == "True" && "${K8S_BOOT_ID}" == "${NEW_BOOT_ID}" ]]; then
        log "K8s 节点 ${NODE_NAME} 状态已 Ready 且 bootID 已同步 (${K8S_BOOT_ID})。"
        break
    fi
    if (( elapsed >= 300 )); then
        err "节点 ${NODE_NAME} SSH 已恢复，但 K8s 状态长时间未同步 Ready（Ready=${NODE_READY:-未知}, K8s bootID=${K8S_BOOT_ID:-未知}）。"
        kubectl describe node "${NODE_NAME}" | tail -n 30
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

# 5.1 重启该节点上的 device-plugin
log "查找节点 ${NODE_NAME} 上的 device-plugin Pod..."
DP_LIST="$(kubectl get pod -A --field-selector "spec.nodeName=${NODE_NAME}" \
    -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name' --no-headers \
    | grep -i 'device' || true)"

EXPECTED_DP="$(printf '%s\n' "${DP_LIST}" | awk 'NF > 0 {c++} END {print c+0}')"
if (( EXPECTED_DP == 0 )); then
    warn "未在节点 ${NODE_NAME} 上找到包含 device 关键字的 Pod，跳过重启 device-plugin。"
else
    while read -r DP_NS DP_NAME; do
        [[ -z "${DP_NAME}" ]] && continue
        log "删除 device-plugin Pod: ${DP_NS}/${DP_NAME}"
        kubectl delete pod -n "${DP_NS}" "${DP_NAME}" --ignore-not-found
    done <<< "${DP_LIST}"

    log "等待节点 ${NODE_NAME} 上的 ${EXPECTED_DP} 个 device-plugin 全部重建并 Ready..."
    elapsed=0
    while true; do
        DP_STATUS="$(kubectl get pod -A --field-selector "spec.nodeName=${NODE_NAME}" \
            -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,READY:.status.conditions[?(@.type=="Ready")].status,DEL:.metadata.deletionTimestamp' \
            --no-headers | grep -i 'device' || true)"

        TOTAL_DP="$(printf '%s\n' "${DP_STATUS}" | awk 'NF > 0 {c++} END {print c+0}')"
        READY_DP="$(printf '%s\n' "${DP_STATUS}" | awk '$2=="Running" && $3=="True" && $4=="<none>" {c++} END {print c+0}')"

        if (( READY_DP >= EXPECTED_DP && READY_DP == TOTAL_DP )); then
            log "device-plugin 已全部恢复 Ready (${READY_DP}/${EXPECTED_DP})。"
            break
        fi
        if (( elapsed >= DEVICE_PLUGIN_TIMEOUT )); then
            err "等待 device-plugin Ready 超时 (${READY_DP}/${EXPECTED_DP})，当前状态："
            kubectl get pod -A --field-selector "spec.nodeName=${NODE_NAME}" -o wide | grep -iE 'NAME|device' || true
            exit 1
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
fi

# 校验节点可调度 GPU 数（等待 device-plugin 上报）
GPU_ALLOC="$(kubectl get node "${NODE_NAME}" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null || true)"
log "当前节点 ${NODE_NAME} 可调度 GPU 数: ${GPU_ALLOC:-0}"
if ! [[ "${GPU_ALLOC}" =~ ^[1-9][0-9]*$ ]]; then
    err "节点 ${NODE_NAME} 可调度 GPU 数异常 (${GPU_ALLOC:-0})，暂不打回标签，请检查 nvidia-device-plugin 与 nvidia-smi。"
    exit 1
fi

# 6. 重新给节点打回标签
log "给节点 ${NODE_NAME} 重新打回标签: deployment=${DEPLOY_LABEL}"
kubectl label node "${NODE_NAME}" "deployment=${DEPLOY_LABEL}" --overwrite
LABEL_RESTORED=1

# 6.1 检查 Pod 是否成功调度到节点（以 spec.nodeName 非空为准，避免拉镜像/Init 期间 phase=Pending 误判）
log "等待 Pod ${SGLANG_POD} 调度到节点（超时 ${SCHEDULE_TIMEOUT}s）..."
elapsed=0
while true; do
    SCHED_NODE="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)"
    PHASE="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [[ -n "${SCHED_NODE}" ]]; then
        log "Pod ${SGLANG_POD} 已调度到节点 ${SCHED_NODE}（当前阶段: ${PHASE}）。"
        if [[ "${SCHED_NODE}" != "${NODE_NAME}" ]]; then
            warn "注意：Pod ${SGLANG_POD} 调度到了 ${SCHED_NODE} 而非目标节点 ${NODE_NAME}，请确认集群调度情况。"
        fi
        break
    fi
    if (( elapsed >= SCHEDULE_TIMEOUT )); then
        err "Pod ${SGLANG_POD} 在 ${SCHEDULE_TIMEOUT}s 后仍未被调度（Pending），详细信息如下："
        echo "==================== kubectl describe pod ${SGLANG_POD} ===================="
        kubectl describe pod -n "${NAMESPACE}" "${SGLANG_POD}" | sed -n '/Conditions:/,$p'
        echo "==========================================================================="
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

# 6.2 等待 Pod Ready (1/1)
log "等待 Pod ${SGLANG_POD} 加载完成并变为 Ready（超时 ${POD_READY_TIMEOUT}s）..."
elapsed=0
while true; do
    POD_READY="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    if [[ "${POD_READY}" == "True" ]]; then
        log "Pod ${SGLANG_POD} 已 Ready！"
        break
    fi
    if (( elapsed >= POD_READY_TIMEOUT )); then
        err "等待 Pod ${SGLANG_POD} Ready 超时（${POD_READY_TIMEOUT}s），请检查 Pod 状态与日志："
        kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o wide
        exit 1
    fi
    sleep 10
    elapsed=$((elapsed + 10))
done

# 6.3 重新注册回 SMG Router（先检查是否已由自动发现注册，避免 409 误报）
NEW_POD_IP="$(kubectl get pod -n "${NAMESPACE}" "${SGLANG_POD}" -o jsonpath='{.status.podIP}')"
if [[ -n "${NEW_POD_IP}" ]]; then
    WORKER_URL="http://${NEW_POD_IP}:${WORKER_PORT}"
fi

ALREADY_REG="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 30 "${ROUTER_BASE_URL}/workers" 2>/dev/null | python3 -c '
import json, sys
from urllib.parse import urlparse
pod_name, pod_ip = sys.argv[1], sys.argv[2]
try:
    data = json.loads(sys.stdin.read())
except Exception:
    print("NO")
    sys.exit(0)
ws = data.get("workers", []) if isinstance(data, dict) else data
for w in ws:
    labels = w.get("labels") or {}
    parsed = urlparse(str(w.get("url", "")))
    if labels.get("smg.ai/pod-name") == pod_name or (pod_ip and parsed.hostname == pod_ip):
        print("YES")
        sys.exit(0)
print("NO")
' "${SGLANG_POD}" "${NEW_POD_IP}" || echo "NO")"

if [[ "${ALREADY_REG}" == "YES" ]]; then
    log "Router 中已检测到 ${SGLANG_POD} (${WORKER_URL})，无需重复 POST 注册。"
else
    ADD_PAYLOAD="$(python3 -c '
import json, sys
url, bport = sys.argv[1], sys.argv[2]
obj = {"url": url, "worker_type": "prefill"}
if bport.isdigit():
    obj["bootstrap_port"] = int(bport)
print(json.dumps(obj))
' "${WORKER_URL}" "${BOOTSTRAP_PORT}")"

    log "将 worker 重新注册回 Router (${ROUTER_BASE_URL}/workers): ${ADD_PAYLOAD}"
    ADD_RESP="$(curl --noproxy '*' -sS --connect-timeout 10 --max-time 30 -w '\n%{http_code}' \
        -X POST "${ROUTER_BASE_URL}/workers" \
        -H "Content-Type: application/json" \
        -d "${ADD_PAYLOAD}")"
    ADD_CODE="$(printf '%s\n' "${ADD_RESP}" | tail -n 1)"
    ADD_BODY="$(printf '%s\n' "${ADD_RESP}" | sed '$d')"

    if [[ "${ADD_CODE}" =~ ^2 ]]; then
        log "Router 注册成功 (HTTP ${ADD_CODE}): ${ADD_BODY}"
    else
        err "Router 注册失败 (HTTP ${ADD_CODE}): ${ADD_BODY}"
        exit 1
    fi
fi

log "故障机 ${NODE_NAME} 恢复流程全部完成！当前集群状态："
kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|workers|router' || true
