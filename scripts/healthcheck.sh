#!/usr/bin/env bash
# healthcheck.sh — 轻量健康检查（systemd timer 每 60s 调用）
# 原则：不触发模型加载/推理；连续失败 N 次才执行恢复动作（带冷却）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE_DIR="$PROJECT_DIR/.health"
mkdir -p "$STATE_DIR"
FAIL_FILE="$STATE_DIR/failures"
RECOVER_FILE="$STATE_DIR/last_recovery"
COOLDOWN_SEC=600          # 恢复动作冷却 10 分钟
MAX_AUTO_RECOVER=3        # 冷却窗口内最多自动恢复 3 次
FAIL_THRESHOLD=3          # 连续 3 次失败（~3 分钟）才恢复

fails=0
[ -f "$FAIL_FILE" ] && fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)

check_one() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then
    return 0
  else
    log "health FAIL: $name"
    return 1
  fi
}

ok=1
check_one "docker daemon"        docker info || ok=0
check_one "ollama api"           curl -sf --max-time 5 http://127.0.0.1:11434/api/version || ok=0

# 网关容器未部署时跳过网关检查（首次部署前不误报）
if ! docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^llmgw-litellm$'; then
  if [ "$ok" = 1 ]; then
    echo 0 > "$FAIL_FILE"
    log "gateway not deployed yet; only base checks ran"
  fi
  exit 0
fi

check_one "db container"         sh -c '[ "$(docker inspect -f "{{.State.Health.Status}}" llmgw-db 2>/dev/null)" = healthy ]' || ok=0
check_one "litellm container"    sh -c '[ "$(docker inspect -f "{{.State.Health.Status}}" llmgw-litellm 2>/dev/null)" = healthy ]' || ok=0
check_one "proxy container"      sh -c '[ "$(docker inspect -f "{{.State.Health.Status}}" llmgw-proxy 2>/dev/null)" = healthy ]' || ok=0
check_one "proxy healthz"        curl -sf --max-time 5 "http://127.0.0.1:${PROXY_PORT:-4002}/healthz" || ok=0
# tunnel 仅在启用时检查
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^llmgw-cloudflared$'; then
  check_one "cloudflared container" sh -c '[ "$(docker inspect -f "{{.State.Status}}" llmgw-cloudflared 2>/dev/null)" = running ]' || ok=0
fi
# 资源水位（只记录，不恢复）
avail=$(check_disk_space)
[ "$avail" -lt 3 ] && log "health WARN: disk ${avail}GB"

if [ "$ok" = 1 ]; then
  echo 0 > "$FAIL_FILE"
  # 清理过期恢复计数
  exit 0
fi

# 失败计数
fails=$((fails+1))
echo "$fails" > "$FAIL_FILE"
log "health failure count: $fails/$FAIL_THRESHOLD"
[ "$fails" -lt "$FAIL_THRESHOLD" ] && exit 1

# 达到阈值：检查冷却与恢复次数
now=$(date +%s)
last=0; [ -f "$RECOVER_FILE" ] && last=$(head -1 "$RECOVER_FILE" 2>/dev/null || echo 0)
count=1; [ -f "$RECOVER_FILE" ] && count=$(sed -n 2p "$RECOVER_FILE" 2>/dev/null || echo 1)
if [ $((now-last)) -lt "$COOLDOWN_SEC" ] && [ "$count" -ge "$MAX_AUTO_RECOVER" ]; then
  log "ALERT: recovery cooldown active (count=$count). Manual intervention needed: make diagnose"
  exit 2
fi

log "attempting auto-recovery of gateway containers (not ollama)"
# 只重启网关侧容器；Ollama 永不自动重启（保护 KV Cache）
compose restart litellm >>"$LOG_DIR/health-recovery.log" 2>&1 || true
echo "$now
$((count+1))" > "$RECOVER_FILE"
exit 1