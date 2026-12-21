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
    base_url="http://127.0.0.1:4000/v1",   # 本地
    # base_url="https://api.<your-domain>/v1",  # 公网（P3 完成后）
    api_key="sk-<虚拟Key>",
)
resp = client.chat.completions.create(
    model="qwen4",
    messages=[{"role": "user", "content": "你好"}],
    stream=True,
)
```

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