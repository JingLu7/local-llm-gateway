#!/usr/bin/env bash
# voice-cleanup.sh — 语音服务启动前清理残留 GPU 显存
#
# 背景：vLLM 采用多进程架构（主进程 + VLLM::EngineCore 子进程）。
# EngineCore 崩溃后可能残留占用显存（见用户 AGENTS.md「显存纪律」），
# 导致新服务因显存不足启动失败。本脚本在 systemd ExecStartPre 阶段清理。
#
# 清理原则（安全优先）：
#   1. 绝不碰 ollama 的 llama-server（qwen4 常驻，由独立 systemd 管理）
#   2. 保留当前健康的 ASR/TTS 主进程及其子孙（EngineCore）
#   3. 只清理「孤儿」——占 GPU 但父进程链里没有存活 ASR/TTS 主进程的进程
#
# 用法：voice-cleanup.sh          # 清理孤儿残留
set -uo pipefail

ASR_PORT=8000
TTS_PORT=8010

log() { echo "[voice-cleanup $(date '+%T')] $*"; }

# command -v 兜底：systemd 环境 PATH 精简
command -v nvidia-smi >/dev/null 2>&1 || { log "nvidia-smi 不可用，跳过清理"; exit 0; }
command -v pgrep >/dev/null 2>&1 || { log "pgrep 不可用，跳过清理"; exit 0; }

# 1. 当前存活的主进程 pid（健康服务，需保留）
ASR_MAIN=$(pgrep -f "serve_vllm\.py.*--port ${ASR_PORT}" 2>/dev/null | head -1)
TTS_MAIN=$(pgrep -f "tts-server\.py.*--port ${TTS_PORT}" 2>/dev/null | head -1)

# 2. 收集所有占 GPU 的 pid（排除 ollama llama-server）
mapfile -t GPU_PIDS < <(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null \
  | tr -d ' ' | sort -u | while read -r pid; do
      [ -z "$pid" ] && continue
      # 排除 ollama（llama-server 由 ollama systemd 管理，绝不碰）
      cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
      case "$cmd" in *llama-server*) continue ;; esac
      echo "$pid"
    done)

[ "${#GPU_PIDS[@]}" -eq 0 ] && { log "无 GPU 残留进程"; exit 0; }

# 3. 判断每个 pid 是否为「存活主进程的子孙」
is_descendant_of_live_service() {
  local pid="$1" ancestor="$pid"
  for _ in 1 2 3 4 5 6; do
    local ppid
    ppid=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d ' ')
    [ -z "$ppid" ] && return 1
    [ "$ppid" = "0" ] || [ "$ppid" = "1" ] && return 1
    if [ -n "$ASR_MAIN" ] && [ "$ppid" = "$ASR_MAIN" ]; then return 0; fi
    if [ -n "$TTS_MAIN" ] && [ "$ppid" = "$TTS_MAIN" ]; then return 0; fi
    ancestor="$ppid"
  done
  return 1
}

cleaned=0
for pid in "${GPU_PIDS[@]}"; do
  # 主进程本身 → 保留
  if [ -n "$ASR_MAIN" ] && [ "$pid" = "$ASR_MAIN" ]; then continue; fi
  if [ -n "$TTS_MAIN" ] && [ "$pid" = "$TTS_MAIN" ]; then continue; fi
  # 存活服务的子孙 → 保留
  if is_descendant_of_live_service "$pid"; then continue; fi
  # 孤儿残留 → 清理
  log "清理孤儿 GPU 进程 pid=$pid ($(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | head -c 60))"
  kill -TERM "$pid" 2>/dev/null
  cleaned=$((cleaned+1))
done

if [ "$cleaned" -gt 0 ]; then
  # 等待显存释放
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    still=0
    for pid in $(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | tr -d ' '); do
      cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
      case "$cmd" in *llama-server*) continue ;; esac
      # 只检查已清理的 pid 是否还在
      if kill -0 "$pid" 2>/dev/null && ! is_descendant_of_live_service "$pid" \
         && [ "$pid" != "$ASR_MAIN" ] && [ "$pid" != "$TTS_MAIN" ]; then still=1; fi
    done
    [ "$still" = 0 ] && break
  done
  log "已清理 $cleaned 个孤儿进程，显存已释放"
else
  log "无孤儿残留，显存干净"
fi
exit 0