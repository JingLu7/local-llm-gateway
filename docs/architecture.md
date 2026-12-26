# 系统架构 — local-llm-gateway

## 总体结构

```
外部 Agent / DSH / 应用程序
        │
        │ HTTPS + 虚拟 API Key
        ▼
Cloudflare Edge（公网入口，仅推理路由）
        │  Named Tunnel（outbound，本机不开放入站端口）
        ▼
┌─ 本地 Ubuntu 服务器 (192.168.10.239) ─────────────────────┐
│                                                            │
│  Docker Compose 内部网络 (bridge: internal)                 │
│  ┌──────────────┐   ┌───────────────┐   ┌─────────────┐  │
│  │ cloudflared  │──▶│ llmgw-proxy   │──▶│  LiteLLM    │  │
│  │ (tunnel)     │   │ nginx 白名单  │   │   :4000     │  │
│  └──────────────┘   │ 宿主机:4002   │   └──────┬──────┘  │
│   公网入口=4002      │ (路径/方法白名单)│          │         │
│                     └───────────────┘  pg      │         │
│                                        ┌──────▼──────┐  │
│                                        │ PostgreSQL  │  │
│                                        │ 16-alpine   │  │
│                                        │(不发布端口) │  │
│                                        └─────────────┘  │
│                                                            │
│  宿主机 systemd（Docker 外部）                               │
│  ┌─────────────────┐    host-gateway（LiteLLM 回源推理）      │
│  │ Ollama 0.40.21  │◀────────────────── LiteLLM             │
│  │ qwen4-35b-a3b   │   0.0.0.0:11434                        │
│  │ NUM_PARALLEL=1  │   (RTX 4090D 48GB, 512K ctx,           │
│  └─────────────────┘    Q4 KV cache, KEEP_ALIVE=-1)         │
│                                                            │
│  外部访问路径（两条，互不依赖）：                            │
│  ① Cloudflare → Named Tunnel → cloudflared 容器 →           │
│     llmgw-proxy:4002（白名单）→ LiteLLM:4000 → Ollama:11434 │
│  ② Tailscale Funnel → 宿主机 tailscaled 直接转发 127.0.0.1:4002│
│     → llmgw-proxy（不经 cloudflared 容器）                   │
│  （两条路径都只到 4002 白名单代理，不得直连 LiteLLM）        │
└────────────────────────────────────────────────────────────┘
```

## 组件职责

| 组件 | 职责 | 管理方式 |
|---|---|---|
| Ollama | 模型推理（不改动） | 现有 systemd（系统级） |
| LiteLLM | OpenAI 兼容网关：鉴权、虚拟 Key、限流、路由、用量统计 | Docker Compose |
| llmgw-proxy | 公网入口路径/方法白名单反向代理（仅放行推理 API，拒绝管理路由） | Docker Compose（nginx:4002） |
| PostgreSQL | LiteLLM 虚拟 Key/用量/配置持久化 | Docker Compose（命名卷 pgdata） |
| cloudflared | 公网隧道入口（outbound 连接 Cloudflare，指向 llmgw-proxy:4002） | Docker Compose（profile: tunnel） |
| systemd user timers | 健康检查（60s）、每日备份 | 用户级 systemd（Linger=yes） |

## 关键设计决策

### 1. Ollama 连接：host-gateway，不改 Ollama
Ollama 监听 `0.0.0.0:11434`（现有配置），容器通过
`extra_hosts: host.docker.internal:host-gateway` + `OLLAMA_API_BASE=http://host.docker.internal:11434`
访问。**不需要修改 Ollama 任何配置，不影响 DSH 现有局域网直连链路**
（DSH 走 `http://192.168.10.239:11434/v1`，与网关完全独立）。

### 2. 模型协议：ollama_chat/ 前缀（原生 API 适配）
`model: ollama_chat/qwen4-35b-a3b` 让 LiteLLM 走 Ollama 原生 `/api/chat` 适配
（LiteLLM 内部 `ollama/`=generate、`ollama_chat/`=chat 两条独立路径；实测
`ollama/` 前缀在 /v1/responses 桥接下会强制误调工具，`ollama_chat/` 工具按需
调用准确，2026-12-25 修复）。相比 `openai/` 前缀打 `/v1/chat/completions`，
对 tool_calls、think 语义、options 透传更完整。`drop_params` 不显式设置
（用 LiteLLM 默认）：对按 User-Agent 识别的 agentic CLI（Codex 等）自动丢弃
上游不支持的参数（Issue #9 的兼容处理），普通 API 调用仍严格校验、不静默丢弃。

### 3. 网络暴露面最小化
- LiteLLM 容器内监听 `0.0.0.0:4000`（compose.yaml 未设绑定变量，LiteLLM
  默认绑定全部接口），但**无任何宿主机端口映射**且仅挂 internal 网络，
  公网不可直达；「公网不可达」依赖的是这两层，**不是**进程级回环绑定。
- PostgreSQL 无任何宿主机端口映射（避开已被占用的 5432）。
- Ollama 11434 不经 Tunnel/映射暴露。
- cloudflared（或 Tailscale Funnel）只指向 llmgw-proxy 白名单代理（:4002），
  路径/方法白名单由代理统一实施；管理路由（/key/*、/user/*、/ui）不发布。
  示例配置 `config/cloudflared.example.yaml` 的 service 必须是
  `http://llmgw-proxy:4002`，**不得**直连 LiteLLM:4000（会绕过白名单，
  Issue #17）。管理员操作一律走本地 `make key-*` 命令（127.0.0.1 + master key）。

### 4. 并发模型
Ollama `NUM_PARALLEL=1`：同一时刻只处理一个请求。LiteLLM 侧虚拟 Key
默认 `max_parallel=1`，避免公网请求排队打满本地队列挤占 DSH 会话。
`num_retries: 0`：禁止对已开始生成的请求自动重试（防重复 prefill/工具调用）。

### 5. 长上下文与 Cloudflare 超时（重要限制）
- Ollama 真悬崖 = n_ctx − 1 = 524287 token；配置 `max_input_tokens: 480000`
  预留输出与模板开销。
- **Cloudflare 代理对"无数据返回"的请求有 ~100s 超时（524）**。
  加大 LiteLLM timeout 无法绕过（超时发生在 Cloudflare 边缘）。
- 缓解：流式请求下 Ollama/LiteLLM 会持续产生 SSE 事件；但**长 prefill 阶段
  （首 token 之前）没有数据返回**，512K 级 prefill 可能触发 524。
  实测结论见 reports/acceptance.md；若确认触发，备用方案为 FRP + 中转服务器
  （不自动购买）。
- 健康检查绝不发送长上下文请求。

## 数据流（一次公网推理请求）

1. 客户端 → `https://api.<domain>/v1/chat/completions`（Bearer 虚拟 Key）
2. Cloudflare Edge → Tunnel → cloudflared 容器 → **llmgw-proxy:4002**（白名单代理）
3. llmgw-proxy 按路径/方法白名单放行推理 API，`auth_request` 子请求到
   LiteLLM `/key/health` 校验虚拟 Key；不在白名单的路径一律 404
4. 放行后回源 LiteLLM:4000：限流（RPM/TPM/并发）
5. LiteLLM 适配为 Ollama 原生请求 → host.docker.internal:11434 → Ollama 推理
6. SSE 流式原路返回；usage 记账写入 PostgreSQL

> 注：公网入口是 llmgw-proxy:4002 白名单代理，**不是** LiteLLM:4000。
> cloudflared 的 service 必须指向 `http://llmgw-proxy:4002`（见
> `config/cloudflared.example.yaml`）；直连 LiteLLM 会绕过白名单，把
> /ui、/key/* 等管理路由暴露公网（Issue #17 的教训）。

## 故障域与恢复

| 故障 | 行为 |
|---|---|
| LiteLLM 崩溃 | docker restart=unless-stopped 自动拉起；health timer 3 次失败后重启一次，10 分钟冷却，窗口内最多 3 次 |
| PostgreSQL 崩溃 | 同上自动恢复；LiteLLM 启动依赖 db healthy |
| cloudflared 断连 | 自动重连（tunnel 协议内置）；容器 restart policy 兜底 |
| Ollama 异常 | **只诊断不自动重启**（保护 KV Cache）；人工确认后处理 |
| 磁盘满 | healthcheck 告警（<3GB）；备份前检查（<2GB 拒绝） |