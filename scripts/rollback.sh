#!/usr/bin/env bash
# rollback.sh — 回滚到 reports/last-upgrade-images.txt 记录的镜像版本
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock update

REC="$PROJECT_DIR/reports/last-upgrade-images.txt"
[ -s "$REC" ] || die "no rollback record ($REC). 升级前未记录版本则无法回滚。"

read -r -p "Rollback gateway to previous images? [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

# 从记录还原 compose 中的 image 行
while read -r name image _id; do
  case "$name" in
    llmgw-litellm|llmgw-cloudflared|llmgw-db)
      sed -i -E "s|^(\\s*image: )[^ ]+(\\s*#.*$)|\\1${image}\\2|" "$PROJECT_DIR/compose.yaml"
      log "restored $name -> $image (approximate, verify compose.yaml)"
      ;;
  esac
done < "$REC"

compose up -d
sleep 10
compose ps
log "rollback executed. 若数据库迁移不可逆，旧镜像可能无法直接工作——检查 litellm 日志。"