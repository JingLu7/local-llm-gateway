#!/usr/bin/env bash
# create-key.sh — 创建 LiteLLM 虚拟 API Key
# 用法: create-key.sh <名称> [模型列表,逗号分隔] [rpm] [tpm] [max_parallel] [有效期天]
# 示例: create-key.sh dsh-web qwen4 60 200000 1 90
#
# 注意：管理 API 不经白名单代理（代理只放行推理路径），
# 此处通过 docker exec 在 litellm 容器内直连 127.0.0.1:4000。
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

if [ "$DAYS" -gt 0 ] 2>/dev/null; then DURATION="$((DAYS*86400))s"; else DURATION=""; fi

payload=$(python3 - "$NAME" "$MODELS" "$RPM" "$TPM" "$MAXP" "$DURATION" <<'PY'
import json,sys
name,models,rpm,tpm,maxp,dur=sys.argv[1:7]
body={"key_alias":name,"models":models.split(","),
      "rpm":int(rpm),"tpm":int(tpm),"max_parallel":int(maxp)}
if dur: body["duration"]=dur
print(json.dumps(body))
PY
)

# 经容器内 localhost 调管理 API（不经过白名单代理）
resp=$(docker exec -i llmgw-litellm python3 - "$LITELLM_MASTER_KEY" "$payload" <<'PY'
import sys,urllib.request,json
master,payload=sys.argv[1],sys.argv[2]
req=urllib.request.Request("http://127.0.0.1:4000/key/generate",
    data=payload.encode(),
    headers={"Authorization":f"Bearer {master}","Content-Type":"application/json"})
try:
    with urllib.request.urlopen(req,timeout=15) as r:
        print(r.read().decode())
except urllib.error.HTTPError as e:
    sys.stderr.write(e.read().decode()[:300]); sys.exit(1)
PY
) || die "key generate failed (gateway up? master key valid?)"

key=$(echo "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("key",""))')
[ -n "$key" ] || die "no key in response"

echo
echo "API Key created for: $NAME"
echo "  models: $MODELS | rpm=$RPM tpm=$TPM max_parallel=$MAXP duration=${DAYS:-none}d"
echo "  key: $key"
echo "  请妥善保存（仅本次显示）。丢失后可用 list-keys 查看元数据，或重新签发。"
echo
echo "$(date '+%F %T')|$NAME|$MODELS|rpm=$RPM|tpm=$TPM|maxp=$MAXP|days=${DAYS:-none}" \
  >> "$PROJECT_DIR/reports/key-audit.txt"