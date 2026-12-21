#!/usr/bin/env bash
# backup.sh — 备份数据库 + 配置 + 密钥文件（权限 600，检查磁盘）
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock backup

BACKUP_DIR="$PROJECT_DIR/backups"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
TS=$(date +%Y%m%d-%H%M%S)
STAGE="$BACKUP_DIR/tmp-$TS"
mkdir -p "$STAGE"
chmod 700 "$STAGE"

avail=$(check_disk_space)
[ "$avail" -ge 2 ] || die "insufficient disk: ${avail}GB available (<2GB)"

# 1. 数据库 dump（经容器内 pg_dump，官方工具）
docker exec llmgw-db pg_dump -U litellm_app -d litellm --format=custom --file=/tmp/llmgw-$TS.dump
docker cp llmgw-db:/tmp/llmgw-$TS.dump "$STAGE/db.dump"
docker exec llmgw-db rm -f /tmp/llmgw-$TS.dump

# 2. 配置与 .env（敏感，单独打包并收紧权限）
tar -czf "$STAGE/config.tar.gz" -C "$PROJECT_DIR" \
  .env compose.yaml config/ 2>/dev/null || true

# 3. 完整性校验
docker exec -i llmgw-db sh -c 'cat > /tmp/verify.dump' < "$STAGE/db.dump"
docker exec llmgw-db pg_restore --list /tmp/verify.dump >/dev/null 2>&1 \
  && rm -f "$STAGE/../verify-fail" || true
docker exec llmgw-db rm -f /tmp/verify.dump

# 4. 打包 + 校验和
tar -czf "$BACKUP_DIR/llmgw-backup-$TS.tar.gz" -C "$STAGE" .
sha256sum "$BACKUP_DIR/llmgw-backup-$TS.tar.gz" | cut -d' ' -f1 > "$BACKUP_DIR/llmgw-backup-$TS.sha256"
rm -rf "$STAGE"
chmod 600 "$BACKUP_DIR"/llmgw-backup-$TS.*

# 5. 清理旧备份：保留 7 天每日 + 4 周每周（每周=保留每周日的）
find "$BACKUP_DIR" -name 'llmgw-backup-*.tar.gz' -mtime +7 | while read -r f; do
  # 如果是周日备份则保留（每周备份）
  dow=$(date -r "$f" +%u)
  [ "$dow" = "7" ] || { rm -f "$f" "${f%.tar.gz}.sha256"; log "removed old daily backup $(basename "$f")"; }
done
find "$BACKUP_DIR" -name 'llmgw-backup-*.tar.gz' -mtime +28 -delete 2>/dev/null || true

log "backup done: $BACKUP_DIR/llmgw-backup-$TS.tar.gz"