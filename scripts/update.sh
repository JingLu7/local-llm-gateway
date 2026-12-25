#!/usr/bin/env bash
# update.sh — 受控升级：记录当前版本→备份→改镜像 tag→重启→冒烟测试
# 用法: update.sh <image>=<new_tag> [...]  例: update.sh ghcr.io/berriai/litellm=main-v1.115.0
# 无参数则只提示。升级前强制备份；失败提示 rollback。
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock update

[ $# -ge 1 ] || { log "usage: update.sh <image>=<tag> [...]（先 make update-check 查看新版本）"; exit 1; }

# 0. 预校验参数：每个必须是 <image>=<tag>（= 两侧均非空、确含 =）。
#    放在备份/改配置之前，避免无效参数白跑一次备份、静默改坏 compose.yaml。
for spec in "$@"; do
  img="${spec%%=*}"; tag="${spec#*=}"
  if [ -z "$img" ] || [ -z "$tag" ] || [ "$img" = "$spec" ]; then
    die "invalid spec '$spec' (expected <image>=<tag>)"
  fi
done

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

# 4. 拉取并重启。逐个参数剥掉 =tag 只留镜像引用（Issue #11：旧写法
#    "${@/=*/}" 依赖 bash 对 @ 的模式替换语义，行为随版本有差异、issue
#    实测多镜像升级时 $2 起仍带 = 导致拉取失败；显式循环语义无歧义）。
pull_refs=()
for spec in "$@"; do
  pull_refs+=("${spec%%=*}")
done
compose pull "${pull_refs[@]}" 2>/dev/null || compose pull || true
compose up -d

# 5. 冒烟测试（Issue #11：litellm 容器只 expose 4000、不发布宿主机端口，
#    旧版探测宿主机 http://127.0.0.1:4000/health/liveness 必然连接被拒，
#    升级成功也误报失败并把操作者引向无效回滚）。改走真实可达入口，双检：
#    a) llmgw-litellm 容器健康状态（docker inspect，与 healthcheck.sh 同款；
#       覆盖「新镜像真的起来了」——代理 /healthz 是 nginx 静态 200，
#       代理未被重建时即使 litellm 已挂也照样返回，单靠它不够）；
#    b) 白名单代理 /healthz（宿主机 http://127.0.0.1:${PROXY_PORT:-4002}，
#       覆盖「入口可达」，与 make health 同一探针）。
#    时序：compose up -d 返回后先等 15s，再最多 8 轮 x 15s 轮询；litellm
#    健康检查 start_period 120s/interval 30s，代理依赖 litellm healthy 才
#    启动，轮询窗口覆盖冷启动等待。PROXY_PORT 与 healthcheck.sh 一致取
#    环境变量、缺省 4002（.env 未设时即 compose 发布端口）。
sleep 15
litellm_healthy=0
proxy_ok=0
for attempt in $(seq 1 8); do
  if [ "$litellm_healthy" = 0 ] && \
     [ "$(docker inspect -f '{{.State.Health.Status}}' llmgw-litellm 2>/dev/null)" = healthy ]; then
    litellm_healthy=1
  fi
  if [ "$proxy_ok" = 0 ] && \
     curl -sf --max-time 10 "http://127.0.0.1:${PROXY_PORT:-4002}/healthz" >/dev/null; then
    proxy_ok=1
  fi
  if [ "$litellm_healthy" = 1 ] && [ "$proxy_ok" = 1 ]; then
    break
  fi
  log "smoke test attempt $attempt/8 not ready (litellm healthy=$litellm_healthy, proxy=$proxy_ok), retry in 15s..."
  sleep 15
done
if [ "$litellm_healthy" = 1 ] && [ "$proxy_ok" = 1 ]; then
  log "upgrade smoke test OK (litellm healthy + proxy /healthz)"
else
  log "SMOKE TEST FAILED (litellm healthy=$litellm_healthy, proxy=$proxy_ok). Rollback with: make rollback"
  exit 1
fi
