#!/usr/bin/env bash
# run-all.sh — 测试入口
# 用法: run-all.sh {basic|auth|openai|stream|tools|longcontext|recovery|all}
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a
API="http://127.0.0.1:${LITELLM_PORT:-4000}"
mode="${1:-basic}"
rc=0

run() {
  local f="$1"
  if [ -f "$DIR/$f" ]; then
    echo; echo "########## $f ##########"
    bash "$DIR/$f" || rc=1
  else
    echo "SKIP: $f not present"
  fi
}

case "$mode" in
  basic)
    run test-auth.sh
    code=$(curl -s -o /tmp/models_body -w '%{http_code}' --max-time 10 "$API/v1/models" -H "Authorization: Bearer $LITELLM_MASTER_KEY")
    if [ "$code" = 200 ] && grep -q '"qwen4"' /tmp/models_body; then
      echo "PASS: /v1/models contains qwen4 alias"
    else
      echo "FAIL: /v1/models (code=$code)"; head -c 300 /tmp/models_body; rc=1
    fi
    ;;
  auth)   run test-auth.sh ;;
  openai) run test-openai.py ;;
  stream) run test-streaming.py ;;
  tools)  run test-tools.py ;;
  longcontext) run test-long-context.py ;;
  recovery) run test-recovery.sh ;;
  all) for m in test-auth.sh test-openai.py test-streaming.py test-tools.py test-recovery.sh; do run "$m"; done ;;
  *) echo "usage: run-all.sh {basic|auth|openai|stream|tools|longcontext|recovery|all}"; exit 2 ;;
esac
exit $rc