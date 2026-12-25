# Codex CLI 兼容排查与修复记录（Issue #9 / #7 后续）

2026-12-25。对应已关闭 Issue #7（/v1/responses 支持）、Issue #9（Codex 参数兼容）、PR #8（合并提交 e8439ca）。本文记录 Windows Codex CLI 0.180.0-alpha.5.1 验收通过所需的完整 compat 配置、根因、对照实验、冷启动与回滚教训、证据与限制。

## 1. 症状回顾（#9 修复后的遗留现象）

Windows 端 Codex 0.180.0-alpha.5.1 经公网（Tailscale Funnel → nginx 4002 → LiteLLM）接入 qwen4：

1. 原 `UnsupportedParamsError`（parallel_tool_calls / prompt_cache_key）在 #9 修复（去掉显式 `drop_params:false`，恢复 LiteLLM 按 UA 自动 drop）后消失——**但仅当请求 UA 匹配 `codex_cli_rs` 时**。
2. 要求模型只回 `QWEN_OK`，却收到 `{"cmd":"echo QWEN_OK"}` 形态的工具调用内容——模型在"该只回文本"时误调工具。
3. 读随机文件任务中出现 `command_execution` 类中间事件，最终仍回普通消息。
4. 纯文本回复混入长段思考正文。
5. CLI 提示缺 qwen4 metadata，使用 fallback。
6. 独立 Windows Codex 默认 UA（非 codex_cli_rs）复现 #9 两参数 400；`codex_cli_rs` UA 则通。

## 2. 根因（已证实，均有源码/实测依据）

### 2.1 工具误调用：ollama/ 前缀走 generate 路径

LiteLLM v1.114.2 `main.py:7152-7157`：`ollama/` provider 走 **generate** 分支（`_complete_ollama`），`ollama_chat/` 走 **chat** 分支（`_complete_ollama_chat`）。generate 路径在 /v1/responses 桥接下对工具语义处理不正确，**强制误调工具**；chat 路径工具按需调用准确。

对照实验（同一 read_probe 工具、temperature 0、reasoning_effort=none、指令"只回 QWEN_OK 不要用工具"）：

| 前缀 | 结果 |
|---|---|
| `ollama/` | 强制误调工具 ❌ |
| `ollama_chat/` | 精确只回文本 ✅；要求调用时也正确调用 ✅ |

修复：`config/litellm.yaml` qwen4 模型前缀 `ollama/` → `ollama_chat/`（提交 4ef23f5）。

### 2.2 参数 400：UA 门控的自动 drop

LiteLLM 对 agentic CLI 的自动 drop 由 UA 正则 `^codex[-_ /]`（大小写不敏感，`litellm_core_utils/core_helpers.py:47,66`）门控。Windows Codex 默认 UA 不匹配该正则 → 不 drop → `parallel_tool_calls`/`prompt_cache_key` 直达 Ollama 被拒（400）。`codex_cli_rs` UA 匹配下划线分支 → drop 生效 → 200。

**不依赖 UA 的替代方案**（本次未启用，记录备查）：在 qwen4 的 `litellm_params` 加 `drop_params: true` 可对该路由无条件 drop；但会扩大该路由所有不支持参数的丢弃范围，本次按"不扩大普通 API drop 范围"的要求未采用，改用客户端侧 UA compat 配置（见 §3）。

### 2.3 思考混入正文：thinking token 挤占 max_output_tokens

ollama_chat 路径下模型思考（thinking）正常经独立字段返回（`llms/ollama/chat/transformation.py:467-474` thinking→reasoning_content 映射；桥接层 `responses/.../streaming_iterator.py:836-850` 分离发射）。但思考 token 计入 `max_output_tokens`：小配额（16-64）+ 思考开启时，正文未生成完即 `response.incomplete`，表现为"截断/混入"。客户端设 `model_reasoning_effort="none"` 关闭思考后正文干净；网关侧回归测试同步加 effort=none。

## 3. Windows 验收通过的 compat 配置（已实测，可复制）

`~/.codex/qwen.config.toml`：

```toml
model_provider = "remote-qwen"
model = "qwen4"
model_reasoning_effort = "none"   # 关闭思考：防思考 token 挤占输出配额

[features]
apps = false                       # 关闭桌面 app runtime（与网关无关的进程失败源，见 §5）
plugins = false

[model_providers.remote-qwen]
name = "Remote Qwen"
base_url = "https://<host>.<tailnet>.ts.net/v1"   # make configure-funnel 输出
env_key = "QWEN_API_KEY"
wire_api = "responses"
supports_websockets = false
http_headers = { "User-Agent" = "codex_cli_rs/0.180.0" }   # 触发 LiteLLM 按 UA 自动 drop（#9 兼容）
```

等价命令行参数（不改文件时）：

```powershell
codex -p qwen -c 'model_providers.remote-qwen.http_headers.User-Agent="codex_cli_rs/0.180.0"'
```

只读沙箱：`windows.sandbox = "unelevated"`（Windows 端实测通过）。

**验收结果**（2026-12-25，Windows，公网路径）：纯文本 `QWEN_OK` 与真实读取随机文件均 exit 0 精确通过。**反向验证**：去掉 UA compat 且无桌面 UA 继承时，#9 两参数 400 仍可复现——证明 UA 是 drop 的唯一门控，compat 配置必需。

## 4. 冷启动与回滚教训（本次排障实录）

改前缀首次重启后容器约 120s 未通过健康检查，被 `gateway-health.timer` 守护重启并触发 3 分钟自动回滚。排查出两个独立原因：

1. **配置文件权限**：回滚恢复的 `config/litellm.yaml` 为 600/owner-zigaa，容器以 nonroot(65532) 运行读不了 → `PermissionError: /app/config.yaml` 崩溃循环。修复：chmod 644（自有文件恢复容器可读）。**教训：任何恢复/重写配置文件的操作必须保持 644，否则容器起不来。**
2. **启动期远程拉取 cost map**：internal 网络无外网，LiteLLM 启动时拉取远程 model_prices JSON 3 次超时，拖慢启动近 1 分钟。修复：compose.yaml litellm 服务加 `LITELLM_LOCAL_MODEL_COST_MAP: "True"` 强制使用镜像内置备份（`litellm_core_utils/get_model_cost_map.py:88`），并把 healthcheck `start_period` 30s→120s，防守护在冷启动期误判。

修复后 30s 内 healthy。

## 5. 与网关无关的问题（区分记录）

Windows Codex 桌面嵌套 CLI 曾出现 app runtime provisioning / registered Core 进程启动失败。该失败发生在 Codex 桌面端自身的进程管理链路，请求未经过网关即失败，与本网关无关；已通过 `[features] apps=false plugins=false` 关闭桌面 app runtime 规避。**Codex 桌面 GUI 模式未实测**，仅覆盖 CLI。

## 6. 证据

- 容器内源码核对：LiteLLM v1.114.2（ghcr.io/berriai/litellm:v1.114.2）`main.py`、`llms/ollama/chat/transformation.py`、`llms/ollama/common_utils.py:21,355-361`、`responses/litellm_completion_transformation/transformation.py`、`streaming_iterator.py`、`litellm_core_utils/core_helpers.py:47,66`、`tool_fields.py:94,237`。
- 回归：`tests/test-responses.py` 17 项全 PASS（含新增"带工具禁调用不误调"、"随机值仅经 function_call_output 回传"）；经 4002 代理验证无效 key 401、SSE created→completed 完整。
- Windows 端到端：codex-cli 0.180.0-alpha.5.1 公网 + qwen profile + §3 配置，exit 0（用户侧验收）。

## 7. 限制与未测项

1. Codex 桌面 GUI 模式未实测（仅 CLI）。
2. `drop_params: true` 的 UA 无关方案未启用（避免扩大丢弃范围），仅作备查。
3. qwen4 工具调用收敛波动仍存在（OBSERVE 项，非网关缺陷；chat 路径同样特性）。
4. 更高版本 codex-cli 未实测。
5. namespace 工具（Codex 29 工具含 namespace 成员）经桥接会展开为 `namespace__name` 并可能截断至 64 字符（`tool_fields.py:94,237`）；本次验收场景未触发失配，若未来出现工具结果对不上可从此查起。

## 相关文档

- [Responses API 支持](responses-api.md)（Issue #7 主体）
- [SSE 兼容性](sse-compat.md)
- [部署](deployment.md) / [架构](architecture.md)
- README「Codex CLI」节已同步 §3 配置
