#!/usr/bin/env bash
# 共享函数库：所有脚本 source 本文件
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_DIR
COMPOSE="docker compose"
COMPOSE_FILE="$PROJECT_DIR/compose.yaml"
ENV_FILE="$PROJECT_DIR/.env"
LOCK_DIR="$PROJECT_DIR/.lock"
LOG_DIR="$PROJECT_DIR/logs"
mkdir -p "$LOG_DIR"

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

# 并发锁：防止两个脚本同时操作 docker
with_lock() {
  local name="${1:-global}"
  local lock="$LOCK_DIR/$name.lock"
  mkdir -p "$LOCK_DIR"
  if ! mkdir "$lock" 2>/dev/null; then
    # 锁超过 10 分钟视为 stale
    if [ -n "$(find "$lock" -mmin +10 2>/dev/null)" ]; then
      log "WARN: stale lock $name removed"
      rmdir "$lock" 2>/dev/null || true
      mkdir "$lock" 2>/dev/null || die "cannot acquire lock $name"
    else
      die "another operation holds lock '$name' (lock: $lock)"
    fi
  fi
  # 注册清理：用全局变量记录，函数退出时释放
  _ACTIVE_LOCK="$lock"
  trap '_release_lock' RETURN
}

_release_lock() {
  [ -n "${_ACTIVE_LOCK:-}" ] && rmdir "$_ACTIVE_LOCK" 2>/dev/null || true
  _ACTIVE_LOCK=""
}

compose() {
  ( cd "$PROJECT_DIR" && $COMPOSE -f "$COMPOSE_FILE" "$@" )
}

require_env() {
  [ -f "$ENV_FILE" ] || die ".env not found. Run: cp .env.example .env && fill in secrets (or use scripts/bootstrap.sh)"
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
  for var in "$@"; do
    [ -n "${!var:-}" ] || die "required env var $var is empty (check .env)"
  done
}

# 敏感信息过滤：输出前遮蔽 key/token/password 样式字段
redact() {
  sed -E 's/(sk-[A-Za-z0-9_-]{6})[A-Za-z0-9_-]+/\1***REDACTED***/g; s/(token["'"'"']?[:=]["'"'"']? ?)[A-Za-z0-9._-]{10,}/\1***REDACTED***/Ig; s/(password["'"'"']?[:=]["'"'"']? ?)[^ "'"'"']+/\1***REDACTED***/Ig'
}

check_disk_space() {
  # 返回根分区可用 GB；低于阈值告警
  local avail_gb
  avail_gb=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
  echo "$avail_gb"
}