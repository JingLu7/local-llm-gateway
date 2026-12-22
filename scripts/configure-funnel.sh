#!/usr/bin/env bash
# configure-funnel.sh — Tailscale Funnel 零成本公网接入（审核意见 P3 首选方案）
#
# 前提（需用户完成，本脚本不代劳账号授权）：
#   1. 已以 root 安装 Tailscale（官方脚本，见 docs/public-access.md）
#   2. 已 `tailscale up` 登录账号
#   3. 已在 Tailscale 控制台启用 Funnel（或账号支持 funnel）
#
# 本脚本职责：
#   - 校验 tailscale 已登录
#   - 启用 funnel（将本地 llmgw-proxy 的 4002 端口暴露为 https://<host>.<tailnet>.ts.net）
#   - 输出公网地址，供 test-timeout.sh / 客户端使用
#
# 安全：Funnel 只暴露白名单代理端口 4002（已做路径/方法白名单），
#       不直接暴露 LiteLLM(4000)/Ollama(11434)/PG(5432)。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

if ! command -v tailscale >/dev/null 2>&1; then
  die "tailscale 未安装。请以 root 运行官方安装脚本（见 docs/public-access.md）后重试。"
fi

# 校验登录状态
if ! tailscale status >/dev/null 2>&1; then
  die "tailscale 未登录。请先运行: sudo tailscale up （需账号授权）"
fi

HOSTNAME=$(tailscale status --self --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("DNSName","").rstrip("."))' 2>/dev/null || echo "")
[ -n "$HOSTNAME" ] || die "无法获取 tailscale 主机名"

log "tailscale 已登录，主机: $HOSTNAME"
log "启用 Funnel：将 127.0.0.1:4002（白名单代理）暴露为 https://$HOSTNAME"

# Funnel 要求服务监听 4000/443 之外指定端口；tailscale funnel 命令本身处理
# 注意：funnel 默认暴露 443；如需自定义端口用 tailscale funnel <port>
if tailscale funnel status 2>/dev/null | grep -q "Funnel is enabled"; then
  log "Funnel 已启用"
else
  tailscale funnel 4002 on 2>&1 | tail -3 || die "funnel 启用失败（可能需账号开通 Funnel 功能）"
fi

sleep 2
PUBLIC_URL="https://${HOSTNAME}"
log "公网入口: $PUBLIC_URL"
log "验证: curl $PUBLIC_URL/healthz"
log "下一步: 在 .env 设置 TUNNEL_TEST_BASE=$PUBLIC_URL，然后 make test-timeout"

# 写入 .env 供测试使用（不覆盖已有）
if ! grep -q '^TUNNEL_TEST_BASE=' "$ENV_FILE" 2>/dev/null; then
  echo "TUNNEL_TEST_BASE=$PUBLIC_URL" >> "$ENV_FILE"
  log "已写入 .env: TUNNEL_TEST_BASE=$PUBLIC_URL"
fi