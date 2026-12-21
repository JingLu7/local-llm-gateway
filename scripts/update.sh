#!/usr/bin/env bash
# update.sh — 受控升级：记录当前版本→备份→改镜像 tag→重启→冒烟测试
# 用法: update.sh <image>=<new_tag> [...]  例: update.sh ghcr.io/berriai/litellm=main-v1.115.0
# 无参数则只提示。升级前强制备份；失败提示 rollback。
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock update

[ $# -ge 1 ] || { log "usage: update.sh <image>=<tag> [...]（先 make update-check 查看新版本）"; exit 1; }

read -r -p "Proceed with upgrade? DB backup will be taken first. [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

# 1. 记录当前镜像
docker ps --format '{{.Names}} {{.Image}} {{.ID}}' | grep llmgw > "$PROJECT_DIR/reports/last-upgrade-images.txt" || true
log "current images recorded in reports/last-upgrade-images.txt"

# 2. 备份
"$PROJECT_DIR/scripts/backup.sh"

# 3. 修改 compose 中的镜像 tag
for spec in "$@"; do
  img="${spec%%=*}"; tag="${spec#*=}"
  sed -i -E "s|^(\\s*image: )${img//\//\\/}:[^ ]+|\1${img}:${tag}|" "$PROJECT_DIR/compose.yaml"
  log "compose updated: $img -> $tag"
done

# 4. 拉取并重启
compose pull "${@/=*/}" 2>/dev/null || compose pull || true
compose up -d

# 5. 冒烟测试
sleep 15
if curl -sf --max-time 10 "http://127.0.0.1:${LITELLM_PORT:-4000}/health/liveness" >/dev/null; then
  log "upgrade smoke test OK"
else
  log "SMOKE TEST FAILED. Rollback with: make rollback"
  exit 1
fi