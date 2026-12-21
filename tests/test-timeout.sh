#!/usr/bin/env bash
# test-timeout.sh — 公网入口超时与 SSE 保活测试（审核意见 P0-2）
#
# 目标：用隔离的 mock 上游（不消耗 GPU）真实控制 60/120/180/300/600s 静默 prefill，
#       经公网入口验证是否触发代理超时（如 Cloudflare 524），并验证 SSE 心跳保活。
#
# 整改点（对应审核意见）：
# - mock 延迟由 --prefill-secs 精确控制（不再只是改标签/超时）
# - 使用最小权限临时虚拟 key（非 master key），结束撤销
# - 记录：上游开始时间、首字节、首内容 token、心跳间隔、总耗时、HTTP 状态、退出码、[DONE]
# - 明确失败断言；SKIP 不计为通过
#
# 前置：
#   1. 公网入口已配置（TUNNEL_TEST_BASE，如 https://api.xxx 或 tailscale funnel 地址）
#   2. mock 上游已注册为 LiteLLM 模型（本脚本可选自动注册：--setup-mock）
#   3. .env 中 LITELLM_MASTER_KEY 可用（仅用于注册 mock 模型 + 签发临时 key，不用于公网请求）
#
# 用法:
#   test-timeout.sh [--setup-mock] [60 120 180 300 600]
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a

SETUP_MOCK=0
DURATIONS=()
for a in "$@"; do
  case "$a" in
    --setup-mock) SETUP_MOCK=1 ;;
    *) DURATIONS+=("$a") ;;
  esac
done
[ ${#DURATIONS[@]} -gt 0 ] || DURATIONS=(60 120 180)

BASE="${TUNNEL_TEST_BASE:-}"
MOCK_PORT="${MOCK_PORT:-4001}"
MOCK_MODEL="${MOCK_MODEL:-mock-timeout}"
REPORT="$PROJECT_DIR/reports/timeout-test.md"

# ---------- 结果判定 ----------
# rc: 0=全部通过, 1=有失败, 2=跳过(不计通过)
RESULT_RC=0
mark_skip() { log "SKIP: $*"; RESULT_RC=2; }
mark_fail() { log "FAIL: $*"; RESULT_RC=1; }

if [ -z "$BASE" ]; then
  mark_skip "TUNNEL_TEST_BASE 未配置（公网入口未建立），超时测试无法执行——不计为通过"
  echo "SKIP: 公网入口未配置" >&2
  exit 2
fi

# ---------- 可选：注册隔离 mock 上游 ----------
MOCK_PID=""
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null || true
  # 撤销临时 key
  if [ -n "${TMP_KEY_ID:-}" ]; then
    docker exec llmgw-db psql -U litellm_app -d litellm -c \
      "UPDATE \"LiteLLM_VerificationToken\" SET blocked=true WHERE key_alias='$TMP_KEY_ALIAS'" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

start_mock() {
  local secs="$1"
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null; sleep 0.5
  # --words 4：输出极短，总耗时≈prefill+~1s，便于隔离测量 prefill 静默
  python3 "$PROJECT_DIR/tests/mock-server.py" --prefill-secs "$secs" --words 4 --port "$MOCK_PORT" \
    > "$LOG_DIR/mock-timeout.log" 2>&1 &
  MOCK_PID=$!
  # 等待 mock 就绪（最多 10s，每 0.5s 探测一次）
  local i
  for i in $(seq 1 20); do
    if curl -sf --max-time 2 "http://127.0.0.1:$MOCK_PORT/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  mark_fail "mock 未就绪（10s 超时）"; return 1
}

register_mock_model() {
  # 经容器内管理 API 注册 mock 为 LiteLLM 模型（openai/ 前缀直打 mock 的 /v1）
  # 注意：custom network 上 host.docker.internal 可能解析错误（如 172.17.0.1），
  # 故动态获取 litellm 容器所在网络的真实网关 IP 作为 api_base。
  local GW
  GW=$(docker inspect llmgw-litellm --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' 2>/dev/null | head -1)
  [ -n "$GW" ] || { mark_fail "无法获取 litellm 网关 IP"; return 1; }
  log "mock 上游网关: $GW"
  docker exec -i llmgw-litellm python3 - "$LITELLM_MASTER_KEY" "$MOCK_MODEL" "$MOCK_PORT" "$GW" <<'PY'
import sys,urllib.request,json
master,model,port,gw=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
body={"model_name":model,"litellm_params":{"model":f"openai/mock-model",
      "api_base":f"http://{gw}:{port}/v1","api_key":"sk-mock"}}
req=urllib.request.Request("http://127.0.0.1:4000/model/new",data=json.dumps(body).encode(),
      headers={"Authorization":f"Bearer {master}","Content-Type":"application/json"})
try:
    with urllib.request.urlopen(req,timeout=15) as r: print("registered",r.status)
except urllib.error.HTTPError as e:
    sys.stderr.write(e.read().decode()[:200]); sys.exit(1)
PY
}

if [ "$SETUP_MOCK" = 1 ]; then
  log "注册隔离 mock 上游模型 '$MOCK_MODEL' (port $MOCK_PORT)"
  register_mock_model || { mark_fail "mock 模型注册失败"; exit 1; }
fi

# ---------- 签发最小权限临时虚拟 key ----------
TMP_KEY_ALIAS="timeout-test-$(date +%s)"
TMP_KEY=$(docker exec -i llmgw-litellm python3 - "$LITELLM_MASTER_KEY" "$TMP_KEY_ALIAS" "$MOCK_MODEL" <<'PY'
import sys,urllib.request,json
master,alias,model=sys.argv[1],sys.argv[2],sys.argv[3]
body={"key_alias":alias,"models":[model],"duration":"600s","rpm":10,"tpm":10000,"max_parallel":1}
req=urllib.request.Request("http://127.0.0.1:4000/key/generate",data=json.dumps(body).encode(),
      headers={"Authorization":f"Bearer {master}","Content-Type":"application/json"})
try:
    with urllib.request.urlopen(req,timeout=15) as r:
        print(json.load(r).get("key",""))
except urllib.error.HTTPError as e:
    sys.stderr.write(e.read().decode()[:200]); sys.exit(1)
PY
)
if [ -z "$TMP_KEY" ]; then mark_fail "临时 key 签发失败"; exit 1; fi
TMP_KEY_ID=$(docker exec llmgw-db psql -U litellm_app -d litellm -tAc \
  "SELECT key_id FROM \"LiteLLM_VerificationToken\" WHERE key_alias='$TMP_KEY_ALIAS' LIMIT 1" 2>/dev/null || echo "")

# ---------- 报告头 ----------
{
  echo "# 公网入口超时与 SSE 保活测试"
  echo; echo "时间: $(date '+%F %T %Z')  入口: $BASE  模型: $MOCK_MODEL"
  echo; echo "| prefill目标(s) | 上游开始→首字节(s) | 首内容token(s) | 心跳帧数 | 总耗时(s) | HTTP | 退出码 | [DONE] | 判定 |"
  echo "|---|---|---|---|---|---|---|---|---|"
} > "$REPORT"

# ---------- 逐档测试 ----------
for D in "${DURATIONS[@]}"; do
  log "测试 prefill=${D}s ..."
  [ "$SETUP_MOCK" = 1 ] && start_mock "$D"

  START=$(date +%s.%N)
  # -N 禁缓冲；记录 TTFB(首字节)；超时上限 = 目标 + 180s 余量
  RAW=$(timeout $((D+180)) curl -sS -N \
      -w '\n__META__ http=%{http_code} ttfb=%{time_starttransfer} exit=' \
      -X POST "$BASE/v1/chat/completions" \
      -H "Authorization: Bearer $TMP_KEY" \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"$MOCK_MODEL\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"go\"}],\"max_tokens\":16}" \
      2>"$LOG_DIR/timeout-curl-err.log"; echo $?)
  END=$(date +%s.%N)
  CURL_EXIT=$?

  HTTP=$(echo "$RAW" | grep -oE 'http=[0-9]+' | grep -oE '[0-9]+' | head -1)
  TTFB=$(echo "$RAW" | grep -oE 'ttfb=[0-9.]+' | grep -oE '[0-9.]+' | head -1)
  TOTAL=$(echo "$END $START" | awk '{printf "%.1f",$1-$2}')
  # 首内容 token：第一个含 delta.content 或 content 的 data 行时间（简化：用 TTFB 近似，另记）
  FIRST_CONTENT=$(echo "$RAW" | grep -m1 -E '"content"' >/dev/null && echo "$TTFB" || echo "-")
  PINGS=$(echo "$RAW" | grep -cE '^: ping|^event: ping|"type": "ping"' || true)
  DONE=$(echo "$RAW" | grep -c '\[DONE\]' || true)

  # 断言：HTTP 200 且有 [DONE] 才算通过；524/超时/无 DONE = 失败
  VERDICT="PASS"
  if [ "$HTTP" != "200" ]; then VERDICT="FAIL(http=$HTTP)"; mark_fail "prefill=${D}s HTTP=$HTTP";
  elif [ "$DONE" -lt 1 ]; then VERDICT="FAIL(no [DONE])"; mark_fail "prefill=${D}s 无 [DONE]（可能超时截断）";
  elif [ "$CURL_EXIT" != 0 ]; then VERDICT="FAIL(curl=$CURL_EXIT)"; mark_fail "prefill=${D}s curl 退出码 $CURL_EXIT";
  fi

  echo "| $D | ${TTFB:-?} | ${FIRST_CONTENT:-?} | $PINGS | $TOTAL | ${HTTP:-000} | $CURL_EXIT | $([ "$DONE" -ge 1 ] && echo yes || echo no) | $VERDICT |" >> "$REPORT"
  sleep 2
done

log "timeout test report -> $REPORT"
cat "$REPORT"
exit $RESULT_RC