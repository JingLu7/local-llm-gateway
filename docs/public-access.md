# 公网接入方案（审核意见 P3：零成本，不购买域名/服务器）

## 方案对比

| 方案 | 成本 | 固定地址 | 调用方需装客户端 | SSE 支持 | 状态 |
|---|---|---|---|---|---|
| **Tailscale Funnel**（首选） | 免费 | ✅ *.ts.net 固定 HTTPS | ❌ 无需 | ✅ 完整 | 待用户授权安装 |
| Cloudflare Named Tunnel | 需域名 | ✅ 自有域名 | ❌ 无需 | ✅ 完整 | 可替换方案 |
| ngrok 免费 | 免费 | ⚠️ 动态域名 | ❌ 无需 | ⚠️ 有限制 | 备选 |
| Cloudflare Quick Tunnel | 免费 | ❌ 临时 | ❌ 无需 | ❌ 不支持 SSE | 已排除（429 + 无 SSE） |

## 为什么选 Tailscale Funnel

- **零成本**：免费版提供固定 `*.ts.net` HTTPS 地址，无需购买域名。
- **调用方零安装**：Funnel 是公网 HTTPS 入口，任何 OpenAI 兼容客户端直接调用，
  无需安装 Tailscale 客户端（区别于普通 Tailscale 组网）。
- **完整 SSE**：走标准 HTTPS，无 Quick Tunnel 的 SSE 限制。
- **安全**：只暴露白名单代理端口 4002（已做路径/方法白名单），
  不直接暴露 LiteLLM/Ollama/PG。

## 用户需执行的步骤（需 root + 账号授权）

DSH 不代劳账号授权（遵守"不索取/公开密码、token"约束）。请用户执行：

### 1. 安装 Tailscale（需 root）
```bash
# 官方安装脚本（已下载到 /tmp/tailscale.sh，或重新获取）
curl -fsSL https://tailscale.com/install.sh | sh
```

### 2. 登录并启用 Funnel
```bash
sudo tailscale up          # 浏览器授权登录账号
sudo tailscale funnel 4002 on   # 启用 Funnel 暴露 4002 端口
```
> 若提示 Funnel 未开通，需在 Tailscale 控制台（admin → DNS/Settings）
> 或账号套餐中启用 Funnel 功能（免费版支持基本 Funnel）。

### 3. 回到本项目执行集成
```bash
cd /data/taoming/model/a-project/local-llm-gateway
make configure-funnel      # 校验登录、确认 funnel、写入 TUNNEL_TEST_BASE
make test-timeout          # 公网超时/SSE 保活实测（mock，不耗 GPU）
```

## 架构（Funnel 模式下）

```
外部客户端（OpenAI SDK / Agent）
        │ HTTPS（无需装客户端）
        ▼
Tailscale Funnel 入口（https://<host>.<tailnet>.ts.net）
        │ 转发到本机 4002
        ▼
llmgw-proxy（nginx 白名单：仅 /v1/chat/completions 等推理路径）
        │ Docker 内部网络
        ▼
LiteLLM（仅内部网络，不发布端口）──▶ Ollama（host-gateway:11434）
        │
        ▼
PostgreSQL（仅内部网络）
```

**安全边界**：
- Funnel 只暴露 4002（白名单代理），代理再过滤路径/方法。
- LiteLLM(4000)、Ollama(11434)、PG(5432) 均无公网路径。
- 管理操作（key 签发/撤销）走容器内直连，不经 Funnel。

## 可替换性

Cloudflare Named Tunnel 作为可替换接入模块保留：
- 若用户后续有域名，`make configure-tunnel` 切换。
- 两者都指向 llmgw-proxy（4002），白名单逻辑一致，切换不影响安全模型。

## 已知限制（Funnel）

- 免费版 Funnel 有带宽/连接数限制（适合个人/小团队，不适合大流量生产）。
- `*.ts.net` 域名非自有品牌，但功能完整。
- 长连接（SSE）理论上受 Funnel 超时影响——**需实测**（make test-timeout 验证 60–600s）。