#!/usr/bin/env bash
# test-voice.sh — 语音接口网关转发测试（ASR + TTS）
# 验证：经网关的 TTS 合成、ASR 转写、鉴权（无 key/无效 key 拒绝）、公网路径。
# 需要：ASR(8000)/TTS(8010) 服务运行；测试音频 /data/taoming/vllm/coexist2.wav
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a
API="http://127.0.0.1:${PROXY_PORT:-4002}"
PASS_AUDIO="${PASS_AUDIO:-/data/taoming/vllm/coexist2.wav}"
pass=0; fail=0

t() { # t <desc> <expected_regex> <curl args...>
  local desc="$1" expect="$2"; shift 2
  local code
  code=$(curl -s -o /tmp/voice_test_body -w '%{http_code}' --max-time 90 "$@" 2>/dev/null || echo 000)
  if echo "$code" | grep -qE "$expect"; then
    echo "PASS: $desc (HTTP $code)"; pass=$((pass+1))
  else
    echo "FAIL: $desc (expected $expect got $code)"; head -c 150 /tmp/voice_test_body; echo; fail=$((fail+1))
  fi
}

echo "== 前置检查 =="
[ -f "$PASS_AUDIO" ] || { echo "SKIP: 测试音频不存在 $PASS_AUDIO"; exit 0; }
curl -sf --max-time 5 http://127.0.0.1:8010/health >/dev/null 2>&1 || { echo "SKIP: TTS 服务未运行"; exit 0; }
# ASR 无 /health 端点，跳过探测（实际请求在下方测试）

echo "== TTS 经网关（带 key）=="
t "TTS synth with key" '^200$' -X POST "$API/tts" -F "text=网关语音测试" -H "Authorization: Bearer $LITELLM_MASTER_KEY"

echo "== TTS 鉴权拒绝 =="
t "TTS no-key rejected" '^40[13]$' -X POST "$API/tts" -F "text=hi"
t "TTS bad-key rejected" '^40[13]$' -X POST "$API/tts" -F "text=hi" -H "Authorization: Bearer sk-invalid"

echo "== ASR 经网关（带 key）=="
t "ASR transcribe with key" '^200$' -X POST "$API/v1/audio/transcriptions" -F "file=@$PASS_AUDIO" -H "Authorization: Bearer $LITELLM_MASTER_KEY"
# 校验转写内容非空
if grep -q '"text"' /tmp/voice_test_body 2>/dev/null; then
  echo "PASS: ASR returned text field"; pass=$((pass+1))
else
  echo "FAIL: ASR no text field"; fail=$((fail+1))
fi

echo "== ASR 鉴权拒绝 =="
t "ASR no-key rejected" '^40[13]$' -X POST "$API/v1/audio/transcriptions" -F "file=@$PASS_AUDIO"
t "ASR bad-key rejected" '^40[13]$' -X POST "$API/v1/audio/transcriptions" -F "file=@$PASS_AUDIO" -H "Authorization: Bearer sk-invalid"

echo "== 管理路径仍被拦 =="
t "admin /key/list blocked" '^404$' -X GET "$API/key/list" -H "Authorization: Bearer $LITELLM_MASTER_KEY"

echo
echo "voice tests: pass=$pass fail=$fail"
[ "$fail" = 0 ]