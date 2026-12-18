#!/usr/bin/env bash
set -euo pipefail

# ================= 可按需调整的配置 =================
NAMESPACE="${NAMESPACE:-default}"
SE_NAMESPACE="${SE_NAMESPACE:-higress-system}"
SE_NAME="${SE_NAME:-glm}"
DEFAULT_SE_ENDPOINTS='[{"address":"glm51-router-1.default.svc.cluster.local","weight":1}]'

ROUTER_PORT="${ROUTER_PORT:-30002}"
MODEL_NAME="${MODEL_NAME:-}"   # 留空则自动从 router /v1/models 或 /workers 获取

# 目标副本数
TARGET_MOONCAKE_MASTER=3
TARGET_MOONCAKE_STORE=4
TARGET_ROUTER=1
TARGET_PREFILL=3
TARGET_DECODE=1

# 排空配置：摘流后等待 xDS 生效秒数 + 连续检测到 0 负载的次数
XDS_SETTLE_SECONDS="${XDS_SETTLE_SECONDS:-8}"
DRAIN_ZERO_STREAK_REQUIRED="${DRAIN_ZERO_STREAK_REQUIRED:-3}"

# 压测参数（20 并发、200 条、约 20480 input tokens）
STRESS_CONCURRENCY="${STRESS_CONCURRENCY:-20}"
STRESS_TOTAL_REQUESTS="${STRESS_TOTAL_REQUESTS:-200}"
STRESS_PROMPT_TOKENS="${STRESS_PROMPT_TOKENS:-20480}"
STRESS_MAX_TOKENS="${STRESS_MAX_TOKENS:-16}"
STRESS_REQ_TIMEOUT="${STRESS_REQ_TIMEOUT:-300}"

# 超时配置（秒）
DRAIN_TIMEOUT=600
SCALE_DOWN_TIMEOUT=300
MOONCAKE_READY_TIMEOUT=600
SGLANG_READY_TIMEOUT=900
ROUTER_SYNC_TIMEOUT=120
# ====================================================

log()  { echo -e "[$(date '+%F %T')] [INFO]  $*"; }
warn() { echo -e "[$(date '+%F %T')] [WARN]  $*" >&2; }
err()  { echo -e "[$(date '+%F %T')] [ERROR] $*" >&2; }

SE_DRAINED=0
SE_RESTORED=0
RESTORE_ENDPOINTS_JSON="${DEFAULT_SE_ENDPOINTS}"

on_exit() {
    local rc=$?
    if (( rc != 0 && SE_DRAINED == 1 && SE_RESTORED == 0 )); then
        err "================================================================"
        err "脚本异常中止 (exit=${rc})！ServiceEntry (${SE_NAMESPACE}/${SE_NAME}) 当前仍处于【摘流状态】！"
        err "排查修复后，可执行以下命令手动恢复流量："
        err "  kubectl -n ${SE_NAMESPACE} patch se ${SE_NAME} --type=merge -p '{\"spec\":{\"endpoints\":${RESTORE_ENDPOINTS_JSON}}}'"
        err "================================================================"
    fi
}
trap on_exit EXIT

# 0. 检查依赖
if ! command -v kubectl >/dev/null 2>&1; then
    err "当前环境没有安装 kubectl，请先配置好 kubectl 后再运行此脚本。"
    exit 1
fi

for cmd in curl python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        err "当前环境缺少依赖命令: $cmd，请先安装后再运行。"
        exit 1
    fi
done

get_router_ip() {
    local out
    if ! out="$(kubectl get pod -n "${NAMESPACE}" \
        -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,IP:.status.podIP,DEL:.metadata.deletionTimestamp' \
        --no-headers 2>/dev/null)"; then
        return 1
    fi
    printf '%s\n' "${out}" \
        | awk '$1 ~ /^glm51-router-1-/ && $2=="Running" && $3!="<none>" && $4=="<none>" {print $3; exit}'
}

# 失败返回 -1，避免误判为 0
count_pods_by_regex() {
    local regex="$1"
    local out
    if ! out="$(kubectl get pod -n "${NAMESPACE}" \
        -o custom-columns='NAME:.metadata.name' --no-headers 2>/dev/null)"; then
        echo "-1"
        return 0
    fi
    printf '%s\n' "${out}" | awk -v re="${regex}" '$1 ~ re {c++} END {print c+0}'
}

# 失败返回 -1
count_ready_pods_by_regex() {
    local regex="$1"
    local out
    if ! out="$(kubectl get pod -n "${NAMESPACE}" \
        -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,READY:.status.conditions[?(@.type=="Ready")].status,DEL:.metadata.deletionTimestamp' \
        --no-headers 2>/dev/null)"; then
        echo "-1"
        return 0
    fi
    printf '%s\n' "${out}" \
        | awk -v re="${regex}" '$1 ~ re && $2=="Running" && $3=="True" && $4=="<none>" {c++} END {print c+0}'
}

# 动态定位 RBG 中指定 role 的数组下标并带 op:test 执行 patch，避免下标变动导致中途失败
patch_rbg_role() {
    local rbg_name="$1"
    local role_name="$2"
    local replicas="$3"

    local idx
    idx="$(kubectl -n "${NAMESPACE}" get rbg "${rbg_name}" -o json | python3 -c '
import json, sys
role_name = sys.argv[1]
data = json.load(sys.stdin)
roles = data.get("spec", {}).get("roles") or []
for i, r in enumerate(roles):
    if r.get("name") == role_name:
        print(i)
        sys.exit(0)
print("-1")
' "${role_name}")"

    if [[ ! "${idx}" =~ ^[0-9]+$ ]]; then
        err "RBG ${rbg_name} 中未找到角色 ${role_name}！"
        exit 1
    fi

    kubectl -n "${NAMESPACE}" patch rbg "${rbg_name}" --type=json \
        -p="[{\"op\":\"test\",\"path\":\"/spec/roles/${idx}/name\",\"value\":\"${role_name}\"},{\"op\":\"replace\",\"path\":\"/spec/roles/${idx}/replicas\",\"value\":${replicas}}]"
}

# 摘流前预检所有 RBG 资源与角色是否存在
log "Step 0: 预检 RBG 资源及角色配置..."
for pair in "glm51-router-1:router" "glm51-workers-1:prefill" "glm51-workers-1:decode" "glm51-mooncake-1:master" "glm51-mooncake-1:store-640gb"; do
    rbg="${pair%%:*}"
    role="${pair##*:}"
    if ! kubectl -n "${NAMESPACE}" get rbg "${rbg}" >/dev/null 2>&1; then
        err "预检失败：未找到 RBG 资源 ${NAMESPACE}/${rbg}"
        exit 1
    fi
    role_ok="$(kubectl -n "${NAMESPACE}" get rbg "${rbg}" -o json | python3 -c '
import json, sys
role = sys.argv[1]
roles = json.load(sys.stdin).get("spec", {}).get("roles") or []
print("OK" if any(r.get("name") == role for r in roles) else "MISSING")
' "${role}")"
    if [[ "${role_ok}" != "OK" ]]; then
        err "预检失败：RBG ${rbg} 中不存在角色 ${role}"
        exit 1
    fi
done
log "RBG 预检通过。"

# ================= 1. 暂停集群内请求转发（修改 ServiceEntry） =================
log "Step 1: 检查并暂停 ServiceEntry (${SE_NAMESPACE}/${SE_NAME}) 流量转发..."
if ! kubectl -n "${SE_NAMESPACE}" get se "${SE_NAME}" >/dev/null 2>&1; then
    err "未找到 ServiceEntry: ${SE_NAMESPACE}/${SE_NAME}"
    exit 1
fi

ORIG_ENDPOINTS_JSON="$(kubectl -n "${SE_NAMESPACE}" get se "${SE_NAME}" -o json | python3 -c '
import json, sys
data = json.load(sys.stdin)
eps = data.get("spec", {}).get("endpoints") or []
print(json.dumps(eps, separators=(",", ":")))
')"

if [[ "${ORIG_ENDPOINTS_JSON}" == "[]" ]]; then
    warn "ServiceEntry ${SE_NAMESPACE}/${SE_NAME} 的 endpoints 当前已为空，结束恢复时将使用默认值: ${DEFAULT_SE_ENDPOINTS}"
    RESTORE_ENDPOINTS_JSON="${DEFAULT_SE_ENDPOINTS}"
    SE_DRAINED=1
else
    log "已备份原 ServiceEntry endpoints: ${ORIG_ENDPOINTS_JSON}"
    RESTORE_ENDPOINTS_JSON="${ORIG_ENDPOINTS_JSON}"
    kubectl -n "${SE_NAMESPACE}" patch se "${SE_NAME}" --type=merge -p '{"spec":{"endpoints":[]}}'
    SE_DRAINED=1
    log "已将 ${SE_NAMESPACE}/${SE_NAME} 的 endpoints 置空，等待 ${XDS_SETTLE_SECONDS}s 让网关 xDS 规则生效..."
    sleep "${XDS_SETTLE_SECONDS}"
fi

# ================= 2. 轮询 SMG /workers 等待所有请求排空 =================
log "Step 2: 查询 SMG Router 各 worker 负载，等待在途请求排空（需连续 ${DRAIN_ZERO_STREAK_REQUIRED} 次为 0，超时 ${DRAIN_TIMEOUT}s）..."
ROUTER_IP="$(get_router_ip || true)"

if [[ -z "${ROUTER_IP}" ]]; then
    warn "当前未检测到运行中的 glm51-router-1 Pod，跳过请求排空等待。"
else
    ROUTER_BASE_URL="http://${ROUTER_IP}:${ROUTER_PORT}"
    log "检测到当前 Router 地址: ${ROUTER_BASE_URL}"
    elapsed=0
    zero_streak=0
    while true; do
        WORKERS_JSON="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 15 "${ROUTER_BASE_URL}/workers" 2>/dev/null || true)"
        if [[ -z "${WORKERS_JSON}" ]]; then
            zero_streak=0
            warn "请求 ${ROUTER_BASE_URL}/workers 失败，5 秒后重试..."
        else
            DRAIN_RESULT="$(python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    data = json.loads(raw) if raw else {}
except Exception:
    print("PARSE_ERROR")
    sys.exit(0)
workers = data.get("workers", []) if isinstance(data, dict) else data
total_load = 0
missing_load = 0
details = []
for w in workers:
    if "load" not in w or w.get("load") is None:
        missing_load += 1
        load = 0
    else:
        load = int(w.get("load", 0))
    total_load += load
    wt = w.get("worker_type", "?")
    if isinstance(wt, dict):
        wt = wt.get("type", "?")
    pod = (w.get("labels") or {}).get("smg.ai/pod-name") or w.get("url", "?")
    details.append(f"{pod}({wt})={load}")
print(f"{total_load}|{len(workers)}|{missing_load}|" + ", ".join(details))
' <<< "${WORKERS_JSON}")"

            if [[ "${DRAIN_RESULT}" == "PARSE_ERROR" ]]; then
                zero_streak=0
                warn "/workers 返回内容解析失败，5 秒后重试..."
            else
                IFS='|' read -r TOTAL_LOAD WORKER_COUNT MISSING_LOAD LOAD_DETAILS <<< "${DRAIN_RESULT}"
                if (( WORKER_COUNT > 0 && MISSING_LOAD == WORKER_COUNT )); then
                    warn "/workers 返回的 ${WORKER_COUNT} 个 worker 均不包含 load 字段，请确认 SMG 版本接口格式！"
                fi
                log "当前总负载: ${TOTAL_LOAD} (workers=${WORKER_COUNT}, 连续0次=${zero_streak}/${DRAIN_ZERO_STREAK_REQUIRED}) | ${LOAD_DETAILS:-无worker}"
                if (( TOTAL_LOAD == 0 )); then
                    zero_streak=$((zero_streak + 1))
                    if (( zero_streak >= DRAIN_ZERO_STREAK_REQUIRED )); then
                        log "连续 ${DRAIN_ZERO_STREAK_REQUIRED} 次确认所有 worker 负载均为 0，请求已全部排空！"
                        break
                    fi
                else
                    zero_streak=0
                fi
            fi
        fi

        if (( elapsed >= DRAIN_TIMEOUT )); then
            err "等待请求排空超时（${DRAIN_TIMEOUT}s），脚本中止。"
            exit 1
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
fi

# ================= 3. 缩容 sglang RBG（router / decode / prefill -> 0） =================
log "Step 3: 将 sglang router / decode / prefill 副本数全部调整为 0..."
patch_rbg_role glm51-router-1 router 0
patch_rbg_role glm51-workers-1 decode 0
patch_rbg_role glm51-workers-1 prefill 0

# ================= 4. 等待 sglang Pod 清空，再缩容 mooncake RBG -> 0 =================
log "Step 4: 等待所有 sglang router/worker Pod 清空（超时 ${SCALE_DOWN_TIMEOUT}s）..."
elapsed=0
while true; do
    SGLANG_CNT="$(count_pods_by_regex '^glm51-(router|workers)-1-')"
    if (( SGLANG_CNT == 0 )); then
        log "所有 sglang Pod 已清空。"
        break
    elif (( SGLANG_CNT < 0 )); then
        warn "kubectl 查询异常，5 秒后重试..."
    else
        log "当前残留 sglang Pod 数: ${SGLANG_CNT}，继续等待..."
    fi
    if (( elapsed >= SCALE_DOWN_TIMEOUT )); then
        err "等待 sglang Pod 清空超时，当前残留："
        kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|glm51-(router|workers)-1-' || true
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

log "将 mooncake master / store-640gb 副本数调整为 0..."
patch_rbg_role glm51-mooncake-1 master 0
patch_rbg_role glm51-mooncake-1 store-640gb 0

# ================= 5. 等待 mooncake master/store 清空，再扩容为 3M4S =================
log "Step 5: 等待所有 mooncake master/store-640gb Pod 清空（不影响 etcd，超时 ${SCALE_DOWN_TIMEOUT}s）..."
elapsed=0
while true; do
    MC_CNT="$(count_pods_by_regex '^glm51-mooncake-1-(master|store-640gb)-')"
    if (( MC_CNT == 0 )); then
        log "所有 mooncake master/store-640gb Pod 已清空。"
        break
    elif (( MC_CNT < 0 )); then
        warn "kubectl 查询异常，5 秒后重试..."
    else
        log "当前残留 mooncake master/store-640gb Pod 数: ${MC_CNT}，继续等待..."
    fi
    if (( elapsed >= SCALE_DOWN_TIMEOUT )); then
        err "等待 mooncake Pod 清空超时，当前残留："
        kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|glm51-mooncake-1-(master|store-640gb)-' || true
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

log "重启 mooncake：将副本数调整为 ${TARGET_MOONCAKE_MASTER}M${TARGET_MOONCAKE_STORE}S..."
patch_rbg_role glm51-mooncake-1 master "${TARGET_MOONCAKE_MASTER}"
patch_rbg_role glm51-mooncake-1 store-640gb "${TARGET_MOONCAKE_STORE}"

# ================= 6. 等待 mooncake 全部就绪，再拉起 sglang（1 router + 3P1D） =================
log "Step 6: 等待 mooncake ${TARGET_MOONCAKE_MASTER}M${TARGET_MOONCAKE_STORE}S 全部就绪（超时 ${MOONCAKE_READY_TIMEOUT}s）..."
elapsed=0
while true; do
    M_READY="$(count_ready_pods_by_regex '^glm51-mooncake-1-master-')"
    S_READY="$(count_ready_pods_by_regex '^glm51-mooncake-1-store-640gb-')"
    if (( M_READY < 0 || S_READY < 0 )); then
        warn "kubectl 查询异常，5 秒后重试..."
    elif (( M_READY >= TARGET_MOONCAKE_MASTER && S_READY >= TARGET_MOONCAKE_STORE )); then
        log "mooncake 已全部就绪 (master=${M_READY}/${TARGET_MOONCAKE_MASTER}, store=${S_READY}/${TARGET_MOONCAKE_STORE})。"
        break
    else
        log "mooncake 启动中: master=${M_READY}/${TARGET_MOONCAKE_MASTER}, store=${S_READY}/${TARGET_MOONCAKE_STORE}..."
    fi
    if (( elapsed >= MOONCAKE_READY_TIMEOUT )); then
        err "等待 mooncake 就绪超时："
        kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|glm51-mooncake-1-' || true
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

log "重启 sglang：将副本数调整为 router=${TARGET_ROUTER}, prefill=${TARGET_PREFILL}, decode=${TARGET_DECODE}..."
patch_rbg_role glm51-router-1 router "${TARGET_ROUTER}"
patch_rbg_role glm51-workers-1 decode "${TARGET_DECODE}"
patch_rbg_role glm51-workers-1 prefill "${TARGET_PREFILL}"

log "等待 sglang 所有 Pod 就绪（超时 ${SGLANG_READY_TIMEOUT}s）..."
elapsed=0
while true; do
    R_READY="$(count_ready_pods_by_regex '^glm51-router-1-')"
    P_READY="$(count_ready_pods_by_regex '^glm51-workers-1-prefill-')"
    D_READY="$(count_ready_pods_by_regex '^glm51-workers-1-decode-')"
    if (( R_READY < 0 || P_READY < 0 || D_READY < 0 )); then
        warn "kubectl 查询异常，10 秒后重试..."
    elif (( R_READY >= TARGET_ROUTER && P_READY >= TARGET_PREFILL && D_READY >= TARGET_DECODE )); then
        log "sglang Pod 已全部就绪 (router=${R_READY}/${TARGET_ROUTER}, prefill=${P_READY}/${TARGET_PREFILL}, decode=${D_READY}/${TARGET_DECODE})。"
        break
    else
        log "sglang 启动中: router=${R_READY}/${TARGET_ROUTER}, prefill=${P_READY}/${TARGET_PREFILL}, decode=${D_READY}/${TARGET_DECODE}..."
    fi
    if (( elapsed >= SGLANG_READY_TIMEOUT )); then
        err "等待 sglang Pod 就绪超时，当前状态："
        kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|glm51-(router|workers)-1-' || true
        exit 1
    fi
    sleep 10
    elapsed=$((elapsed + 10))
done

# ================= 7. 等待 10s -> 确认 Router 注册齐 -> 冒烟 -> 20 并发压测 =================
log "Step 7: 所有 Pod 已就绪，等待 10s..."
sleep 10

NEW_ROUTER_IP="$(get_router_ip || true)"
if [[ -z "${NEW_ROUTER_IP}" ]]; then
    err "未能获取到重启后的 Router Pod IP。"
    exit 1
fi
NEW_ROUTER_BASE="http://${NEW_ROUTER_IP}:${ROUTER_PORT}"
log "重启后 Router 地址: ${NEW_ROUTER_BASE}"

log "校验 SMG Router 是否已注册全部健康 worker (prefill>=${TARGET_PREFILL}, decode>=${TARGET_DECODE})..."
elapsed=0
while true; do
    W_JSON="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 15 "${NEW_ROUTER_BASE}/workers" 2>/dev/null || true)"
    if [[ -n "${W_JSON}" ]]; then
        REG_STAT="$(python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    print("-1|-1")
    sys.exit(0)
ws = d.get("workers", []) if isinstance(d, dict) else d
p, dec = 0, 0
for w in ws:
    wt = w.get("worker_type", "")
    if isinstance(wt, dict):
        wt = wt.get("type", "")
    wt = str(wt).lower()
    if "is_healthy" in w:
        healthy = bool(w["is_healthy"])
    elif "healthy" in w:
        healthy = bool(w["healthy"])
    else:
        healthy = (str(w.get("status", "")).lower() == "ready")
    if not healthy:
        continue
    if wt == "prefill":
        p += 1
    elif wt == "decode":
        dec += 1
print(f"{p}|{dec}")
' <<< "${W_JSON}")"
        IFS='|' read -r REG_P REG_D <<< "${REG_STAT}"
        if (( REG_P >= TARGET_PREFILL && REG_D >= TARGET_DECODE )); then
            log "Router 已成功注册全部健康 worker (prefill=${REG_P}, decode=${REG_D})。"
            break
        fi
        log "等待 Router 同步 worker: healthy prefill=${REG_P}/${TARGET_PREFILL}, decode=${REG_D}/${TARGET_DECODE}..."
    else
        warn "请求 ${NEW_ROUTER_BASE}/workers 失败，5 秒后重试..."
    fi
    if (( elapsed >= ROUTER_SYNC_TIMEOUT )); then
        err "等待 Router 注册完所有 worker 超时（${ROUTER_SYNC_TIMEOUT}s）。"
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

# 自动发现模型名（如果未通过 MODEL_NAME 指定）
if [[ -z "${MODEL_NAME}" ]]; then
    MODEL_NAME="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 15 "${NEW_ROUTER_BASE}/v1/models" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    items = d.get("data", [])
    print(items[0]["id"] if items else "")
except Exception:
    print("")
' || true)"
fi

if [[ -z "${MODEL_NAME}" ]]; then
    MODEL_NAME="$(curl --noproxy '*' -fsS --connect-timeout 10 --max-time 15 "${NEW_ROUTER_BASE}/workers" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    ws = d.get("workers", []) if isinstance(d, dict) else d
    print(ws[0].get("model_id", "") if ws else "")
except Exception:
    print("")
' || true)"
fi

if [[ -z "${MODEL_NAME}" ]]; then
    err "无法自动获取模型名称，请检查 ${NEW_ROUTER_BASE}/v1/models 或通过环境变量 MODEL_NAME 指定。"
    exit 1
fi
log "检测到服务模型名: ${MODEL_NAME}"

# 7.1 单条冒烟请求
log "发送单条 /v1/chat/completions 冒烟测试请求..."
SMOKE_PAYLOAD="$(python3 -c '
import json, sys
print(json.dumps({
    "model": sys.argv[1],
    "messages": [{"role": "user", "content": "Hello, reply with OK."}],
    "max_tokens": 16,
    "temperature": 0
}))
' "${MODEL_NAME}")"

SMOKE_RESP="$(curl --noproxy '*' -sS --connect-timeout 10 --max-time 120 -w '\n%{http_code}' \
    -X POST "${NEW_ROUTER_BASE}/v1/chat/completions" \
    -H "Content-Type: application/json" \
    -d "${SMOKE_PAYLOAD}")"
SMOKE_CODE="$(printf '%s\n' "${SMOKE_RESP}" | tail -n 1)"
SMOKE_BODY="$(printf '%s\n' "${SMOKE_RESP}" | sed '$d')"

if [[ "${SMOKE_CODE}" != "200" ]]; then
    err "单条冒烟请求失败 (HTTP ${SMOKE_CODE}): ${SMOKE_BODY}"
    exit 1
fi

python3 -c '
import json, sys
data = json.loads(sys.stdin.read())
assert "choices" in data and len(data["choices"]) > 0, f"响应缺少 choices: {data}"
content = data["choices"][0].get("message", {}).get("content", "")
print(f"冒烟测试返回内容: {content!r}")
' <<< "${SMOKE_BODY}"

log "单条冒烟请求成功！开始压测：并发=${STRESS_CONCURRENCY}, 总请求数=${STRESS_TOTAL_REQUESTS}, Prompt≈${STRESS_PROMPT_TOKENS} tokens..."

# 7.2 20 并发压测 200 条 20480 token 请求
if ! python3 - "${NEW_ROUTER_BASE}/v1/chat/completions" "${MODEL_NAME}" \
    "${STRESS_CONCURRENCY}" "${STRESS_TOTAL_REQUESTS}" \
    "${STRESS_PROMPT_TOKENS}" "${STRESS_MAX_TOKENS}" "${STRESS_REQ_TIMEOUT}" <<'PY'
import concurrent.futures
import json
import sys
import time
import urllib.error
import urllib.request

url = sys.argv[1]
model = sys.argv[2]
concurrency = int(sys.argv[3])
total_requests = int(sys.argv[4])
prompt_tokens = int(sys.argv[5])
max_tokens = int(sys.argv[6])
req_timeout = int(sys.argv[7])

# 强制直连，绕过跳板机可能存在的 http_proxy/ALL_PROXY
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

# 构造约 prompt_tokens 个 token 的基础文本（英文单词 + 空格约 1 token/词）
base_body = "hello " * max(1, prompt_tokens - 10)

def send_one(idx: int):
    prompt = f"Request {idx}: {base_body}Please reply with OK."
    payload = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0,
    }).encode("utf-8")

    req = urllib.request.Request(
        url,
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.monotonic()
    try:
        with opener.open(req, timeout=req_timeout) as resp:
            status = resp.status
            body = resp.read().decode("utf-8", errors="replace")
        dt = time.monotonic() - t0
        if status != 200:
            return (idx, False, dt, None, f"HTTP {status}: {body[:200]}")
        data = json.loads(body)
        if "error" in data or not data.get("choices"):
            return (idx, False, dt, None, f"Invalid body: {body[:200]}")
        ptoks = (data.get("usage") or {}).get("prompt_tokens")
        return (idx, True, dt, ptoks, "")
    except urllib.error.HTTPError as e:
        dt = time.monotonic() - t0
        try:
            err_body = e.read().decode("utf-8", errors="replace")
        except Exception as read_err:
            err_body = f"<failed to read error body: {read_err}>"
        return (idx, False, dt, None, f"HTTPError {e.code}: {err_body[:200]}")
    except Exception as e:
        dt = time.monotonic() - t0
        return (idx, False, dt, None, f"{type(e).__name__}: {e}")

t_start = time.monotonic()
ok_cnt = 0
fail_cnt = 0
latencies = []
errors = []
printed_ptoks = False

with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as pool:
    futures = [pool.submit(send_one, i) for i in range(1, total_requests + 1)]
    done = 0
    for fut in concurrent.futures.as_completed(futures):
        idx, ok, dt, ptoks, msg = fut.result()
        done += 1
        if ok:
            ok_cnt += 1
            latencies.append(dt)
            if not printed_ptoks and ptoks is not None:
                print(f"[STRESS] 样本请求实际 prompt_tokens={ptoks}", flush=True)
                printed_ptoks = True
        else:
            fail_cnt += 1
            if len(errors) < 10:
                errors.append(f"req#{idx}: {msg}")
        if done % 20 == 0 or done == total_requests:
            print(f"[STRESS] 进度 {done}/{total_requests} | 成功={ok_cnt}, 失败={fail_cnt}", flush=True)

total_time = time.monotonic() - t_start
avg_lat = (sum(latencies) / len(latencies)) if latencies else 0.0
latencies.sort()
p99_idx = min(len(latencies) - 1, max(0, int(len(latencies) * 0.99))) if latencies else 0
p99_lat = latencies[p99_idx] if latencies else 0.0
print(f"[STRESS] 完成！总耗时={total_time:.1f}s | 成功={ok_cnt}/{total_requests} | 失败={fail_cnt} | avg={avg_lat:.2f}s | p99={p99_lat:.2f}s")

if fail_cnt > 0:
    print("[STRESS] 部分失败详情（最多前 10 条）：", file=sys.stderr)
    for e in errors:
        print(f"  - {e}", file=sys.stderr)
    sys.exit(1)
PY
then
    err "压测未通过！请先排查错误后再恢复流量。"
    exit 1
fi

log "20 并发 × ${STRESS_TOTAL_REQUESTS} 条压测全部通过，无报错！"

# ================= 8. 恢复 ServiceEntry 流量转发 =================
log "Step 8: 恢复 ServiceEntry (${SE_NAMESPACE}/${SE_NAME}) endpoints: ${RESTORE_ENDPOINTS_JSON}"
kubectl -n "${SE_NAMESPACE}" patch se "${SE_NAME}" --type=merge \
    -p "{\"spec\":{\"endpoints\":${RESTORE_ENDPOINTS_JSON}}}"
SE_RESTORED=1

log "集群重启并恢复流量全部完成！当前集群状态："
kubectl get pod -n "${NAMESPACE}" -o wide | grep -E 'NAME|glm51-' || true
kubectl -n "${SE_NAMESPACE}" get se "${SE_NAME}" -o yaml | grep -A 5 'endpoints:' || true
