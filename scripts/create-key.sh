#!/usr/bin/env bash
# create-key.sh — 创建 LiteLLM 虚拟 API Key（交互式 + 非交互双模式）
#
# 交互模式（推荐）：直接运行，按提示逐项输入，全部可自定义
#   bash scripts/create-key.sh
#   make key-create
#
# 非交互模式（脚本/自动化）：带位置参数
#   bash scripts/create-key.sh <名称> [模型] [rpm] [tpm] [max_parallel] [天数]
#   例: create-key.sh cloudbase qwen4 0 0 2 0   （0=无限制）
#
# 特性：
#   - 别名唯一性预检：创建前检查别名是否已存在，存在则提示并退出（避免 400）
#   - rpm/tpm/max_parallel/days 传 0 或留空 = 无限制
#   - 管理 API 不经白名单代理，经 docker exec 在 litellm 容器内直连
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock keymgmt
require_env LITELLM_MASTER_KEY

# ---------- 参数解析：有位置参数走非交互，否则交互 ----------
INTERACTIVE=0
if [ $# -eq 0 ]; then
  INTERACTIVE=1
fi

ask() { # ask <prompt> <default> <varname>
  local prompt="$1" def="$2" __var="$3" ans
  if [ -n "$def" ]; then
    read -r -p "$prompt [$def]: " ans || ans=""
    ans="${ans:-$def}"
  else
    read -r -p "$prompt: " ans || ans=""
  fi
  printf -v "$__var" '%s' "$ans"
}

if [ "$INTERACTIVE" = 1 ]; then
  echo "=== 创建 LiteLLM API Key（交互式）==="
  echo "提示：rpm/tpm/并发/天数 输入 0 或留空 = 无限制"
  echo
  ask "Key 名称（别名，需唯一）" "" NAME
  [ -n "$NAME" ] || die "名称不能为空"
  ask "允许访问的模型（逗号分隔）" "qwen4" MODELS
  ask "RPM 每分钟请求限制（0=无限制）" "0" RPM
  ask "TPM 每分钟 token 限制（0=无限制）" "0" TPM
  ask "最大并发请求数（0=无限制）" "1" MAXP
  ask "有效期天数（0=永不过期）" "0" DAYS
else
  NAME="${1:?usage: create-key.sh <name> [models] [rpm] [tpm] [max_parallel] [days]}"
  MODELS="${2:-qwen4}"
  RPM="${3:-0}"
  TPM="${4:-0}"
  MAXP="${5:-0}"
  DAYS="${6:-0}"
fi

# 与 revoke-key.sh 的 target 校验对称（同一轮审查低风险项）：名称含空白/换行
# 时签发得出来、按别名撤销不掉（revoke-key.sh 会拒绝），且冲突提示会给出
# 必然失败的 make key-revoke 命令。统一在签发前拒绝，保证签得出就撤得掉。
case "$NAME" in
  *[$'\n\r\t ']*) die "名称不能包含空白或换行（与 make key-revoke 的 target 校验对称，含空白的别名将撤销不了）" ;;
esac

# ---------- 别名唯一性预检（LiteLLM 要求别名全局唯一）----------
# 输入经 psql 变量绑定（-v tgt + :'tgt'）传入，不做字符串拼接（issue #12）：
# 含引号/% 的名称只被当作普通值，不再破坏 SQL 语法或改变查询语义。
existing=$(docker exec -i llmgw-db psql -U litellm_app -d litellm \
  -v ON_ERROR_STOP=1 -v tgt="$NAME" -tA <<'SQL'
SELECT key_alias FROM "LiteLLM_VerificationToken" WHERE key_alias = :'tgt' LIMIT 1;
SQL
) || die "别名预检查询失败（数据库不可用？）"
if [ -n "$existing" ]; then
  die "别名 '$NAME' 已存在（LiteLLM 要求别名唯一）。请换一个名称，或先撤销/删除旧 key：make key-revoke KEY=$NAME"
fi

# ---------- 构造 payload（0/空 = 无限制，不传该字段）----------
payload=$(python3 - "$NAME" "$MODELS" "$RPM" "$TPM" "$MAXP" "$DAYS" <<'PY'
import json,sys
name,models,rpm,tpm,maxp,days=sys.argv[1:7]
def num(x):
    try: return int(x)
    except: return 0
body={"key_alias":name,"models":[m.strip() for m in models.split(",") if m.strip()]}
r,t,m,d=num(rpm),num(tpm),num(maxp),num(days)
if r>0: body["rpm"]=r
if t>0: body["tpm"]=t
if m>0: body["max_parallel"]=m
if d>0: body["duration"]=f"{d*86400}s"
print(json.dumps(body))
PY
)

# ---------- 经容器内管理 API 签发 ----------
resp=$(docker exec -i llmgw-litellm python3 - "$LITELLM_MASTER_KEY" "$payload" <<'PY'
import sys,urllib.request,json,urllib.error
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
) || die "key generate failed（网关未运行？master key 无效？别名冲突？）"

key=$(echo "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("key",""))')
[ -n "$key" ] || die "响应中无 key 字段"

fmt_limit() { [ "$1" = 0 ] || [ -z "$1" ] && echo "无限制" || echo "$1"; }
echo
echo "✅ API Key 创建成功"
echo "  名称:     $NAME"
echo "  模型:     $MODELS"
echo "  RPM:      $(fmt_limit "$RPM")"
echo "  TPM:      $(fmt_limit "$TPM")"
echo "  并发:     $(fmt_limit "$MAXP")"
if [ "$DAYS" = 0 ] || [ -z "$DAYS" ]; then echo "  有效期:   永不过期"; else echo "  有效期:   ${DAYS} 天"; fi
echo "  ─────────────────────────────"
echo "  Key:      $key"
echo "  ─────────────────────────────"
echo "  ⚠️  仅此一次显示明文，请妥善保存。丢失后只能撤销重签（数据库只存 hash）。"
echo
echo "$(date '+%F %T')|$NAME|$MODELS|rpm=$RPM|tpm=$TPM|maxp=$MAXP|days=$DAYS" \
  >> "$PROJECT_DIR/reports/key-audit.txt"