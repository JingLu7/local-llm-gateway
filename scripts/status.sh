#!/usr/bin/env bash
# status.sh — 服务状态总览
set -euo pipefail
source "$(dirname "$0")/lib.sh"

echo "== containers =="
compose ps -a 2>/dev/null || echo "(compose not up)"
echo
echo "== ollama =="
systemctl is-active ollama 2>/dev/null || true
curl -sf --max-time 5 http://127.0.0.1:11434/api/version >/dev/null 2>&1 \
  && echo "ollama API: OK ($(curl -sf http://127.0.0.1:11434/api/version))" \
  || echo "ollama API: UNREACHABLE"
echo
echo "== gateway (via whitelist proxy) =="
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PROXY_PORT:-4002}/healthz" 2>/dev/null || echo 000)
echo "llmgw-proxy healthz: HTTP $code"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PROXY_PORT:-4002}/v1/models" -H "Authorization: Bearer ${LITELLM_MASTER_KEY:-x}" 2>/dev/null || echo 000)
echo "proxy -> litellm /v1/models: HTTP $code (401=代理通但需key, 200=通)"
echo
echo "== voice services (systemd user) =="
if systemctl --user list-unit-files voice-asr.service >/dev/null 2>&1 && \
   systemctl --user list-unit-files voice-asr.service 2>/dev/null | grep -q voice-asr; then
  for u in voice-asr voice-tts; do
    st=$(systemctl --user is-active "$u.service" 2>/dev/null || echo unknown)
    echo "$u.service: $st"
  done
  curl -sf --max-time 3 http://127.0.0.1:8000/openapi.json >/dev/null 2>&1 && echo "ASR:8000 API OK" || echo "ASR:8000 未就绪"
  curl -sf --max-time 3 http://127.0.0.1:8010/health >/dev/null 2>&1 && echo "TTS:8010 API OK" || echo "TTS:8010 未就绪"
else
  echo "(语音服务未安装；安装：make voice-install)"
fi
echo
echo "== disk =="
avail=$(check_disk_space); echo "root available: ${avail}GB"
[ "$avail" -lt 3 ] && echo "!! LOW DISK !!" || true