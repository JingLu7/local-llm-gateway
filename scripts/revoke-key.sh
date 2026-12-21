#!/usr/bin/env bash
# revoke-key.sh — 撤销虚拟密钥（按 key_alias 或 token 前缀；经 PostgreSQL blocked 标记）
# 用法: revoke-key.sh <key_alias|token前8位>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock keymgmt

TARGET="${1:?usage: revoke-key.sh <key_alias|token_prefix>}"

# 先查匹配项
row=$(docker exec llmgw-db psql -U litellm_app -d litellm -tA -c "
SELECT COALESCE(key_alias,key_name,token) FROM \"LiteLLM_VerificationToken\"
WHERE key_alias='$TARGET' OR key_name='$TARGET' OR token LIKE '$TARGET%' LIMIT 1;" 2>/dev/null || true)
[ -n "$row" ] || die "no key matching '$TARGET' (use: make key-list)"

read -r -p "Revoke key '$row'? [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

docker exec llmgw-db psql -U litellm_app -d litellm -c "
UPDATE \"LiteLLM_VerificationToken\" SET blocked=true
WHERE key_alias='$TARGET' OR key_name='$TARGET' OR token LIKE '$TARGET%';" >/dev/null
log "key '$row' blocked (revoked). 已发出的连接在下次请求时失效。"