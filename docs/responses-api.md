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

## Issue #9 修复：Codex 参数兼容（2026-12-24）

**问题**：Codex CLI 真实请求携带 `parallel_tool_calls` 和 `prompt_cache_key`，
被 LiteLLM 以 `UnsupportedParamsError: ollama does not support parameters` 拒绝，
首轮对话即失败。

**根因**：`config/litellm.yaml` 显式设置 `drop_params: false`（为保护 tools/thinking
参数不被静默丢弃）。但 LiteLLM 对 agentic CLI 客户端（User-Agent 匹配
`codex[-_ /]`、Claude Code、Copilot Chat、opencode）有**自动 drop 保护**：
检测到这些客户端时自动丢弃上游不支持的参数。显式 `false` 会禁用该保护。

**修复**：删除 `litellm_settings.drop_params` 显式行（回到默认 None）。效果：
- Codex 等 agentic CLI 请求（按 User-Agent 识别）→ 自动 drop 不支持参数 ✅
- 普通 API 调用（无 CLI UA）→ 参数保护不变，不支持参数仍被拒绝 ✅
- 非全局 drop：仅对识别为 agentic CLI 的请求生效，`tools`/流式/工具回传不受影响

**真实客户端验收**（codex-cli 0.125.0，Linux；用户 Windows 端为 0.180.0-alpha.5.1）：
- `codex exec` 纯文本问答 → 退出码 0 ✅
- 读文件闭环：模型调用 `cat secret.txt`，工具真实执行，随机值 `XKCD31a83a69` 正确返回 ✅
- 已知波动：qwen4 经桥接调工具后可能生成无关后续命令（模型特性，Codex 多轮重试可收敛）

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
