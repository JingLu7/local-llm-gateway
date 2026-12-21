#!/usr/bin/env bash
# update-check.sh — 检查上游新版本（只检查，不升级）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

echo "== 当前版本 =="
compose images 2>/dev/null || docker ps --format '{{.Image}}' | grep llmgw || true
echo
echo "== 上游最新 =="
export http_proxy="${http_proxy:-http://192.168.150.42:7897}" https_proxy="${https_proxy:-$http_proxy}"
ll_latest=$(timeout 20 curl -sf https://api.github.com/repos/BerriAI/litellm/releases/latest 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null || echo "?")
cf_latest=$(timeout 20 curl -sf https://api.github.com/repos/cloudflare/cloudflared/releases/latest 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null || echo "?")
echo "litellm latest:   $ll_latest   (当前: main-v1.114.2)"
echo "cloudflared latest: $cf_latest   (当前: 2026.12.2)"
echo
echo "升级流程见 docs/operations.md（需人工授权，禁止自动升级）"