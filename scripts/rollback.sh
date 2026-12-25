#!/usr/bin/env bash
# rollback.sh — 回滚到 reports/last-upgrade-images.txt 记录的镜像版本
#
# Issue #10：旧版 sed 正则 `s|^(\s*image: )[^ ]+(\s*#.*$)|\1<image>\2|` 第二个
# 捕获组要求 image 行尾必须有 # 注释，而 compose.yaml 的 4 行 image 均无尾部
# 注释 → 正则永不匹配，sed 退出码 0 但文件一字未改，脚本却照常打印
# "restored ... (approximate)" 并 compose up -d——回滚静默失效，操作者以为
# 已回滚，实际仍跑新版本。
#
# 本版的修复（不能只按 issue 建议把尾注组改成可选）：
# - 该正则不带服务限定，一旦开始匹配（如 image 行恰好带尾注），单次 sed 会把
#   compose.yaml 里**所有** image 行都改成同一条记录的镜像（多行记录逐次覆盖，
#   最终全部变成最后一条），比"不匹配"更糟——db/nginx/litellm 全变一个镜像。
# - 因此改为逐行 awk 精确替换：按容器名反查 compose.yaml 中对应的服务块，
#   只改该块内的 image 行，且保留行尾内容（注释/空白）。
# - 回滚后逐服务校验 compose.yaml 确实含记录镜像（防再犯：不匹配/改错都当场
#   报错退出，不再静默通过）。
#
# 用法: rollback.sh   （正常经 make rollback 调用；记录由 update.sh 生成）
set -euo pipefail
source "$(dirname "$0")/lib.sh"
with_lock update

REC="$PROJECT_DIR/reports/last-upgrade-images.txt"
COMPOSE_YAML="$PROJECT_DIR/compose.yaml"
[ -s "$REC" ] || die "no rollback record ($REC). 升级前未记录版本则无法回滚。"
[ -s "$COMPOSE_YAML" ] || die "compose.yaml missing ($COMPOSE_YAML)"

# 容器名 → compose 服务名（compose.yaml: container_name llmgw-*）
declare -A SVC=( [llmgw-litellm]=litellm [llmgw-db]=db [llmgw-cloudflared]=cloudflared )

read -r -p "Rollback gateway to previous images? [y/N] " ans
[ "$ans" = "y" ] || { log "aborted"; exit 1; }

# 读记录到关联数组（同名容器后出现的行覆盖先出现的——记录格式
# `<容器名> <镜像> <容器ID>`，见 update.sh:24 docker ps --format）。
# 只认已知服务名；记录里若有其它容器（如 llmgw-proxy），跳过并提示，
# 不静默忽略。
declare -A WANT=()
while read -r name image _id; do
  [ -n "${name:-}" ] || continue
  case "$name" in
    llmgw-litellm|llmgw-db|llmgw-cloudflared) WANT[$name]=$image ;;
    *) log "WARN: record has unknown container '$name' (image $image) — skipped" ;;
  esac
done < "$REC"
[ "${#WANT[@]}" -gt 0 ] || die "record ($REC) has no known gateway containers"

# 逐容器替换 compose.yaml 中对应服务块的 image 行。
# awk 语义：进入 `^  <svc>:$` 服务块后，只改块内第一条 image 行；
# 保留 image 值后的行尾内容（注释/空白），只换镜像引用本身。
# 记录镜像做字面量处理（index/substr），不当正则——镜像名含 . 等字符无副作用。
restore_image() { # $1=容器名 $2=镜像
  local name="$1" image="$2" svc="${SVC[$1]}" tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/llgw-rollback.XXXXXX")"
  awk -v svc="$svc" -v img="$image" '
    BEGIN { in_block = 0; done = 0 }
    /^  [a-z][a-z0-9_-]*:[ \t]*$/ {
      in_block = ($0 == "  " svc ":") ? 1 : 0
      done = 0
      print
      next
    }
    in_block && !done && /^[ \t]+image:/ {
      # 拆成 [缩进+"image: "+空白][镜像引用][行尾剩余]，只替换中间段；
      # 镜像引用取到第一个空格/制表符为止（YAML 标量），行尾注释/空白原样保留
      match($0, /^[ \t]+image:[ \t]*/)
      indent = substr($0, 1, RLENGTH)
      rest = substr($0, RLENGTH + 1)
      if (match(rest, /[^ \t]/)) {
        ref = rest; tail = ""
        if (match(rest, /[ \t]/)) { ref = substr(rest, 1, RSTART - 1); tail = substr(rest, RSTART) }
        print indent img tail
        done = 1
        next
      }
    }
    { print }
  ' "$COMPOSE_YAML" > "$tmp"
  cat "$tmp" > "$COMPOSE_YAML"   # 原地写回，保留权限/属主
  rm -f "$tmp"

  # 逐服务校验：compose.yaml 该服务块内确实出现记录镜像（防静默失效再犯）
  if ! awk -v svc="$svc" -v img="$image" '
      BEGIN { in_block = 0 }
      /^  [a-z][a-z0-9_-]*:[ \t]*$/ { in_block = ($0 == "  " svc ":") ? 1 : 0; next }
      in_block && /^[ \t]+image:/ {
        sub(/^[ \t]+image:[ \t]*/, "")
        ref = $0; sub(/[ \t].*$/, "", ref)
        if (ref == img) found = 1
      }
      END { exit found ? 0 : 1 }
    ' "$COMPOSE_YAML"; then
    die "rollback verify failed: service '$svc' in compose.yaml does not now use recorded image '$image' (from $name). compose.yaml 可能被手工改过或记录不一致——请人工核对 $COMPOSE_YAML 与 $REC 后再操作。"
  fi
  log "restored $name -> $image (verified in compose.yaml)"
}

for name in "${!WANT[@]}"; do
  restore_image "$name" "${WANT[$name]}"
done

compose up -d
sleep 10
compose ps
log "rollback executed. 若数据库迁移不可逆，旧镜像可能无法直接工作——检查 litellm 日志。"
