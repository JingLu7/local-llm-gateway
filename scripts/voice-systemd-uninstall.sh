#!/usr/bin/env bash
# voice-systemd-uninstall.sh — 卸载 ASR/TTS 语音 systemd 服务
# 停止并 disable 服务，删除单元文件。不影响 ollama 与网关容器。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

UNIT_DIR="$HOME/.config/systemd/user"
log() { echo "[voice-uninstall $(date '+%T')] $*"; }

log "停止并禁用语音服务..."
systemctl --user disable --now voice-asr.service voice-tts.service 2>/dev/null || true
rm -f "$UNIT_DIR/voice-asr.service" "$UNIT_DIR/voice-tts.service"
systemctl --user daemon-reload
log "✅ 语音 systemd 服务已卸载（ASR/TTS 进程已停止）"
log "注意：ollama(qwen4) 与网关容器不受影响"