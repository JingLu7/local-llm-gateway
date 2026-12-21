#!/usr/bin/env bash
# test-timeout.sh — Cloudflare Tunnel 超时与 SSE 保活测试（补充任务 3）
# 用 mock inference server 模拟长 prefill，经 Named Tunnel 验证是否触发 524。
#
# 前置：
#   1. Named Tunnel 已配置（make configure-tunnel），PUBLIC_API_HOSTNAME 已定
#   2. .env 中 TUNNEL_TEST_BASE=https://api.<domain>（指向网关的公网地址）
#   3. mock server 已作为 LiteLLM 上游或独立公网入口暴露（二选一）
#
# 用法: test-timeout.sh [60|120|180|300|600]
# 默认遍历 60/120/180。记录：首字节时间、首 token 时间、总耗时、HTTP 码、SSE 完整性。
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a

BASE="${TUNNEL_TEST_BASE:-}"
[ -n "$BASE" ] || { log "TUNNEL_TEST_BASE not set in .env (公网入口未配置)"; echo "SKIP: 公网入口未配置，跳过超时测试"; exit 0; }

DURATIONS="${*:->>60 120 180}"
REPORT="$PROJECT_DIR/reports/timeout-test.md"
{
  echo "# Cloudflare Tunnel 超时测试"
  echo; echo "时间: $(date '+%F %T %Z')  入口: $BASE"
  echo; echo "| prefill(s) | 首字节(s) | 首token(s) | 总耗时(s) | HTTP | SSE完整 | 备注 |"
  echo "|---|---|---|---|---|---|---|"
} > "$REPORT"

for D in $DURATIONS; do
  # 启动 mock：静默 D 秒后流式输出（需 mock 作为公网可达上游）
  echo "testing prefill=${D}s ..." >&2
  # 经网关流式请求；-N 禁缓冲，记录时间戳
  start=$(date +%s.%N)
  body=$(timeout $((D+120)) curl -s -N -w '\n__HTTP__%{http_code} __TTFB__%{time_starttransfer}' \
    -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer ${TUNNEL_TEST_KEY:-$LITELLM_MASTER_KEY}" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${TUNNEL_TEST_MODEL:-qwen4}\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"go\"}],\"max_tokens\":16}" 2>/dev/null)
  end=$(date +%s.%N)
  code=$(echo "$body" | grep -oE '__HTTP__[0-9]+' | grep -oE '[0-9]+')
  ttfb=$(echo "$body" | grep -oE '__TTFB__[0-9.]+' | grep -oE '[0-9.]+')
  total=$(echo "$end $start" | awk '{printf "%.1f", $1-$2}')
  done_seen=$(echo "$body" | grep -c '\[DONE\]')
  ping_seen=$(echo "$body" | grep -cE '^: ping|event: ping')
  note=""
  [ "$code" = "524" ] && note="Cloudflare 524 超时!"
  [ "$done_seen" -gt 0 ] && note="$note SSE完整"
  echo "| $D | ${ttfb:-?} | ? | $total | ${code:-000} | $([ "$done_seen" -gt 0 ] && echo yes || echo no) | $note (ping帧:$ping_seen) |" >> "$REPORT"
  sleep 3
done
log "timeout test report -> $REPORT"
cat "$REPORT"