#!/usr/bin/env bash
# start.sh / stop.sh / restart.sh — 服务生命周期
set -euo pipefail
source "$(dirname "$0")/lib.sh"

cmd="${1:-start}"
with_lock compose

case "$cmd" in
  start)
    compose up -d "${@:2}"
    ;;
  start-tunnel)
    require_env CLOUDFLARE_TUNNEL_TOKEN
    compose --profile tunnel up -d cloudflared
    ;;
  stop)
    compose stop "${@:2}"
    ;;
  restart)
    compose restart "${@:2}"
    ;;
  down)
    read -r -p "This stops AND removes containers (volumes kept). Continue? [y/N] " ans
    [ "$ans" = "y" ] || { log "aborted"; exit 1; }
    compose --profile tunnel down
    ;;
  *)
    die "usage: $0 {start|start-tunnel|stop|restart|down} [services...]"
    ;;
esac
compose ps