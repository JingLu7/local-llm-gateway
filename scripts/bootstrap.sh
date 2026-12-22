#!/usr/bin/env bash
# bootstrap.sh — 一键初始化：生成密钥、写 .env、校验 compose、启动服务
# 幂等：已存在的密钥不重新生成（SALT_KEY 变更会导致库内凭证不可读）
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock bootstrap

require_existing_env() { :; }

# 1. .env 存在性
if [ ! -f "$ENV_FILE" ]; then
  cp "$PROJECT_DIR/.env.example" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  log ".env created from template"
fi
chmod 600 "$ENV_FILE" 2>/dev/null || true

# 2. 幂等生成缺失的密钥（只填空值，不覆盖已有值）
gen_if_empty() {
  local key="$1" value="$2"
  local current
  current=$(grep -E "^${key}=" "$ENV_FILE" | head -1 | cut -d= -f2-)
  if [ -z "$current" ]; then
    # 用 awk 替换而不是 sed，避免特殊字符问题
    awk -v k="$key" -v v="$value" 'BEGIN{FS=OFS="="} $1==k {$0=k"="v} {print}' "$ENV_FILE" > "$ENV_FILE.tmp" \
      && mv "$ENV_FILE.tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    log "generated $key"
  else
    log "$key already set (kept)"
  fi
}
gen_if_empty LITELLM_MASTER_KEY   "sk-$(openssl rand -hex 32)"
gen_if_empty LITELLM_SALT_KEY     "sk-$(openssl rand -hex 32)"
gen_if_empty POSTGRES_APP_PASSWORD "$(openssl rand -hex 24)"

# 3. 校验必填项
set -a; source "$ENV_FILE"; set +a
require_env LITELLM_MASTER_KEY LITELLM_SALT_KEY POSTGRES_APP_PASSWORD

# 4. compose 配置校验（不启动）
compose config -q || die "compose config invalid"
log "compose config OK"

# 5. 启动（cloudflared 在 tunnel profile 中，不默认启动）
compose up -d db litellm
log "services starting; waiting for healthy..."

# 6. 等待健康（最多 120s）
for i in $(seq 1 24); do
  sleep 5
  db_state=$(docker inspect -f '{{.State.Health.Status}}' llmgw-db 2>/dev/null || echo starting)
  ll_state=$(docker inspect -f '{{.State.Health.Status}}' llmgw-litellm 2>/dev/null || echo starting)
  if [ "$db_state" = healthy ] && { [ "$ll_state" = healthy ] || [ "$ll_state" = starting ]; }; then
    # litellm 首次启动要跑 DB migration；等 proxy healthy 且其 healthz 通过
    if curl -sf --max-time 5 "http://127.0.0.1:${PROXY_PORT:-4002}/healthz" >/dev/null 2>&1; then
      log "gateway healthy: db=$db_state litellm=$ll_state proxy healthz OK"
      log "bootstrap done. Next: make key-create / make test"
      exit 0
    fi
  fi
done
log "WARN: services not healthy within 120s. Run: make diagnose"
exit 1