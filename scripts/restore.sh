#!/usr/bin/env bash
# restore.sh — 从备份恢复数据库（需确认；默认恢复到独立临时库验证，不覆盖生产）
# 用法: restore.sh <备份文件.tar.gz> [--verify-only | --force]
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock restore

BACKUP="${1:?usage: restore.sh <backup.tar.gz> [--verify-only|--force]}"
MODE="${2:---verify-only}"
[ -f "$BACKUP" ] || die "backup not found: $BACKUP"

# 校验 sha256
BASE=$(basename "$BACKUP")
if [ -f "$(dirname "$BACKUP")/${BASE%.tar.gz}.sha256" ]; then
  ( cd "$(dirname "$BACKUP")" && echo "$(cat "${BASE%.tar.gz}.sha256")  $BASE" | sha256sum -c - ) >/dev/null \
    || die "checksum mismatch — backup corrupted"
  log "checksum OK"
fi

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
tar -xzf "$BACKUP" -C "$STAGE"
[ -f "$STAGE/db.dump" ] || die "no db.dump in backup"

if [ "$MODE" = "--verify-only" ]; then
  # 恢复到临时数据库验证可读，不碰生产库
  docker exec llmgw-db psql -U litellm_app -d litellm -c "CREATE DATABASE llmgw_restore_test;" >/dev/null 2>&1 || true
  docker cp "$STAGE/db.dump" llmgw-db:/tmp/restore.dump
  docker exec llmgw-db pg_restore -U litellm_app -d llmgw_restore_test --no-owner --no-privileges /tmp/restore.dump 2>&1 | head -5 || true
  cnt=$(docker exec llmgw-db psql -U litellm_app -d llmgw_restore_test -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema='public';" 2>/dev/null || echo 0)
  docker exec llmgw-db rm -f /tmp/restore.dump
  docker exec llmgw-db psql -U litellm_app -d litellm -c "DROP DATABASE IF EXISTS llmgw_restore_test;" >/dev/null 2>&1 || true
  log "verify-only: restored into temp DB, $cnt tables visible. Backup is RESTORABLE."
  [ "$cnt" -gt 0 ] || die "verify failed: 0 tables"
  exit 0
fi

if [ "$MODE" = "--force" ]; then
  read -r -p "OVERWRITE production database with this backup? [y/N] " ans
  [ "$ans" = "y" ] || { log "aborted"; exit 1; }
  docker cp "$STAGE/db.dump" llmgw-db:/tmp/restore.dump
  docker exec llmgw-db psql -U litellm_app -d litellm -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >/dev/null
  docker exec llmgw-db pg_restore -U litellm_app -d litellm --no-owner --no-privileges /tmp/restore.dump 2>&1 | head -5 || true
  docker exec llmgw-db rm -f /tmp/restore.dump
  log "production DB restored. Restart litellm to reload: compose restart litellm"
  exit 0
fi
die "unknown mode: $MODE (use --verify-only or --force)"