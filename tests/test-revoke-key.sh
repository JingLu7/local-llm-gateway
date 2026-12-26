#!/usr/bin/env bash
# test-revoke-key.sh — revoke-key.sh / create-key.sh 安全回归（issue #12）
#
# 验证三个修复点：
#   1. psql 变量绑定（-v tgt + :'tgt'）：含引号/%/注入串的输入只当普通值，
#      不再拼接进 SQL（防注入、防语法报错被 2>/dev/null 吞掉）。
#   2. 全表通配护栏：'%' 之类命中全部行的输入一律拒绝，不执行删除
#      （旧版 DELETE 无 LIMIT 会一次删光所有 key）。
#   3. 删除行数与确认展示一致 + psql 命令标签解析。
#
# 安全设计：全程在临时数据库 llmgw_revtest 中进行（表结构与生产同名），
# 不触碰生产库数据；结束删库。需要本机 docker + llmgw-db 容器。
# 端到端用例：副本脚本（PROJECT_DIR 隔离到 mktemp 目录，审计/锁不落生产）
# + docker 包装层（重写 -U/-d 参数把 psql 指向临时库），生产库零接触。
# create-key 预检用例真跑 create-key.sh 副本（预检在管理 API 调用之前，
# 已存在别名必然先 die，不会真签发）。
# 用法: bash tests/test-revoke-key.sh   或  make test-revoke-key
set -uo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

DB_CONTAINER="${DB_CONTAINER:-llmgw-db}"
DB_USER="${DB_USER:-litellm_app}"
TESTDB="llmgw_revtest"
pass=0; fail=0

ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# 在临时库执行 SQL
tdb() { # tdb <sql>
  docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -v ON_ERROR_STOP=1 <<SQL
$1
SQL
}

# 端到端隔离副本：revoke-key.sh 经 lib.sh 按脚本位置解析 PROJECT_DIR，
# 副本放 mktemp 目录则审计文件与锁都落在临时目录，不污染生产。
WORK=$(mktemp -d)
cleanup() {
  rm -rf "$WORK"
  docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d postgres \
    -c "DROP DATABASE IF EXISTS $TESTDB" >/dev/null 2>&1 || true
}
trap cleanup EXIT
mkdir -p "$WORK/scripts" "$WORK/reports" "$WORK/.lock" "$WORK/bin"
cp scripts/lib.sh scripts/revoke-key.sh "$WORK/scripts/"
RKEY="$WORK/scripts/revoke-key.sh"

# docker 包装层：把 psql 的 -U/-d 参数重写为临时库（用环境变量传值，
# 避免包装层脚本里再嵌变量被 heredoc 展开）。重写时连同原值一起吞掉
# （skip 标记），否则原值会成为多余参数触发 psql warning。
# 必须用真实 docker 绝对路径，否则 `command docker` 会再次命中包装层自身
# 造成无限递归。
cat > "$WORK/bin/docker" <<'WRAP'
#!/usr/bin/env bash
# 测试包装：llmgw-db 上的 psql 调用重写 -d/-U 指向临时库；其余原样透传。
# -i 必须保留（heredoc SQL 经 stdin 进 psql），只重写参数不改 stdin 语义。
# 必须用真实 docker 绝对路径，否则 command docker 会再次命中包装层自身。
args=("$@"); out=(); skip=0
for ((i=0; i<${#args[@]}; i++)); do
  a="${args[$i]}"
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -d|-U)
      out+=("$a")
      case "$a" in
        -d) out+=("$LLMGW_TEST_DB") ;;
        -U) out+=("$LLMGW_TEST_USER") ;;
      esac
      skip=1;;
    *)  out+=("$a");;
  esac
done
/usr/bin/docker "${out[@]}"
WRAP
chmod +x "$WORK/bin/docker"

seed() { # 建表 + 塞测试数据（幂等：先 DROP 再建）
  tdb "DROP TABLE IF EXISTS \"LiteLLM_VerificationToken\";
CREATE TABLE \"LiteLLM_VerificationToken\"(token text PRIMARY KEY, key_alias text, key_name text, created_at timestamptz DEFAULT now());
INSERT INTO \"LiteLLM_VerificationToken\"(token,key_alias,key_name) VALUES
  (repeat('a',64),'alias-1','name-1'),
  (repeat('b',64),'alias-2','name-2'),
  (repeat('c',64),'o''brien','name-3'),
  (repeat('d',64),NULL,'name-4');" >/dev/null
}

match_count() { # match_count <target> → 匹配行数（与 revoke-key.sh 同条件）
  docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" \
    -v ON_ERROR_STOP=1 -v tgt="$1" -tA <<'SQL'
SELECT count(*) FROM "LiteLLM_VerificationToken"
WHERE key_alias = :'tgt' OR key_name = :'tgt' OR token LIKE :'tgt' || '%';
SQL
}

check() { # check <desc> <expected> <target>
  local got
  got=$(match_count "$3") || { bad "$1（查询失败）"; return; }
  [ "$got" = "$2" ] && ok "$1 (matched=$got)" || bad "$1 (expected $2, got $got)"
}

# ---------- 临时库准备 ----------
docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d postgres -tAc \
  "SELECT 1 FROM pg_database WHERE datname='$TESTDB'" | grep -q 1 \
  || docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d postgres -c "CREATE DATABASE $TESTDB" >/dev/null \
  || { echo "FAIL: 无法创建临时库 $TESTDB"; exit 1; }
seed || { echo "FAIL: 临时库建表失败"; exit 1; }

echo "== 匹配语义（绑定输入不改变 SQL 结构）=="
check "精确别名匹配"               1 "alias-1"
check "精确 key_name 匹配"         1 "name-2"
check "别名含单引号不破坏语法"     1 "o'brien"
check "注入串只当普通值"           0 "a'; DROP TABLE x; --"
check "通配 % 命中全表（交给护栏）" 4 "%"
check "hash 前缀 16 位命中"        1 "aaaaaaaaaaaaaaaa"
check "hash 前缀 12 位命中"        1 "aaaaaaaaaaaa"
check "无匹配返回 0"               0 "no-such-key"
check "明文 sk- 前缀不命中"        0 "sk-"

echo "== 全表通配护栏（matched==total 拒绝，含单行表）=="
total=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
m_wild=$(match_count "%")
if [ "$m_wild" -gt 1 ] && [ "$m_wild" -eq "$total" ]; then
  ok "'%' 会被护栏拒绝 (matched=$m_wild total=$total)"
else
  bad "'%' 护栏判定输入异常 (matched=$m_wild total=$total)"
fi
m_one=$(match_count "alias-1")
if [ "$m_one" -le 1 ] || [ "$m_one" -ne "$total" ]; then
  ok "精确别名不触发护栏 (matched=$m_one)"
else
  bad "精确别名误触护栏 (matched=$m_one total=$total)"
fi
# 单行表场景：表中只剩 1 行时 '%'（含通配符）也匹配全表，护栏必须拒绝；
# 而精确别名（不含通配符）在单行表应正常匹配、不受护栏影响。
tdb "DELETE FROM \"LiteLLM_VerificationToken\" WHERE token != repeat('a',64)" >/dev/null
m_single=$(match_count "%")
t_single=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
if [ "$m_single" -ge 1 ] && [ "$m_single" -eq "$t_single" ]; then
  ok "单行表 '%' 匹配全表（护栏按通配符+全表拒绝）(matched=$m_single total=$t_single)"
else
  bad "单行表判定输入异常 (matched=$m_single total=$t_single)"
fi
m_exact_single=$(match_count "alias-1")
[ "$m_exact_single" = 1 ] && ok "单行表精确别名正常匹配（不被护栏误伤）" || bad "单行表精确别名异常 (matched=$m_exact_single)"
# 恢复多行数据供后续用例
seed >/dev/null

echo "== 查询失败退出码传播（审查第 1 轮中风险修复回归）=="
# 旧版 mapfile < <(cmd) 恒返回 0（bash 5.1 实测），查询失败不会传播退出码，
# 两处「查询失败」die 是死代码——数据库故障被误报成 no key matching。
# 修复后查询改用命令替换接输出（退出码可传播）+ 非空才 mapfile。
# 用 if ! 结构测失败路径（对 set -e 有无都成立，不依赖本脚本的 shell 选项）。
if ! rows_out=$(exit 3); then
  ok "命令替换形态：子命令失败被 || die 接住（退出码可传播）"
else
  bad "命令替换形态：子命令失败未被捕获（die 仍是死代码）"
fi
# 对照：旧版 mapfile 进程替换形态在同样失败下恒 0（证明旧写法才是死代码）
mapfile -t probe < <(exit 3); probe_rc=$?
[ "$probe_rc" = 0 ] && ok "对照：mapfile 进程替换恒 0（旧写法确为死代码）" \
  || bad "对照异常：mapfile 进程替换 rc=$probe_rc"
out=$(printf 'aaa\nbbb\n'); rows=(); [ -n "$out" ] && mapfile -t rows <<<"$out"
[ "${#rows[@]}" = 2 ] && ok "非空输出 mapfile 正常读入 (${#rows[@]} 行)" || bad "非空输出 mapfile 异常"
out=""; rows=(); [ -n "$out" ] && mapfile -t rows <<<"$out"
[ "${#rows[@]}" = 0 ] && ok "空输出不落 mapfile（rows 保持空数组）" || bad "空输出路径异常 (rows=${#rows[@]})"

echo "== DELETE 行数与命令标签解析 =="
tdb "INSERT INTO \"LiteLLM_VerificationToken\"(token,key_alias,key_name) VALUES (repeat('a',63)||'f','alias-1','dup');" >/dev/null
tag=$(docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" \
  -v ON_ERROR_STOP=1 -v tgt="alias-1" <<'SQL'
DELETE FROM "LiteLLM_VerificationToken"
WHERE key_alias = :'tgt' OR key_name = :'tgt' OR token LIKE :'tgt' || '%';
SQL
)
n="${tag##* }"
[ "$n" = 2 ] && ok "删除 2 行解析正确 (tag='$tag')" || bad "删除行数解析错误 (tag='$tag')"
left=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "SELECT count(*) FROM \"LiteLLM_VerificationToken\" WHERE key_alias='alias-1' OR token LIKE 'aaa%'")
[ "$left" = 0 ] && ok "alias-1 两行均已删除" || bad "alias-1 残留 $left 行"

echo "== create-key.sh 别名预检（真跑脚本副本，非手抄 SQL）=="
# 上一版只重跑了一条手抄 SQL，create-key.sh 本体（-v tgt 传参、|| die、
# require_env、预检相对顺序）被改坏测试仍全绿。现在真跑副本：预检在管理
# API 调用之前，已存在别名必然先 die，不会真签发。副本的 LITELLM_MASTER_KEY
# 经 .env 提供（require_env 从 ENV_FILE 加载，env 传不进去）。
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cp "$SCRIPT_DIR/scripts/create-key.sh" "$WORK/scripts/"
printf 'LITELLM_MASTER_KEY=test-dummy-not-used\n' > "$WORK/.env"
run_create() { # run_create <name>
  PATH="$WORK/bin:$PATH" LLMGW_TEST_DB="$TESTDB" LLMGW_TEST_USER="$DB_USER" \
    bash "$WORK/scripts/create-key.sh" "$1" 2>&1
}
out=$(run_create "alias-2") || true
if echo "$out" | grep -q "别名 'alias-2' 已存在"; then
  ok "create-key 预检：已存在别名在签发前被拒"
else
  bad "create-key 预检未拦住已存在别名 (out=$out)"
fi
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
# 前节 DELETE 用例：seed 4 行 + dup 1 行 = 5 行，删除 alias-1 两行后剩 3 行；
# create-key 预检拒绝不应再增删任何行。
[ "$cnt" = 3 ] && ok "create-key 预检拒绝后行数不变（未签发）" || bad "预检拒绝后行数异常 ($cnt)"
# 绑定语义回归（create-key 预检同款查询，注入串只当普通值不命中不报错）
pre2=$(docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" \
  -v ON_ERROR_STOP=1 -v tgt="alias-2'; DROP TABLE x; --" -tA <<'SQL'
SELECT key_alias FROM "LiteLLM_VerificationToken" WHERE key_alias = :'tgt' LIMIT 1;
SQL
)
[ -z "$pre2" ] && ok "预检绑定语义：注入串不命中也不报错" || bad "预检异常 (got '$pre2')"
# 预检通过路径的隔离：用「带空格的名称」验证 create-key 与 revoke-key 的
# 输入校验已对称（低风险项修复）——签发前就被拒，同样不会真签发。
out=$(run_create "has space") || true
if echo "$out" | grep -q "名称不能包含空白或换行"; then
  ok "create-key 预检：含空白名称与 revoke-key 校验对称（签发前拒绝）"
else
  bad "create-key 含空白名称未被拒 (out=$out)"
fi

echo "== 端到端：revoke-key.sh 实跑（副本脚本 + docker 包装 + 临时库）=="
# 重建干净数据：恰好 2 行（alias-1 将被删，alias-2 保留验证只删目标行）
seed >/dev/null
docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "DELETE FROM \"LiteLLM_VerificationToken\" WHERE token NOT IN (repeat('a',64), repeat('b',64))" >/dev/null
rowcnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$rowcnt" = 2 ] || { echo "FAIL: 端到端数据准备异常 (rows=$rowcnt)"; exit 1; }

run_revoke() { # run_revoke <target> <stdin-answer>
  PATH="$WORK/bin:$PATH" LLMGW_TEST_DB="$TESTDB" LLMGW_TEST_USER="$DB_USER" \
    bash "$RKEY" "$1" <<<"$2" 2>&1
}

# 1) '%' 全表通配 → 护栏拒绝，不删任何行
out=$(run_revoke "%" "y") || true
if echo "$out" | grep -q "含通配符且匹配到全部"; then ok "端到端：'%' 被护栏拒绝"
else bad "端到端：'%' 未被护栏拒绝 (out=$out)"; fi
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$cnt" = 2 ] && ok "端到端：护栏拒绝后 0 行被删" || bad "端到端：行数异常 ($cnt)"

# 2) 注入串（不含空格，避开输入校验）→ 无匹配报错，不注入、不破坏表
out=$(run_revoke "a';DROP:TABLE:x:--" "y") || true
if echo "$out" | grep -q "no key matching"; then ok "端到端：注入串报 no key matching"
else bad "端到端：注入串未正确拒绝 (out=$out)"; fi
tbl=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM information_schema.tables WHERE table_name='LiteLLM_VerificationToken'")
[ "$tbl" = 1 ] && ok "端到端：注入未破坏表" || bad "端到端：表被破坏"

# 3) 用户取消（N）→ 不删行
out=$(run_revoke "alias-1" "n") || true
if echo "$out" | grep -q "aborted"; then ok "端到端：取消时不删除"
else bad "端到端：取消未生效 (out=$out)"; fi
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$cnt" = 2 ] && ok "端到端：取消后 0 行被删" || bad "端到端：取消后行数异常 ($cnt)"

# 4) 确认删除 → 精确删除 1 行，审计落隔离目录
out=$(run_revoke "alias-1" "y") || true
if echo "$out" | grep -q "已删除 1 条"; then ok "端到端：确认删除成功"
else bad "端到端：删除失败 (out=$out)"; fi
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$cnt" = 1 ] && ok "端到端：只删了目标行" || bad "端到端：行数异常 ($cnt)"
if [ -f "$WORK/reports/key-audit-revoked.txt" ] && grep -q "alias-1" "$WORK/reports/key-audit-revoked.txt"; then
  ok "端到端：审计记录写入隔离目录"
else
  bad "端到端：审计记录缺失"
fi

# 5) hash 前缀（16 位）→ 删除对应行（不含通配符，单行表也不受护栏影响）
out=$(run_revoke "bbbbbbbbbbbbbbbb" "y") || true
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$cnt" = 0 ] && ok "端到端：hash 前缀删除成功" || bad "端到端：hash 前缀删除失败 (cnt=$cnt out=$out)"

# 6) 单行表精确别名撤销不被护栏误伤（护栏只拦含 %/_ 的输入）
docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc \
  "INSERT INTO \"LiteLLM_VerificationToken\"(token,key_alias,key_name) VALUES (repeat('c',64),'solo-key','solo-name')" >/dev/null
out=$(run_revoke "solo-key" "y") || true
if echo "$out" | grep -q "已删除 1 条"; then ok "端到端：单行表精确别名撤销成功"
else bad "端到端：单行表精确别名撤销失败 (out=$out)"; fi
cnt=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$TESTDB" -tAc "SELECT count(*) FROM \"LiteLLM_VerificationToken\"")
[ "$cnt" = 0 ] && ok "端到端：单行表撤销后清空" || bad "端到端：单行表撤销后行数异常 ($cnt)"

echo
echo "revoke-key security tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
