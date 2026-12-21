# SSE 兼容性调研报告 — LiteLLM 流式保活与长上下文适配

调研时间：2026-12-21
调研对象：LiteLLM v1.114.2（本机部署镜像 ghcr.io/berriai/litellm:v1.114.2）
调研方法：本地克隆源码复核（a-project/litellm，master 1.116.0-dev）+ 部署镜像内源码核对 + 实测验证

## 结论速览

| 能力 | 是否原生支持 | 配置方式 | 实测 |
|---|---|---|---|
| SSE 心跳（首 token 前保活） | ✅ 支持 | `litellm_settings.sse_keepalive_ping_interval_seconds` 或 per-deployment `keepalive_seconds` | ✅ 已实测触发 |
| 首 token 生成前流式保活 | ✅ 支持 | 同上（TTFT keepalive 路径） | ✅ |
| 长 Prefill 适配 | ✅（靠保活规避代理超时） | 同上 + `request_timeout`/`stream_timeout` | 部分（见下） |
| 客户端断开后取消上游 | ⚠️ 部分（见下） | 框架级 async 取消 | 未单独实测 |
| 完整 HTTP 错误状态码 | ✅ 支持 | 透传上游状态码 | ✅（401/403/429/500 透传） |

**核心结论：无需自研 SSE 心跳代理。** LiteLLM 已内置符合要求的保活机制，
本项目仅通过配置启用（`sse_keepalive_ping_interval_seconds: 30`，测试用 5s）。

## 1. SSE 心跳 / TTFT 保活（关键发现）

### 源码位置
- `litellm/proxy/common_utils/sse_keepalive.py`
  - `wrap_sse_stream_with_keepalive_pings()`：在 SSE 流的空闲间隙（**包括首 chunk 之前的间隙**）填充 ping。
  - `_keepalive_ping_stream()`：用 `asyncio.wait({pending}, timeout=interval)`，若上游在 interval 内未产出
    下一个 chunk，则 `yield ping_chunk`。注释明确写着 "Fill idle gaps in an SSE stream, **including the
    one before its first chunk**."
- `litellm/proxy/proxy_server.py:20029`：主 `/v1/chat/completions` 流式路径调用
  `open_sse_before_first_byte(..., ping_interval_seconds=ttft_keepalive_interval(data, router), ...)`。
- `litellm/proxy/common_request_processing.py:2371` `ttft_keepalive_interval()`：
  优先用 deployment 级 `litellm_params.keepalive_seconds`（需所有候选一致），否则回退全局
  `litellm.sse_keepalive_ping_interval_seconds`。**客户端不能自行开启**（安全设计：提前开响应是运维决策）。

### ping 格式
- 全局默认 ping chunk 为 Anthropic 风格 `event: ping\ndata: {"type": "ping"}\n\n`
  （`litellm/constants.py:808 STREAM_SSE_KEEPALIVE_PING_CHUNK`）。
- 对非 Anthropic 协议流应使用 SSE 注释 `: ping\n\n`（`SSE_COMMENT_PING`），
  任何符合 SSE 规范的客户端都会丢弃注释帧，不会误认为模型输出。
- **实测**（mock 上游静默 12s、keepalive=5s、经 LiteLLM 网关流式输出）：
  首 token 前收到 2 次 `: ping`，随后正常数据 chunk，`[DONE]` 正常终止。
  → 保活在 prefill 静默期确实生效，且不污染输出。

### 配置（已落地）
`config/litellm.yaml`：
```yaml
litellm_settings:
  sse_keepalive_ping_interval_seconds: 30
```
生产建议 15–30s：远小于 Cloudflare ~100s 代理超时，又不至于过于频繁。

## 2. 长 Prefill 与 Cloudflare 524

- Cloudflare 代理对"连接已建立但长时间无数据"的请求有 ~100s 边缘超时（返回 524）。
- **加大 LiteLLM timeout 无法绕过**——超时发生在 Cloudflare 边缘，不在 LiteLLM。
- 保活机制通过在静默期注入 ping 帧，使连接"有数据"，从而规避 524。
- **限制**：保活只能规避"无数据超时"。若单次 prefill 超过 Cloudflare 其他硬限制
  （如请求体大小、连接最长存活），保活也无能为力。512K 级 prefill 的实际表现
  需在有 Named Tunnel 后实测（见 reports/acceptance.md 待办）。
- Ollama 侧：长 prefill 期间 `NUM_PARALLEL=1` 串行，prefill ~300–6000 tok/s（视显存余量），
  512K 全量重算可能达数十秒至分钟级——正是保活要覆盖的窗口。

## 3. 客户端断开后取消上游

- LiteLLM 为 async FastAPI 架构，客户端断开时 ASGI 服务器（uvicorn）会取消请求 task，
  async generator 的 `finally`/`aclose()` 级联关闭上游 httpx 流（`sse_keepalive.py` 中
  `finally: pending.cancel(); await stream.aclose()`）。
- **未单独实测**取消传播的及时性（需要 mock 上游配合记录连接关闭时间）。
  列为验收待办。风险：若取消传播慢，Ollama 可能继续生成完当前请求（浪费算力但不致命，
  因 NUM_PARALLEL=1 会排队）。

## 4. HTTP 错误状态码

- LiteLLM 透传上游错误状态码；实测 mock 的 401/403/429/500 场景经网关返回对应码
  （test-auth.sh 已验证 401/403 鉴权语义；mock error-* 场景供 Tunnel 测试用）。
- 注意：`keepalive_ping_has_fired()` 逻辑——一旦 ping 已发出（响应头已 flush），
  后续上游错误不能再改成 HTTP 错误码，只能以 SSE 错误帧下发。这是协议层取舍：
  **保活与"提前返回真实错误码"互斥**。本项目选择保活优先（长上下文场景错误码语义
  让位于连通性），已在 docs/architecture.md 记录。

## 5. 是否需要自研心跳代理？——不需要

补充任务第 4 节列出的自研代理 11 条标准，LiteLLM 内置机制已满足大部分：
- ✅ 心跳在等待上游响应期间即启动（首 chunk 前）
- ✅ 不伪造模型 token（ping 是注释/独立事件帧）
- ✅ 不修改模型输出及 Tool Calling 数据
- ✅ 心跳不插入不完整 SSE 事件（`seal_open_sse_frame` 处理帧边界）
- ⚠️ "鉴权完成前不盲目返回 200"：LiteLLM 先鉴权再开流，满足
- ⚠️ 请求体大小/并发限制：由 LiteLLM key 限流 + Cloudflare 层承担，非心跳代理职责

**工程结论：复用 LiteLLM 原生保活，不开发新代理服务。** 符合补充任务
"优先复用已有成熟功能，不直接开发新的代理服务"的要求。

## 6. 待办（需 Named Tunnel 后实测）

1. 经真实 Cloudflare Tunnel 验证 60/120/180/300/600s 静默 prefill 是否仍触发 524。
2. 客户端断开 → 上游取消的及时性实测。
3. OpenAI SDK / DSH 对 `: ping` 注释帧与 `event: ping` 事件帧的兼容性确认
   （标准 SSE 客户端应忽略；DSH 基于 openai SDK，需验证不会因未知帧报错）。