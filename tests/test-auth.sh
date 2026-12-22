#!/usr/bin/env bash
# test-auth.sh — 安全测试：鉴权拒绝/接受、模型隔离、撤销生效、路径白名单
# 审核意见 P0-1/P0-3：新增"管理路径经白名单代理被拒"验证。
# 推理路径走代理（PROXY_PORT）；管理操作（签发/撤销 key）走容器内直连。
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a
API="http://127.0.0.1:${PROXY_PORT:-4002}"
pass=0; fail=0

t() { # t <desc> <expected_regex> <curl args...>
  local desc="$1" expect="$2"; shift 2
  local code
  code=$(curl -s -o /tmp/auth_test_body -w '%{http_code}' --max-time 30 "$@" 2>/dev/null || echo 000)
  if echo "$code" | grep -qE "$expect"; then
    echo "PASS: $desc (HTTP $code)"; pass=$((pass+1))
  else
    echo "FAIL: $desc (expected $expect got $code)"; head -c 200 /tmp/auth_test_body; echo; fail=$((fail+1))
  fi
}

BODY='{"model":"qwen4","messages":[{"role":"user","content":"hi"}],"max_tokens":1}'

echo "== 无 key 应被拒绝（经代理→litellm 鉴权）=="
t "no-key rejected" '^40[13]$' -X POST "$API/v1/chat/completions" -H 'Content-Type: application/json' -d "$BODY"

echo "== 错误 key 应被拒绝 =="
t "bad-key rejected" '^40[13]$' -X POST "$API/v1/chat/completions" -H 'Authorization: Bearer sk-invalid123' -H 'Content-Type: application/json' -d "$BODY"

echo "== master key 可调推理 =="
t "master-key inference OK" '^200$' -X POST "$API/v1/chat/completions" -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' -d "$BODY"

echo "== 路径白名单：管理路径经代理一律拒绝（P0-1）=="
for p in /key/list /key/generate /user/info /team/list /spend/keys /ui /model/info /global/spend/report; do
  t "admin path $p blocked by proxy" '^40[345]$' -X GET "$API$p" -H "Authorization: Bearer $LITELLM_MASTER_KEY"
done
t "admin path /key/list POST blocked" '^40[345]$' -X POST "$API/key/list" -H "Authorization: Bearer $LITELLM_MASTER_KEY"

echo "== 虚拟 key：推理可用 / 模型列表可用 =="
# 签发临时 key 走容器内管理面（不经代理）
tmpkey=$(docker exec -i llmgw-litellm python3 - "$LITELLM_MASTER_KEY" <<'PY'
import sys,urllib.request,json
master=sys.argv[1]
body={"key_alias":"auth-test-temp","models":["qwen4"],"duration":"120s"}
req=urllib.request.Request("http://127.0.0.1:4000/key/generate",data=json.dumps(body).encode(),
      headers={"Authorization":f"Bearer {master}","Content-Type":"application/json"})
try:
    with urllib.request.urlopen(req,timeout=15) as r: print(json.load(r).get("key",""))
except urllib.error.HTTPError as e:
    sys.stderr.write(e.read().decode()[:200]); sys.exit(1)
PY
)
if [ -n "$tmpkey" ]; then
  t "virtual key inference OK" '^200$' -X POST "$API/v1/chat/completions" -H "Authorization: Bearer $tmpkey" -H 'Content-Type: application/json' -d "$BODY"
  t "virtual key can call /v1/models" '^200$' -X GET "$API/v1/models" -H "Authorization: Bearer $tmpkey"
  echo "== 撤销后应被拒绝（LiteLLM key 缓存 TTL 默认 60s，等待生效）=="
  docker exec llmgw-db psql -U litellm_app -d litellm -c "UPDATE \"LiteLLM_VerificationToken\" SET blocked=true WHERE key_alias='auth-test-temp'" >/dev/null
  sleep 65
  t "revoked key rejected" '^40[13]$|^500$' -X POST "$API/v1/chat/completions" -H "Authorization: Bearer $tmpkey" -H 'Content-Type: application/json' -d "$BODY"
  docker exec llmgw-db psql -U litellm_app -d litellm -c "DELETE FROM \"LiteLLM_VerificationToken\" WHERE key_alias='auth-test-temp'" >/dev/null
else
  echo "FAIL: could not create temp key"; fail=$((fail+1))
fi

echo
echo "auth tests: pass=$pass fail=$fail"
[ "$fail" = 0 ]