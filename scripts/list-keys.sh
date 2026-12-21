#!/usr/bin/env bash
# list-keys.sh — 列出虚拟密钥元数据（查 PostgreSQL，不显示密钥明文）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

docker exec llmgw-db psql -U litellm_app -d litellm -P pager=off -c "
SELECT left(token,10) AS token_prefix,
       COALESCE(key_alias,key_name,'-') AS alias,
       COALESCE(array_to_string(models,','),'*') AS models,
       COALESCE(rpm_limit::text,'-') AS rpm,
       COALESCE(tpm_limit::text,'-') AS tpm,
       COALESCE(max_parallel_requests::text,'-') AS maxp,
       CASE WHEN expires IS NULL THEN 'never' ELSE to_char(expires,'YYYY-MM-DD') END AS expires,
       CASE WHEN blocked THEN 'blocked' ELSE 'active' END AS status
FROM \"LiteLLM_VerificationToken\"
ORDER BY created_at DESC;" 2>/dev/null \
|| docker exec llmgw-db psql -U litellm_app -d litellm -P pager=off -c "
SELECT left(token,10) AS token_prefix,
       COALESCE(key_alias,key_name,'-') AS alias,
       COALESCE(array_to_string(models,','),'*') AS models,
       COALESCE(rpm_limit::text,'-') AS rpm,
       COALESCE(tpm_limit::text,'-') AS tpm,
       COALESCE(max_parallel_requests::text,'-') AS maxp,
       CASE WHEN expires IS NULL THEN 'never' ELSE to_char(expires,'YYYY-MM-DD') END AS expires,
       CASE WHEN blocked THEN 'blocked' ELSE 'active' END AS status
FROM \"LiteLLM_VerificationToken\";"