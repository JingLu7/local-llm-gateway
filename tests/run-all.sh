#!/usr/bin/env bash
# run-all.sh — 测试入口
# 用法: run-all.sh {basic|auth|openai|stream|tools|longcontext|timeout|recovery|all}
#
# 审核意见 P1-3 整改：
# - .py 用 python3、.sh 用 bash 执行（原来统一 bash 会误执行 python）
# - 失败退出码正确传播（run 捕获各自退出码）
# - API 基址走白名单代理（PROXY_PORT），不再直连 litellm
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../scripts/lib.sh"
set -a; source "$ENV_FILE" 2>/dev/null; set +a
API="http://127.0.0.1:${PROXY_PORT:-4002}"
export GATEWAY_URL="$API"
mode="${1:-basic}"
rc=0

run() {
  local f="$1"
  if [ ! -f "$DIR/$f" ]; then
    echo "SKIP: $f not present"; return 0
  fi
  echo; echo "########## $f ##########"
  local sub_rc=0
  case "$f" in
    *.py) python3 "$DIR/$f" || sub_rc=$? ;;
    *.sh) bash "$DIR/$f"      || sub_rc=$? ;;
    *)    bash "$DIR/$f"      || sub_rc=$? ;;
  esac
  if [ "$sub_rc" -eq 127 ] || [ "$sub_rc" -eq 2 ]; then
    echo "SKIP/ERROR: $f 退出码 $sub_rc（不计为通过）"; rc=1
  elif [ "$sub_rc" -ne 0 ]; then
    echo "FAIL: $f 退出码 $sub_rc"; rc=1
  fi
}

case "$mode" in
  basic)
    run test-auth.sh
    code=$(curl -s -o /tmp/models_body -w '%{http_code}' --max-time 10 "$API/v1/models" -H "Authorization: Bearer $LITELLM_MASTER_KEY")
    if [ "$code" = 200 ] && grep -q '"qwen4"' /tmp/models_body; then
      echo "PASS: /v1/models contains qwen4 alias (via proxy)"
    else
      echo "FAIL: /v1/models via proxy (code=$code)"; head -c 300 /tmp/models_body; rc=1
    fi
    ;;
  auth)   run test-auth.sh ;;
  openai) run test-openai.py ;;
  stream) run test-streaming.py ;;
  tools)  run test-tools.py ;;
  longcontext) run test-long-context.py ;;
  timeout) run test-timeout.sh ;;
  vision) run test-vision.py ;;
  voice)  run test-voice.sh ;;
  responses) run test-responses.py ;;
  backup) run test-backup-gating.py ;;
  recovery) run test-recovery.sh ;;
  bootstrap) run test-bootstrap-proxy.py ;;
  updatecheck) run test-update-check-proxy.py ;;
  tunnel) run test-tunnel-config.py ;;
  dbrole)   run test-db-role-claims.py ;;
  revoke-key) run test-revoke-key.sh ;;
  all) for m in test-db-role-claims.py test-tunnel-config.py test-auth.sh test-openai.py test-streaming.py test-tools.py test-vision.py test-voice.sh test-responses.py test-recovery.sh test-revoke-key.sh; do run "$m"; done ;;
  *) echo "usage: run-all.sh {basic|auth|openai|stream|tools|longcontext|timeout|vision|voice|responses|backup|recovery|bootstrap|updatecheck|tunnel|dbrole|revoke-key|all}"; exit 2 ;;
esac
exit $rc