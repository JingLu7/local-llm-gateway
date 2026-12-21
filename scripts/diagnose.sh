#!/usr/bin/env bash
# diagnose.sh — 自动故障诊断（只读，不做破坏性操作）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

echo "===== 1. 容器状态 ====="
compose ps -a 2>/dev/null || true
echo
echo "===== 2. 容器重启次数 ====="
for c in llmgw-db llmgw-litellm llmgw-cloudflared; do
  st=$(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}} oom={{.State.OOMKilled}}' "$c" 2>/dev/null || echo "$c: not found")
  echo "$c: $st"
done
echo
echo "===== 3. Ollama ====="
systemctl is-active ollama || true
curl -sf --max-time 5 http://127.0.0.1:11434/api/version && echo || echo "ollama unreachable"
ollama ps 2>/dev/null || true
echo
echo "===== 4. GPU ====="
nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu,temperature.gpu --format=csv,noheader 2>/dev/null || echo "nvidia-smi unavailable"
echo
echo "===== 5. 磁盘 ====="
df -h / | tail -1
echo
echo "===== 6. 最近 litellm 日志（脱敏，末 30 行）====="
docker logs --tail 30 llmgw-litellm 2>&1 | redact || true
echo
echo "===== 7. 最近 db 日志（末 15 行）====="
docker logs --tail 15 llmgw-db 2>&1 | redact || true
echo
echo "===== 8. 健康检查状态文件 ====="
cat "$PROJECT_DIR/.health/failures" 2>/dev/null && echo " consecutive failures" || echo "no failure record"
echo
echo "===== 9. 端口监听 ====="
ss -tln | grep -E ':(4000|11434|5432) ' || true