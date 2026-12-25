#!/usr/bin/env bash
# update-check.sh — 检查上游新版本（只检查，不升级）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

echo "== 当前版本 =="
compose images 2>/dev/null || docker ps --format '{{.Image}}' | grep llmgw || true
echo
echo "== 上游最新 =="
# 代理透传（Issue #15）：绝不内置默认代理——旧版硬编码的内网代理地址既不可达
# （版本检查静默输出 ?），还把私有 LAN 地址带进了公开仓库。现在只透传用户已
# 显式设置的代理环境变量；.env 可选配置 UPSTREAM_PROXY 作为替代入口。
# curl 对 https 目标只认 https_proxy（http_proxy 仅作用于 http:// 目标），
# 因此两个变量必须成对设置；用户显式设置的变量优先级高于 .env。
if [ -z "${https_proxy:-}" ] && [ -z "${HTTPS_PROXY:-}" ] && [ -z "${HTTP_PROXY:-}" ] && [ -f "$ENV_FILE" ]; then
  # 从 .env 读取 UPSTREAM_PROXY（不 source 整个文件，避免把全部键导入环境）
  _env_proxy=$(sed -n 's/^[Uu][Pp][Ss][Tt][Rr][Ee][Aa][Mm]_[Pp][Rr][Oo][Xx][Yy]=//p' "$ENV_FILE" 2>/dev/null | tail -1)
  if [ -n "${_env_proxy}" ]; then
    export http_proxy="${http_proxy:-$_env_proxy}"
    export https_proxy="${https_proxy:-$_env_proxy}"
  fi
fi
# 失败提示：让「?」不再静默——超时/网络问题要看得出来是网络问题
probe() {
  local url="$1" label="$2" body
  body=$(timeout 20 curl -sf "$url" 2>/dev/null) && echo "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null && return 0
  log "WARN: $label 检查失败（网络不通或代理失效）——请检查网络或 .env 的 UPSTREAM_PROXY"
  return 1
}
ll_latest=$(probe https://api.github.com/repos/BerriAI/litellm/releases/latest "litellm" || echo "?")
cf_latest=$(probe https://api.github.com/repos/cloudflare/cloudflared/releases/latest "cloudflared" || echo "?")
echo "litellm latest:   $ll_latest   (当前: main-v1.114.2)"
echo "cloudflared latest: $cf_latest   (当前: 2026.12.2)"
echo
echo "升级流程见 docs/operations.md（需人工授权，禁止自动升级）"