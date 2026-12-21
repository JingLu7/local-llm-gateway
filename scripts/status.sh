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
echo "== gateway =="
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:${LITELLM_PORT:-4000}/health/liveness 2>/dev/null || echo 000)
echo "litellm liveness: HTTP $code"
echo
echo "== disk =="
avail=$(check_disk_space); echo "root available: ${avail}GB"
[ "$avail" -lt 3 ] && echo "!! LOW DISK !!" || true