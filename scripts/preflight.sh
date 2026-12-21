#!/usr/bin/env bash
# preflight.sh — P0 环境检查（可重复执行）
# 输出: reports/preflight.md
set -euo pipefail
source "$(dirname "$0")/lib.sh"

REPORT="$PROJECT_DIR/reports/preflight.md"
{
echo "# Preflight 环境检查"
echo
echo "生成时间: $(date '+%F %T %Z')"
echo
echo '```'
echo "== OS ==";        . /etc/os-release; echo "$PRETTY_NAME $(uname -m)"
echo "== Docker ==";    docker --version; docker compose version | head -1; systemctl is-active docker
echo "== Ollama ==";    ollama --version; systemctl is-active ollama
echo "== Ollama listen =="; ss -tln | grep 11434 || echo "(not listening!)"
echo "== Models ==";    ollama list
echo "== GPU ==";       nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null || echo "(nvidia-smi unavailable)"
echo "== Disk ==";      df -h / | tail -1
echo "== Memory ==";    free -h | head -2
echo "== Port 4000 =="; ss -tln | grep -q ':4000 ' && echo "IN USE (conflict!)" || echo "free"
echo "== Ollama API =="; curl -sf --max-time 5 http://127.0.0.1:11434/api/version || echo "UNREACHABLE"
echo '```'
} > "$REPORT"

# 机器可读的通过/失败判定
fail=0
docker info >/dev/null 2>&1        || { log "docker daemon not running"; fail=1; }
systemctl is-active --quiet ollama || { log "ollama service inactive"; fail=1; }
curl -sf --max-time 5 http://127.0.0.1:11434/api/version >/dev/null || { log "ollama API unreachable"; fail=1; }
avail=$(check_disk_space)
[ "$avail" -ge 5 ] || { log "WARN: root disk available ${avail}GB < 5GB"; }
ss -tln | grep -q ':4000 ' && { log "WARN: port 4000 already in use"; }

log "preflight report -> $REPORT"
exit $fail