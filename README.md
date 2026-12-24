# local-llm-gateway

私有大模型 API 服务平台：基于本机 Ollama（RTX 4090D 48GB / qwen4-35b-a3b / 512K 上下文），
通过 LiteLLM + PostgreSQL + Cloudflare Tunnel 提供 OpenAI 兼容的公网 API，
带虚拟 Key 鉴权、限流、用量统计与自动化运维。

## 快速开始

```bash
make bootstrap    # 一键初始化部署（幂等）
make test         # 基础回归测试
make key-create   # 签发 API Key
make status       # 查看状态
make help         # 全部命令
```

## 调用方式

```python
from openai import OpenAI
client = OpenAI(
    base_url="http://127.0.0.1:4002/v1",   # 本地（经白名单代理；4000 是容器内端口，宿主机不发布）
    # base_url="https://<host>.<tailnet>.ts.net/v1",  # 公网（Tailscale Funnel，make configure-funnel 输出）
    api_key="sk-<虚拟Key>",
)
resp = client.chat.completions.create(
    model="qwen4",
    messages=[{"role": "user", "content": "你好"}],
    stream=True,
)
```

支持的接口：`/v1/chat/completions`（文字/图片/流式/工具调用）、`/v1/responses`（Codex CLI）、
`/v1/audio/speech`（TTS）、`/v1/audio/transcriptions`（ASR）、`/v1/models`。

### Codex CLI（Windows，wire_api="responses"）

保留 Codex 默认模型，用 `-p qwen` 切到本网关。实测版本：codex-cli 0.180.0-alpha.5.1（`--help`
指明 `-p qwen` 加载 `$CODEX_HOME/qwen.config.toml`，默认 `~/.codex/qwen.config.toml`）。
更高版本未实测。

**1. 写配置文件** `~/.codex/qwen.config.toml`（PowerShell）：

```toml
model_provider = "remote-qwen"
model = "qwen4"

[model_providers.remote-qwen]
name = "Remote Qwen"
base_url = "https://<host>.<tailnet>.ts.net/v1"  # make configure-funnel 输出的公网地址
env_key = "QWEN_API_KEY"
wire_api = "responses"
supports_websockets = false
```

本机访问可把 base_url 换成 `http://127.0.0.1:4002/v1`（经白名单代理；4000 是 LiteLLM
容器内端口，宿主机不发布）。公网 base_url 用 `make configure-funnel` 实际输出的
`https://<host>.<tailnet>.ts.net/v1`（tailnet 改名或重装后会变，不要写死文档地址）。
**base_url 只填到 `/v1`，不要带尾部斜杠或更多路径。**

**2. 安全输入 Key**（不进命令行历史、不写入文件）：

```powershell
# 当前会话临时输入（推荐）
$env:QWEN_API_KEY = Read-Host "API Key" -AsSecureString |
  ForEach-Object { [Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($_)) }
```

**3. 启动与切回**：

```powershell
codex -p qwen        # 使用本网关 qwen4
codex                # 不带 -p，仍用原默认模型（配置互不影响）
```

**4. 最小 SSE 自检**（不经 Codex，直接验证流式）：

```bash
curl -N "$BASE_URL/responses" \
  -H "Authorization: Bearer $QWEN_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"qwen4","input":"说一个字","stream":true,"max_output_tokens":16}'
```

预期：依次出现 `event: response.created` → 多个 `response.output_text.delta` →
`event: response.completed` 结束。若长时间无输出或中断，见下方排查。

**5. 排查**：

| 症状 | 排查 |
|---|---|
| 401 | Key 错误/过期；`make key-list` 核对，`make key-create` 重签 |
| 404 whitelist_reject | base_url 路径不对（必须 `/v1` 结尾）或用了不支持的路径 |
| 流式卡住 | 服务端 `docker logs llmgw-litellm --tail 20`；模型正忙时排队属正常（Ollama NUM_PARALLEL=1 硬串行；长 prefill 也需等待） |
| 工具不执行 | 工具由 Codex 客户端本地执行，检查 Codex 侧沙箱/审批设置；qwen4 工具调用有波动，Codex 会自动多轮重试 |
| 529/超时 | 上游 Ollama 负载高；避开 GPU 高峰或减小 max_output_tokens |

**已知限制**：qwen4 经 responses 桥接调用工具时行为有波动（可能多轮重试才收敛，
与 chat 路径特性一致）；`supports_websockets` 必须为 false（网关未实现 WebSocket）；
Windows 桌面端未实测，本节仅覆盖 CLI。

**验证范围（实测）**：codex-cli 0.125.0（Linux）经公网入口完成纯文本问答与读文件
闭环（工具真实执行、结果回传），退出码 0；Issue #9 的 parallel_tool_calls/
prompt_cache_key 兼容已修复（LiteLLM 按 Codex User-Agent 自动 drop 不支持参数，
普通 API 调用参数保护不变）。用户侧 codex-cli 0.180.0-alpha.5.1（Windows）接口
行为一致（同一 /v1/responses 端点），桌面端未实测。

## 文档

- [架构](docs/architecture.md) — 组件、网络、设计决策
- [部署](docs/deployment.md) — 安装、配置、systemd
- [运维](docs/operations.md) — 日常命令、备份、升级
- [安全](docs/security.md) — 密钥分层、暴露面控制
- [故障排查](docs/troubleshooting.md) — 症状索引

## 约束（遵守）

- 不改动现有 Ollama / CUDA / 模型 / KV Cache 配置
- 11434 与 5432 永不暴露公网；管理接口仅本地
- 固定版本镜像；日志轮转；敏感信息 0600 且不进 Git/日志