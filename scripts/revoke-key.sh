#!/usr/bin/env bash
# revoke-key.sh — 撤销并删除虚拟密钥（按 key_alias 或 token 前缀）
#
# 行为说明：
#   LiteLLM 的 key 校验有 ~60s 内存缓存，标记 blocked 后缓存内仍可用，
#   且 blocked 记录会永久占用别名（LiteLLM 要求别名全局唯一）。
#   因此本脚本默认**直接删除**（与 LiteLLM /key/delete 语义一致）：
#   删除后别名立即释放，可重新签发同名 key。
#   如需保留记录用于审计，撤销记录已写入 reports/key-audit-revoked.txt。
#
# 用法: revoke-key.sh <key_alias|token_prefix>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock keymgmt

TARGET="${1:?usage: revoke-key.sh <key_alias|token_prefix>}"

# 查匹配项（alias / key_name / token 前缀）
row=$(docker exec llmgw-db psql -U litellm_app -d litellm -tA -c "
SELECT COALESCE(key_alias,key_name,token) FROM \"LiteLLM_VerificationToken\"
WHERE key_alias='$TARGET' OR key_name='$TARGET' OR token LIKE '$TARGET%' LIMIT 1;" 2>/dev/null || true)
[ -n "$row" ] || die "no key matching '$TARGET' (use: make key-list)"

read -r -p "Delete key '$row' (alias will be freed)? [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

# 审计记录（不含明文）
echo "$(date '+%F %T')|deleted|$row" >> "$PROJECT_DIR/reports/key-audit-revoked.txt"

n=$(docker exec llmgw-db psql -U litellm_app -d litellm -tAc "
DELETE FROM \"LiteLLM_VerificationToken\"
WHERE key_alias='$TARGET' OR key_name='$TARGET' OR token LIKE '$TARGET%';" 2>/dev/null || echo 0)
log "key '$row' deleted（别名已释放，可重新签发）。注意：LiteLLM 内存缓存 ~60s 内该 key 可能仍短暂可用。"