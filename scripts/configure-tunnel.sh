#!/usr/bin/env bash
# configure-tunnel.sh — P3 公网隧道配置引导
# 前提：用户已在 Cloudflare 控制台创建 Named Tunnel 并把 token 写入 .env
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock tunnel

echo "=== Cloudflare Tunnel 配置检查 ==="
if ! grep -q '^CLOUDFLARE_TUNNEL_TOKEN=..' "$ENV_FILE" 2>/dev/null; then
  cat <<'EOF'
CLOUDFLARE_TUNNEL_TOKEN 尚未配置。请完成以下步骤：

1. 登录 https://dash.cloudflare.com/zero-trust → Networks → Tunnels
2. Create a tunnel → 选择 Cloudflared → 命名（如 local-llm-gateway）
3. 复制 Token，写入本项目 .env：
     CLOUDFLARE_TUNNEL_TOKEN=<粘贴 token>
4. 在 Tunnel 的 Public_hostname 标签页添加路由：
     子域名: api.<你的域名>   （仅推理入口）
     Service: HTTP → 手动填写时指向网关容器不可行（token 模式由
     cloudflared 内部路由），推荐在容器内用配置文件模式，或
     service 填 http://localhost:4000 并在 .env 说明。
   ※ token 模式下 ingress 在控制台配置；若需路由级白名单
     （只暴露 /v1/*），改用配置文件模式，参考 config/cloudflared.example.yaml
5. 重新运行: make configure-tunnel

注意：不要将 token 粘贴到聊天/工单/Git。
EOF
  exit 1
fi

require_env CLOUDFLARE_TUNNEL_TOKEN
compose --profile tunnel up -d cloudflared
sleep 5
if docker inspect -f '{{.State.Status}}' llmgw-cloudflared 2>/dev/null | grep -q running; then
  log "cloudflared running. 检查 Tunnel 状态: docker logs llmgw-cloudflared --tail 20"
  log "公网验证: curl https://<你的api域名>/v1/models -H 'Authorization: Bearer <虚拟key>'"
else
  die "cloudflared failed to start. docker logs llmgw-cloudflared"
fi