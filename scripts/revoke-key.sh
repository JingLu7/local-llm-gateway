#!/usr/bin/env bash
# revoke-key.sh — 撤销并删除虚拟密钥（按 key_alias / key_name / token hash 前缀）
#
# 行为说明：
#   LiteLLM 的 key 校验有 ~60s 内存缓存，标记 blocked 后缓存内仍可用，
#   且 blocked 记录会永久占用别名（LiteLLM 要求别名全局唯一）。
#   因此本脚本默认**直接删除**（与 LiteLLM /key/delete 语义一致）：
#   删除后别名立即释放，可重新签发同名 key。
#   如需保留记录用于审计，撤销记录已写入 reports/key-audit-revoked.txt。
#
# 匹配语义（安全加固，issue #12）：
#   - 精确匹配：key_alias / key_name 全值相等。
#   - hash 前缀匹配：token 列存的是 sha256 hash（64 位 hex），明文 sk-... 前缀
#     不可能命中（旧版按明文前缀 LIKE 是死代码）；只支持 hash 前缀
#     （make key-list 显示的就是 hash 前 16 位，可直接复制使用）。
#   - 输入经 psql 变量绑定（-v tgt + :'tgt'）传入，不做字符串拼接，
#     含引号/% 的输入只被当作普通值，不会改变 SQL 结构（防注入）。
#   - 护栏：删除前展示全部匹配行并确认；删除行数与展示不符即中止；
#     target 含 LIKE 元字符（%/_）且匹配全表时拒绝执行（旧版 DELETE 无
#     LIMIT 会把 '%' 命中的全部 key 一次删光）。
#
# 用法: revoke-key.sh <key_alias|key_name|token_hash_prefix>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock keymgmt

TARGET="${1:?usage: revoke-key.sh <key_alias|key_name|token_hash_prefix>}"
[ -n "$TARGET" ] || die "target 不能为空"

# 输入校验：禁止换行与空白（绑定值本身安全，但多行输入多为误操作）
case "$TARGET" in
  *[$'\n\r\t ']*) die "target 不能包含空白或换行" ;;
esac

# 查匹配项（精确 alias/key_name 或 token hash 前缀），列出全部候选供确认。
# 输入经 psql 变量绑定（-v tgt + :'tgt'）传入：含引号/% 的输入只当普通值，
# 不会改变 SQL 结构（issue #12 修复点）。
# 退出码必须显式检查：mapfile 从进程替换读输入时恒返回 0，子命令失败
# 不会传播（bash 5.1 实测），`mapfile < <(cmd) || die` 是死代码；查询
# 结果先用命令替换接住（退出码可传播），空输出不落临时文件再 mapfile。
rows_out=$(docker exec -i llmgw-db psql -U litellm_app -d litellm \
  -v ON_ERROR_STOP=1 -v tgt="$TARGET" -tA <<'SQL'
SELECT token FROM "LiteLLM_VerificationToken"
WHERE key_alias = :'tgt' OR key_name = :'tgt' OR token LIKE :'tgt' || '%'
ORDER BY created_at;
SQL
) || die "查询失败（数据库不可用？）"
rows=()
[ -n "$rows_out" ] && mapfile -t rows <<<"$rows_out"

n_matched="${#rows[@]}"
if [ "$n_matched" -eq 0 ]; then
  die "no key matching '$TARGET' (use: make key-list)"
fi

# 安全护栏：旧版 DELETE 无 LIMIT，'%' 输入会一次删光全表（issue #12 实测）。
# 现在：① 删除前展示全部匹配行并逐条确认；② 删除行数与展示不符即中止；
# ③ 通配符护栏——target 含 LIKE 元字符（% 或 _）且匹配到全表所有行时拒绝
#   执行（'%' 之类输入；任何真实 hash 前缀/别名不会含 %，_ 在别名里合法
#   但恰好匹配全表的概率极低，拒绝+明示比静默删全表安全）。
#   精确别名/哈希前缀（不含元字符）不受此护栏影响，单行表也能正常撤销。
case "$TARGET" in
  *[%_]*)
    n_total=$(docker exec llmgw-db psql -U litellm_app -d litellm -tAc \
      "SELECT count(*) FROM \"LiteLLM_VerificationToken\"") || die "无法统计表行数"
    if [ "$n_matched" -ge 1 ] && [ "$n_matched" -eq "${n_total}" ]; then
      die "target '$TARGET' 含通配符且匹配到全部 $n_matched 条记录——拒绝执行，防误删全表；请提供完整别名或具体 key"
    fi
    ;;
esac

# 展示将删除的记录（一次查询取回 token hash 与别名；token 为 sha256 hash，
# 非明文，可安全展示；别名可能为 NULL）
show_out=$(docker exec -i llmgw-db psql -U litellm_app -d litellm \
  -v ON_ERROR_STOP=1 -v tgt="$TARGET" -tA <<'SQL'
SELECT left(token,12) || '|' || COALESCE(key_alias,key_name,'-') FROM "LiteLLM_VerificationToken"
WHERE key_alias = :'tgt' OR key_name = :'tgt' OR token LIKE :'tgt' || '%'
ORDER BY created_at;
SQL
) || die "查询失败（数据库不可用？）"
show=()
[ -n "$show_out" ] && mapfile -t show <<<"$show_out"
if [ "${#show[@]}" -ne "$n_matched" ]; then
  die "确认清单与匹配数不符（展示 ${#show[@]} 条 / 匹配 $n_matched 条），请核查数据库后重试"
fi
log "将删除以下 $n_matched 条记录（token hash 前 12 位 | 别名）："
printf '  - %s\n' "${show[@]}"

# 交互确认。stdin 无输入（非交互/管道耗尽）或读取失败时按默认 N 中止，
# 不会因 set -e 直接退出而留下"未确认却已执行"的歧义。
if ! read -r -p "确认删除上述 $n_matched 条 key（别名将被释放）？[y/N] " ans; then
  ans="n"
fi
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

# 审计记录（只记 token hash 前 12 位与匹配目标，不含明文）
for tok in "${rows[@]}"; do
  echo "$(date '+%F %T')|deleted|target=$TARGET|token_hash=${tok:0:12}" >> "$PROJECT_DIR/reports/key-audit-revoked.txt"
done

# 删除：绑定输入，按确认时展示的同一条件删除；删除行数必须与展示行数一致
tag=$(docker exec -i llmgw-db psql -U litellm_app -d litellm \
  -v ON_ERROR_STOP=1 -v tgt="$TARGET" <<'SQL'
DELETE FROM "LiteLLM_VerificationToken"
WHERE key_alias = :'tgt' OR key_name = :'tgt' OR token LIKE :'tgt' || '%';
SQL
) || die "删除失败（数据库不可用？）"

n="${tag##* }"  # psql 命令标签形如 "DELETE 2"，取行数
case "$n" in ''|*[!0-9]*) die "无法解析删除结果：'$tag'，请核查数据库" ;; esac
if [ "$n" -ne "$n_matched" ]; then
  # 极端竞态：展示与删除之间行数变了。不做补救（部分删更乱），报错让人核查。
  die "删除行数（$n）与确认时展示的行数（$n_matched）不一致，请核查数据库"
fi
log "已删除 $n 条 key（target='$TARGET'）。别名已释放，可重新签发。注意：LiteLLM 内存缓存 ~60s 内该 key 可能仍短暂可用。"