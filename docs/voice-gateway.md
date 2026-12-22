# 语音接口转发（ASR + TTS）

2026-12-22 扩展：将本机 ASR（Fun-ASR-Nano）与 TTS（CosyVoice3）服务纳入网关白名单代理，
公网/局域网统一经虚拟 key 鉴权访问。

## 架构

```
客户端（OpenAI SDK / Agent）
   │ HTTPS + 虚拟 API Key
   ▼
llmgw-proxy (nginx:4002 白名单)
   ├─ /v1/chat/completions 等  → litellm:4000 → Ollama (qwen4)
   ├─ /v1/audio/transcriptions → asr:8000  (Fun-ASR-Nano, OpenAI Whisper 兼容)
   ├─ /asr                     → asr:8000
   ├─ /ws (WebSocket 流式)     → asr:8000/ws
   └─ /tts                     → tts:8010  (CosyVoice3)
```

ASR/TTS 是**宿主机进程**（非容器），nginx 容器经 `extra_hosts: asr/tts → host-gateway`
访问（解析到宿主机 bridge 网关，服务监听 0.0.0.0 故可达）。

## 接口清单

| 路径 | 方法 | 后端 | 鉴权 | 说明 |
|---|---|---|---|---|
| `/v1/audio/transcriptions` | POST | asr:8000 | 虚拟 key | OpenAI Whisper 兼容转写 |
| `/asr` | POST | asr:8000 | 虚拟 key | ASR 原生端点 |
| `/ws` | GET(ws) | asr:8000/ws | 虚拟 key（握手时） | WebSocket 流式 ASR |
| `/tts` | POST | tts:8010 | 虚拟 key | CosyVoice3 合成，返回 WAV |
| `/tts/health` | GET | tts:8010/health | 无 | TTS 健康检查 |

## 鉴权设计

ASR/TTS 服务**本身无鉴权**（局域网裸奔），网关层统一补鉴权：
- nginx `auth_request /_auth` 子请求 → `litellm:4000/key/health`(POST) 校验虚拟 key。
- 无效/无 key → 401，不触达后端。
- WebSocket 握手是 GET 请求，auth_request 对握手生效（握手失败即拒绝升级）。
- LLM 路径（/v1/chat/completions 等）也加了同样的 auth_request（此前由 litellm 自行鉴权，
  现在 nginx 层先校验，双重保险）。

## 使用示例

### TTS（合成语音）
```bash
curl -X POST https://<gateway>/tts \
  -H "Authorization: Bearer sk-<虚拟key>" \
  -F "text=你好，世界" -F "speed=1.0" \
  -o speech.wav
```

### ASR（转写）
```bash
curl -X POST https://<gateway>/v1/audio/transcriptions \
  -H "Authorization: Bearer sk-<虚拟key>" \
  -F "file=@audio.wav"
# → {"text": "转写结果"}
```

### ASR WebSocket 流式
```python
import websockets, asyncio
async def stream():
    async with websockets.connect(
        "wss://<gateway>/ws",
        additional_headers={"Authorization": "Bearer sk-<虚拟key>"}) as ws:
        await ws.send("START")
        # 持续发送音频帧，接收转写结果
```

## 配置位置

- nginx 路由：`config/llmgw-proxy.nginx.conf`
- asr/tts 主机别名：`compose.yaml` llmgw-proxy 的 `extra_hosts`
- 测试：`tests/test-voice.sh`（`make` 回归套件含 `voice` 目标）

## systemd 管理（2026-12-22 新增）

ASR/TTS 已纳入 user-level systemd 管理，崩溃自动重启 + 开机自启：

```bash
make voice-install     # 安装（停掉手动进程 → 装单元 → enable --now）
make voice-status      # 查看状态
make voice-uninstall   # 卸载
```

单元文件：`systemd/voice-asr.service`、`systemd/voice-tts.service`
（拷贝到 `~/.config/systemd/user/`，user-level，Linger=yes 已开启）。

关键设计：
- **崩溃自启**：`Restart=on-failure` + `RestartSec=15`（vLLM 启动慢，避免重启风暴）
- **残留清理**：`ExecStartPre=scripts/voice-cleanup.sh`——vLLM EngineCore 崩溃后
  可能残留占显存（见 AGENTS.md 显存纪律），启动前清理孤儿进程，**绝不碰 ollama llama-server**
- **进程组清理**：`KillMode=control-group` 确保 EngineCore 子进程随主进程一起清理
- **TMPDIR 指 /data**：遵循下载纪律，不写系统盘
- **bridge.py 兼容**：改造为检测常驻服务已运行则复用（不重复启动/误杀），
  未运行才自行启动（向后兼容）

日志查看：`journalctl --user -u voice-asr.service -f` / `-u voice-tts.service`

## 已知限制

1. **WebSocket 鉴权时机**：auth_request 在握手阶段校验 key；握手后长连接期间不再校验。
   如需连接级吊销，需后端配合（当前 ASR 服务无此能力）。
2. **TTS 长文本**：proxy_read_timeout 600s；超长文本合成受 TTS 服务自身性能限制。
3. **音频大小**：client_max_body_size 64m；超大音频需分块或调高。
4. **ASR/TTS 服务生命周期**：已纳入 systemd 管理（崩溃自启+开机自启，见上节）。
   网关重启不影响它们；它们崩溃时 systemd 自动拉起，期间网关返回 502 直至恢复。
5. **显存共存**：ASR/TTS 与 qwen4 共享 48GB GPU（见用户 AGENTS.md 语音链路记录），
   网关转发不改变显存占用，但并发请求会加剧显存压力。

## 与 LLM 路径的关系

- 语音接口与 LLM 接口共用同一白名单代理、同一虚拟 key 体系、同一鉴权机制。
- 一个虚拟 key 可同时访问 qwen4（LLM）+ ASR + TTS（models 字段不限制语音路径，
  因语音鉴权只校验 key 有效性，不校验模型权限）。
- 回归测试确认语音扩展未影响 LLM 路径（`tests/run-all.sh all` 全过）。