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

# 并发锁：基于 flock（进程生命周期绑定）。
# 审核意见 P1-2：mkdir+trap RETURN 的释放时机依赖函数返回，存在风险
# （如函数内再 exit、或 RETURN trap 被覆盖）。flock 持有在文件描述符上，
# 进程退出（含异常/被杀）由内核自动释放，无 stale lock 问题。
#
# 用法：
#   with_lock <name> <<'EOF'
#   ... 需要互斥的命令 ...
#   EOF
# 或函数式：
#   with_lock_fn <name> some_function arg1 arg2
with_lock() {
  local name="${1:-global}"
  local lockfile="$LOCK_DIR/$name.lock"
  mkdir -p "$LOCK_DIR"
  # 以读模式打开锁文件（不存在则创建），fd 9
  exec 9>"$lockfile" || die "cannot open lockfile $lockfile"
  if ! flock -n 9; then
    die "another operation holds lock '$name' (lockfile: $lockfile)"
  fi
  # 锁在 fd 9 上；函数返回或进程退出时 fd 关闭，内核自动释放
  LOCK_HELD_FD=9
}

# 释放当前 with_lock 持有的锁（显式调用；通常无需，fd 关闭即释放）
_release_lock() {
  if [ -n "${LOCK_HELD_FD:-}" ]; then
    eval "exec ${LOCK_HELD_FD}>&-" 2>/dev/null || true
    LOCK_HELD_FD=""
  fi
}

# 函数式加锁执行：with_lock_fn <name> <function> [args...]
with_lock_fn() {
  local name="${1:-global}"; shift
  with_lock "$name" || return $?
  "$@"
  local rc=$?
  _release_lock
  return $rc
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

# 网关 API 基址：统一走白名单代理（llmgw-proxy），不再直连 litellm:4000
gateway_url() {
  echo "http://127.0.0.1:${PROXY_PORT:-4002}"
}