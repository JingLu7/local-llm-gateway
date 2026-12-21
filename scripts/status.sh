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
echo "== disk =="
avail=$(check_disk_space); echo "root available: ${avail}GB"
[ "$avail" -lt 3 ] && echo "!! LOW DISK !!" || true