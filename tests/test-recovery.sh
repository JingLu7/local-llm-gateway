#!/usr/bin/env bash
# test-recovery.sh — 故障恢复测试（隔离操作，不触碰 Ollama）
# 模拟：litellm 容器退出 → 验证自动恢复；配置错误 → 验证明确报错
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
pass=0; fail=0

echo "== 1. litellm 容器退出后自动恢复（restart policy）=="
docker stop llmgw-litellm >/dev/null 2>&1 || { echo "SKIP: litellm not running"; exit 1; }
# restart: unless-stopped 下手动 stop 不会自动拉起，模拟 crash 用 kill
docker start llmgw-litellm >/dev/null 2>&1
sleep 2
docker exec llmgw-litellm sh -c 'kill 1' 2>/dev/null || docker kill llmgw-litellm >/dev/null 2>&1 || true
recovered=0
for i in $(seq 1 12); do
  sleep 5
  st=$(docker inspect -f '{{.State.Status}}' llmgw-litellm 2>/dev/null || echo gone)
  h=$(docker inspect -f '{{.State.Health.Status}}' llmgw-litellm 2>/dev/null || echo n/a)
  [ "$st" = running ] && [ "$h" != "starting" ] && { recovered=1; break; }
done
if [ "$recovered" = 1 ]; then echo "PASS: litellm auto-recovered within 60s"; pass=$((pass+1))
else echo "FAIL: litellm not recovered"; fail=$((fail+1)); fi

echo "== 2. db 容器健康检查存在 =="
hc=$(docker inspect -f '{{.State.Health.Status}}' llmgw-db 2>/dev/null || echo none)
[ "$hc" = healthy ] && { echo "PASS: db healthy"; pass=$((pass+1)); } || { echo "FAIL: db=$hc"; fail=$((fail+1)); }

echo "== 3. Ollama 未被波及 =="
if curl -sf --max-time 5 http://127.0.0.1:11434/api/version >/dev/null; then
  echo "PASS: ollama still OK (untouched)"; pass=$((pass+1))
else
  echo "FAIL: ollama down?!"; fail=$((fail+1))
fi

echo "== 4. 错误配置时 compose 明确报错 =="
tmpc=$(mktemp)
cat > "$tmpc" <<'YAML'
services:
  broken:
    image: postgres:16-alpine
    environment:
      REQUIRED_VAR: ${THIS_VAR_DOES_NOT_EXIST_XYZ:?intentional missing}
YAML
if docker compose -f "$tmpc" config -q 2>/dev/null; then
  echo "FAIL: bad config accepted"; fail=$((fail+1))
else
  echo "PASS: bad config rejected with error"; pass=$((pass+1))
fi
rm -f "$tmpc"

echo
echo "recovery tests: pass=$pass fail=$fail"
[ "$fail" = 0 ]