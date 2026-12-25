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
# Issue #13：打包失败（如 .env 缺失，tar rc=2）必须中止——旧写法 `|| true` 把失败
# 吞成"成功"，产出缺密钥配置的"备份"并报告成功，灾难恢复时才发现备份不可用。
# 不再 2>/dev/null：tar 的报错要留在日志里便于定位。
if ! tar -czf "$STAGE/config.tar.gz" -C "$PROJECT_DIR" .env compose.yaml config/; then
  rm -rf "$STAGE"
  die "config 打包失败（.env/compose.yaml/config/ 缺失或不可读），备份中止，不产出备份文件"
fi

# 3. 完整性校验：db.dump 必须能被 pg_restore --list 读出，否则中止（Issue #13）
# 旧写法把 pg_restore 结果接在 `&& rm verify-fail || true` 里，退出码被完全吞掉
# （对垃圾文件 rc=1 也毫无反应），损坏的 db.dump 照样打包；verify-fail 标记文件
# 从未被创建，属无操作。修复：校验非零即 die，不进入打包步骤。
docker exec -i llmgw-db sh -c 'cat > /tmp/verify.dump' < "$STAGE/db.dump"
if ! docker exec llmgw-db pg_restore --list /tmp/verify.dump >/dev/null; then
  docker exec llmgw-db rm -f /tmp/verify.dump || true
  rm -rf "$STAGE"
  die "db.dump 完整性校验失败（pg_restore --list 非零），备份中止，不进入打包步骤"
fi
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