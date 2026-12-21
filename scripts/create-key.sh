#!/usr/bin/env bash
# create-key.sh — 创建 LiteLLM 虚拟 API Key
# 用法: create-key.sh <名称> [模型列表,逗号分隔] [rpm] [tpm] [max_parallel] [有效期天]
# 示例: create-key.sh dsh-web qwen4 60 200000 1 90
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock keymgmt
require_env LITELLM_MASTER_KEY

NAME="${1:?usage: create-key.sh <name> [models] [rpm] [tpm] [max_parallel] [days]}"
MODELS="${2:-qwen4}"
RPM="${3:-60}"
TPM="${4:-200000}"
MAXP="${5:-1}"
DAYS="${6:-90}"

API="http://127.0.0.1:${LITELLM_PORT:-4000}"

# 计算到期时间
if [ "$DAYS" -gt 0 ] 2>/dev/null; then
  DURATION="$((DAYS*86400))s"
else
  DURATION=""
fi

payload=$(python3 - "$NAME" "$MODELS" "$RPM" "$TPM" "$MAXP" "$DURATION" <<'PY'
import json,sys
name,models,rpm,tpm,maxp,dur=sys.argv[1:7]
body={"key_alias":name,"models":models.split(","),
      "rpm":int(rpm),"tpm":int(tpm),"max_parallel":int(maxp)}
if dur: body["duration"]=dur
print(json.dumps(body))
PY
)

resp=$(curl -sf -X POST "$API/key/generate" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d "$payload") || die "key generate failed (is gateway up? master key valid?)"

key=$(echo "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("key",""))')
[ -n "$key" ] || die "no key in response"

# 密钥只输出到终端（交互环境），不写日志/报告文件
echo
echo "API Key created for: $NAME"
echo "  models: $MODELS | rpm=$RPM tpm=$TPM max_parallel=$MAXP duration=${DAYS:-none}d"
echo "  key: $key"
echo "  请妥善保存（仅本次显示）。丢失后可用 list-keys 查看元数据，或重新签发。"
echo
# 元数据（非敏感）追加到审计文件
echo "$(date '+%F %T')|$NAME|$MODELS|rpm=$RPM|tpm=$TPM|maxp=$MAXP|days=${DAYS:-none}" \
  >> "$PROJECT_DIR/reports/key-audit.txt"