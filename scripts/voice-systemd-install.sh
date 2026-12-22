#!/usr/bin/env bash
# voice-systemd-install.sh — 安装 ASR/TTS 语音服务为 user-level systemd 服务
#
# 功能：
#   1. 拷贝 voice-asr.service / voice-tts.service 到 ~/.config/systemd/user/
#   2. daemon-reload + enable --now（开机自启 + 立即启动）
#   3. 验证服务健康
#
# 前置：Linger=yes（user 服务开机自启前提），未开启则提示用户执行
#       sudo loginctl enable-linger zigaa
#
# 注意：安装前会停掉当前手动/bridge.py 启动的 ASR/TTS 进程，避免端口冲突。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

UNIT_DIR="$HOME/.config/systemd/user"
SYSTEMD_SRC="$PROJECT_DIR/systemd"

log() { echo "[voice-install $(date '+%T')] $*"; }
die() { echo "[voice-install ERROR] $*" >&2; exit 1; }

# ---- 前置检查 ----
command -v systemctl >/dev/null 2>&1 || die "systemctl 不可用"

# Linger 检查（user 服务开机自启）
if ! loginctl show-user "$(whoami)" 2>/dev/null | grep -q 'Linger=yes'; then
  log "警告：Linger 未开启，user 服务不会开机自启。"
  log "请执行：sudo loginctl enable-linger $(whoami)"
  log "（继续安装，但开机自启需先开启 Linger）"
fi

# ---- 停掉现有的手动 ASR/TTS 进程（避免端口冲突）----
log "检查并停掉现有手动启动的 ASR/TTS 进程..."
for pat in 'serve_vllm\.py.*--port 8000' 'tts-server\.py.*--port 8010'; do
  pids=$(pgrep -f "$pat" 2>/dev/null || true)
  if [ -n "$pids" ]; then
    log "  停掉 pid: $pids"
    for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
    # 等待退出 + 清理 EngineCore 子进程
    sleep 3
    bash "$PROJECT_DIR/scripts/voice-cleanup.sh" >/dev/null 2>&1 || true
  fi
done

# ---- 安装单元文件 ----
mkdir -p "$UNIT_DIR"
cp "$SYSTEMD_SRC/voice-asr.service" "$UNIT_DIR/"
cp "$SYSTEMD_SRC/voice-tts.service" "$UNIT_DIR/"
log "单元文件已拷贝到 $UNIT_DIR"

# ---- 加载 + 启用 + 启动 ----
systemctl --user daemon-reload
log "daemon-reload 完成"

systemctl --user enable voice-asr.service voice-tts.service 2>&1 | tail -2
log "已 enable（开机自启）"

log "启动 voice-asr（vLLM 加载模型需 ~30-60s）..."
systemctl --user start voice-asr.service
log "启动 voice-tts..."
systemctl --user start voice-tts.service

# ---- 验证健康 ----
log "等待服务就绪..."
asr_ok=0; tts_ok=0
for i in $(seq 1 60); do
  [ "$asr_ok" = 0 ] && curl -sf --max-time 3 http://127.0.0.1:8000/openapi.json >/dev/null 2>&1 && asr_ok=1
  [ "$tts_ok" = 0 ] && curl -sf --max-time 3 http://127.0.0.1:8010/health >/dev/null 2>&1 && tts_ok=1
  [ "$asr_ok" = 1 ] && [ "$tts_ok" = 1 ] && break
  sleep 2
done

echo
log "=== 安装结果 ==="
systemctl --user is-active voice-asr.service voice-tts.service 2>/dev/null || true
[ "$asr_ok" = 1 ] && log "ASR 健康：http://127.0.0.1:8000 OK" || log "ASR 未就绪（查看：journalctl --user -u voice-asr -n 30）"
[ "$tts_ok" = 1 ] && log "TTS 健康：http://127.0.0.1:8010/health OK" || log "TTS 未就绪（查看：journalctl --user -u voice-tts -n 30）"

if [ "$asr_ok" = 1 ] && [ "$tts_ok" = 1 ]; then
  log "✅ 语音服务安装完成，已纳入 systemd 管理（崩溃自动重启 + 开机自启）"
  exit 0
else
  log "⚠️  部分服务未就绪，请检查日志后重试"
  exit 1
fi