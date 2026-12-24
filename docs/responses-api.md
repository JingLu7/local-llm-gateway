# Responses API 支持（/v1/responses）

2026-12-24 实现（Issue #7）：支持 Codex CLI 等客户端经 OpenAI Responses API 调用 qwen4。

## 架构

```
Codex CLI (wire_api="responses")
   │ HTTPS + Bearer Key
   ▼
llmgw-proxy (nginx:4002 白名单，POST /v1/responses 已放行)
   ▼
LiteLLM /v1/responses（原生端点）
   │ CHAT_COMPLETIONS_BRIDGE：responses ↔ chat/completions 协议转换
   ▼
Ollama qwen4-35b-a3b
```

**复用 LiteLLM 原生能力，零自研代理**。LiteLLM v1.114.2 内置 Responses API 端点与
chat completions 桥接（`litellm/responses/litellm_completion_transformation/`），
桥接正确性已实测验证（拦截转换层确认 function_call/function_call_output 正确转为
chat 的 assistant.tool_calls / tool 消息）。

## 兼容性范围（实测）

| 特性 | 状态 | 说明 |
|---|---|---|
| 非流式请求 | ✅ | `stream:false`，返回完整 response 对象 |
| 流式 SSE | ✅ | 事件序列完整：response.created → in_progress → output_item.added → content_part.added → output_text.delta×N → response.completed |
| `instructions` | ✅ | 系统提示生效 |
| `store`（true/false） | ✅ | 均接受；store=false 正常 |
| `reasoning.effort` | ✅ | 接受（low 实测通过） |
| tools / function_call | ✅ | function_call 输出含 name/call_id/arguments/id 完整字段 |
| function_call_output 回传 | ✅（有波动） | 桥接转换正确；qwen4 模型行为波动（见下） |
| SSE 心跳保活 | ✅ | 复用 litellm_settings.sse_keepalive_ping_interval_seconds=30 |
| Bearer Key 鉴权 | ✅ | 与其他接口同一 auth_request 机制 |
| 限流/用量 | ✅ | 走 LiteLLM 统一 key 校验（RPM/TPM/并发对 responses 同样生效） |

## 已知限制

1. **qwen4 工具调用波动**：经 responses 桥接调用工具时，模型可能多轮重试才收敛
   （幻觉工具、空参数、复读路径）。长工具历史下可能触发 Ollama "token repeat
   limit reached"（500）。**这是模型特性而非网关缺陷**——chat/completions 路径
   同样存在（test-tools.py 为此设计了 3 次重试）。Codex 客户端本身会自动多轮
   重试，实际使用中可收敛。
2. **WebSocket 不支持**：Codex 配置需 `supports_websockets = false`。
3. **未实测**：Windows Codex 桌面端；更高版本 codex-cli（实测 0.180.0-alpha.5.1）。

## 配置示例

见 README「调用方式 → Codex CLI」节。服务端无需额外配置——LiteLLM 配置不含
responses 相关条目（原生支持），nginx 白名单已放行 `POST /v1/responses`。

## 测试

`tests/test-responses.py`（`make` 回归套件含 `responses` 目标）：
非流式、流式事件序列、Codex 参数、function_call 结构、工具闭环（容忍波动）、
无效 key、未知模型，共 12 项检查。
