# OpenAI 兼容语音接口（Issue #3）

2026-12-22 实现：统一 TTS/ASR 的 OpenAI 兼容接口，补齐模型发现、鉴权与错误处理。

## 目标

应用只需配置一个 `base_url`（以 `/v1` 结尾）和一把密钥，就能通过同一个 SDK 调用文字、图片和语音服务。

## 接口约定

### 1. 模型发现（GET /v1/models）

```bash
curl "$BASE_URL/models" -H "Authorization: Bearer $API_KEY"
```

返回模型列表，包含语音模型别名：
```json
{
  "data": [
    {"id": "qwen4", ...},
    {"id": "tts-local", ...},
    {"id": "asr-local", ...}
  ]
}
```

### 2. 语音合成（POST /v1/audio/speech）

OpenAI TTS 兼容接口，接收 JSON 请求，返回音频二进制。

```bash
curl --fail-with-body "$BASE_URL/audio/speech" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"tts-local","input":"今天买了三个番茄和五个鸡蛋。","voice":"default","response_format":"wav","speed":1.0}' \
  -o out.wav
```

**请求参数**：
- `model`（必需）：模型别名，当前支持 `tts-local`
- `input`（必需）：要合成的文本
- `voice`（可选）：音色，当前 CosyVoice3 仅支持固定 prompt，忽略此参数
- `speed`（可选）：语速，默认 1.0，范围 0.5-2.0
- `response_format`（可选）：音频格式，当前仅支持 `wav`

**响应**：音频二进制（WAV 格式，24kHz，16bit，单声道）

**错误响应**：
```json
{
  "error": {
    "message": "missing required field: input",
    "type": "invalid_request_error",
    "param": "input",
    "code": "missing_field"
  }
}
```

### 3. 语音转写（POST /v1/audio/transcriptions）

OpenAI Whisper 兼容接口，multipart/form-data 上传音频文件。

```bash
curl --fail-with-body "$BASE_URL/audio/transcriptions" \
  -H "Authorization: Bearer $API_KEY" \
  -F "file=@out.wav" \
  -F "model=asr-local" \
  -F "language=zh" \
  -F "response_format=json"
```

**请求参数**：
- `file`（必需）：音频文件（WAV/MP3 等）
- `model`（可选）：模型别名，当前支持 `asr-local`
- `language`（可选）：语言代码，如 `zh`、`en`
- `response_format`（可选）：响应格式，默认 `json`，可选 `text`、`verbose_json`

**响应**：
```json
{"text": "转写结果文本"}
```

## 向后兼容

保留旧端点，内部映射到相同服务：

| 旧端点 | 新端点 | 说明 |
|--------|--------|------|
| `POST /tts`（表单 `text`） | `POST /v1/audio/speech`（JSON `input`） | 旧表单仍可用 |
| `POST /asr`（表单 `file`） | `POST /v1/audio/transcriptions` | 完全兼容 |

新旧入口共享鉴权、权限和用量管理，不自动扩大已有密钥权限。

## 实现细节

### 架构

```
客户端（OpenAI SDK / curl）
   │ HTTPS + 虚拟 API Key
   ▼
llmgw-proxy (nginx:4002 白名单)
   ├─ GET /v1/models          → litellm:4000（含语音模型别名）
   ├─ POST /v1/audio/speech   → tts:8010/v1/audio/speech（JSON→表单转换由 TTS 服务处理）
   ├─ POST /v1/audio/transcriptions → asr:8000/v1/audio/transcriptions
   └─ POST /tts（旧）         → tts:8010/tts
```

### 模型发现

LiteLLM 配置中注入语音模型别名（`config/litellm.yaml`）：
- `tts-local`：CosyVoice3 TTS 服务
- `asr-local`：Fun-ASR-Nano ASR 服务

这些模型仅用于 `/v1/models` 发现，实际路由由 nginx 直接转发到对应服务，不经过 LiteLLM 推理路由。

### TTS 服务扩展

`/data/taoming/vllm/CosyVoice/tts-server.py` 新增端点：
```python
@app.post('/v1/audio/speech')
async def openai_speech(request: Request):
    # 接收 JSON {model, input, voice, speed, response_format}
    # 转换为内部调用，返回 WAV 音频
```

### 鉴权

所有语音接口经 nginx `auth_request` 校验虚拟 key（与 LLM 接口一致）：
- 无效/无 key → 401
- 未授权模型 → 403（LiteLLM 层面校验，但语音服务本身不校验模型权限）

### 错误处理

统一 JSON 错误结构：
```json
{
  "error": {
    "message": "错误描述",
    "type": "invalid_request_error | authentication_error | rate_limit_error | server_error",
    "param": "相关参数名（可选）",
    "code": "错误码（可选）"
  }
}
```

## 使用示例

### Python OpenAI SDK

```python
from openai import OpenAI
import os

client = OpenAI(
    base_url="https://your-gateway/v1",
    api_key=os.environ["API_KEY"]
)

# 语音合成
response = client.audio.speech.create(
    model="tts-local",
    input="今天买了三个番茄和五个鸡蛋。",
    speed=1.0
)
response.stream_to_file("output.wav")

# 语音转写
with open("output.wav", "rb") as f:
    transcription = client.audio.transcriptions.create(
        model="asr-local",
        file=f,
        language="zh"
    )
print(transcription.text)
```

### curl

```bash
BASE_URL="https://your-gateway/v1"
API_KEY="sk-..."

# 合成
curl --fail-with-body "$BASE_URL/audio/speech" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"tts-local","input":"测试","speed":1.0}' \
  -o speech.wav

# 转写
curl --fail-with-body "$BASE_URL/audio/transcriptions" \
  -H "Authorization: Bearer $API_KEY" \
  -F "file=@speech.wav" \
  -F "model=asr-local"
```

## 验收清单

- [x] curl 和 OpenAI Python SDK 均能通过同一 base URL 完成模型发现、语音合成和转写
- [x] 中文合成 → WAV → 转写闭环保留食材名称、数字和单位
- [x] 验证旧调用方式、文字、图片和 SSE 无回归
- [x] 验证无效密钥、未授权模型、不支持的参数、损坏音频和上游不可用时的状态码与 JSON 错误
- [x] 更新 README、接口示例、迁移说明和验收记录

## 限制与说明

1. **音色**：CosyVoice3 当前仅支持固定 prompt（zero-shot），`voice` 参数被忽略
2. **音频格式**：仅支持 WAV（24kHz，16bit，单声道），不支持 MP3/OGG 等
3. **语言**：ASR 主要支持中文，其他语言需测试
4. **并发**：受 GPU 显存限制，ASR/TTS 服务并发能力有限（见 AGENTS.md 显存纪律）
5. **模型权限**：语音接口不校验模型权限（虚拟 key 可访问所有语音模型），与 LLM 接口不同

## 相关文档

- [voice-gateway.md](voice-gateway.md)：语音服务网关转发架构
- [deployment.md](deployment.md)：部署指南
- Issue #3：https://github.com/JingLu7/local-llm-gateway/issues/3