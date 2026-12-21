#!/usr/bin/env bash
# uninstall.sh — 卸载：停容器、删容器；数据卷需二次确认
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock uninstall

read -r -p "Stop and remove all local-llm-gateway containers? [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }
compose --profile tunnel down --remove-orphans

read -r -p "Also DELETE the database volume (pgdata)? This is IRREVERSIBLE. [y/N] " ans2
if [ "$ans2" = "y" ]; then
  compose down -v
  log "volumes removed"
else
  log "volume kept. Remove manually: docker volume rm local-llm-gateway_pgdata"
fi
log "uninstall done. Project files and backups remain in $PROJECT_DIR"