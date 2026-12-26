# 部署与配置说明 — local-llm-gateway

## 前置条件

- Ubuntu 22.04+，Docker Engine + Compose V2（已具备）
- 运行中的 Ollama（systemd，监听 0.0.0.0:11434）
- 根分区 ≥5GB 可用空间
- 出网：Docker 镜像拉取（本机经 docker.1ms.run 加速源）；Cloudflare API 可达

## 一键部署

```bash
cd /data/taoming/model/a-project/local-llm-gateway
make bootstrap        # 生成密钥(幂等) → 校验 compose → 启动 db+litellm+llmgw-proxy → 等待健康
make test             # 基础回归：鉴权拒绝/接受、模型列表、非流式
make key-create       # 签发第一个虚拟 Key（交互式，仅终端显示一次）
```

`bootstrap` 幂等：重复执行不会重新生成 Master Key / Salt Key / 数据库密码
（Salt Key 变更会使库内已存凭证不可读）。

## 目录说明

```
local-llm-gateway/
├── compose.yaml            # 服务定义（固定版本镜像、日志轮转、健康检查）
├── .env                    # 真实密钥（0600，gitignore，禁止外传）
├── .env.example            # 模板
├── Makefile                # 统一运维入口（make help 查看）
├── config/
│   ├── litellm.yaml        # 网关模型/超时/重试配置
│   └── cloudflared.example.yaml  # Tunnel ingress 模板（配置文件模式用）
├── scripts/                # 全部运维脚本（幂等、带锁、脱敏）
├── tests/                  # 验收测试
├── systemd/                # 用户级 timer 单元（健康检查/备份）
├── docs/                   # 本文档集
├── reports/                # preflight/deployment/acceptance 报告
└── backups/                # 备份输出（0700）
```

## 关键配置项（config/litellm.yaml）

| 项 | 值 | 理由 |
|---|---|---|
| model_name | `qwen4` | 对外稳定别名，指向 ollama_chat/qwen4-35b-a3b |
| max_input_tokens | 480000 | < 524287 真悬崖，预留输出+模板开销 |
| request_timeout / stream_timeout | 1800s | 长 prefill；注意这不能绕过 Cloudflare 524 |
| num_retries | 0 | 禁止重复推理/重复工具调用 |
| drop_params | 不显式设置（默认） | LiteLLM 按 User-Agent 自动 drop：agentic CLI（Codex 等）丢上游不支持的参数，普通 API 调用仍严格校验拒绝（Issue #9） |
| STORE_MODEL_IN_DB | True（compose env） | 模型入数据库管理 |

## 环境变量（.env）

| 变量 | 用途 | 谁生成 |
|---|---|---|
| LITELLM_MASTER_KEY | 管理员密钥（仅本地） | bootstrap 自动 |
| LITELLM_SALT_KEY | 库内凭证加密（不可变更） | bootstrap 自动 |
| POSTGRES_APP_PASSWORD | 应用数据库密码 | bootstrap 自动 |
| CLOUDFLARE_TUNNEL_TOKEN | Named Tunnel 凭证 | **用户手工填写** |
| PUBLIC_API_HOSTNAME | 对外子域名 | 用户决定 |

## systemd 定时器安装（用户级，无需 root）

```bash
mkdir -p ~/.config/systemd/user
cp systemd/gateway-health.{service,timer} systemd/gateway-backup.{service,timer} \
   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now gateway-health.timer gateway-backup.timer
```

注：脚本内路径为绝对路径 `/data/taoming/model/a-project/local-llm-gateway`，
若项目迁移需同步修改 systemd 单元与脚本。

## 语音服务 systemd 管理（ASR/TTS，2026-12-22 新增）

ASR（Fun-ASR-Nano:8000）与 TTS（CosyVoice3:8010）可纳入 user-level systemd，
崩溃自动重启 + 开机自启 + 启动前清理残留显存：

```bash
make voice-install     # 安装（需 Linger=yes：sudo loginctl enable-linger zigaa）
make voice-status      # 查看状态
make voice-uninstall   # 卸载
```

详见 docs/voice-gateway.md「systemd 管理」节。

## 公网接入（P3，需用户操作）

见 `scripts/configure-tunnel.sh` 输出的引导清单。核心：
1. Cloudflare 控制台创建 Named Tunnel，token 写入 `.env`
2. `make configure-tunnel` 启动 cloudflared
3. 路由（Public hostname → Service）只指向白名单代理
   `http://llmgw-proxy:4002`，子域名如 `api.example.com`。
   **不要**指向 LiteLLM:4000——那会绕过白名单代理，把 /ui、/key/* 等
   管理路由暴露公网（Issue #17）。路径/方法白名单由 llmgw-proxy 统一实施。

## 版本锁定

| 镜像 | 版本 | 来源 |
|---|---|---|
| ghcr.io/berriai/litellm | main-v1.114.2 | 官方（经 docker.1ms.run 拉取后 retag） |
| postgres | 16-alpine | 官方 |
| cloudflare/cloudflared | 2026.12.2 | 官方 |

禁止 latest。升级走 `make update-check` → 人工确认 → `make update`。