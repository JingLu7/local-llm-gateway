# local-llm-gateway 私有大模型 API 网关

基于本机 Ollama(qwen4-35b-a3b,RTX 4090D 48GB)的私有 OpenAI 兼容 API 网关:LiteLLM + PostgreSQL + 白名单反向代理,公网经 Cloudflare Tunnel / Tailscale Funnel 暴露,虚拟 Key 鉴权、限流、用量统计、自动化运维。

## 结构

- `compose.yaml`:三服务(db / litellm / llmgw-proxy),固定版本镜像,仅内部网络
- `config/litellm.yaml`:LiteLLM 配置(模型、限流、master key)
- `config/llmgw-proxy.nginx.conf`:白名单反向代理(仅放行推理路径)
- `scripts/`:运维脚本(bootstrap/start/backup/restore/healthcheck/diagnose/key-* 等),入口 `lib.sh`
- `tests/`:回归测试(auth/openai/stream/tools/vision/voice/long-context/timeout/recovery)
- `systemd/`:gateway-health / gateway-backup / voice-asr / voice-tts 的 service+timer
- `docs/`:架构、部署、运维、安全、故障排查、OpenAI 兼容语音、SSE 兼容、限流并发分析
- `ops/`:看板接入与交付流水线配置(delivery.json、merge-mode.json、审查器、issue 轮询)
- `.github/workflows/check.yml`:交付流水线合并前等待的完整检查

## 命令

- `make test`:基础回归测试(鉴权/模型列表/非流式)
- `make health`:一次轻量健康检查(不触发推理)
- `make diagnose`:只读故障诊断
- `make backup` / `make restore`:数据库备份与恢复

## 审查要点

审查这个项目的改动时,重点看:

1. **暴露面(红线)**:11434(Ollama)与 5432(PostgreSQL)永不暴露公网;LiteLLM 只绑 127.0.0.1;管理接口仅本地。`config/llmgw-proxy.nginx.conf` 的白名单、`compose.yaml` 的端口发布与网络隔离是安全边界,改动必须确认没有新增公网可达路径。
2. **密钥与敏感信息(红线)**:master key / salt key / 数据库密码 / tunnel token 只进 `.env`(0600,被 .gitignore 排除),禁止写进代码、配置、文档、日志或提交。虚拟 key 签发/撤销走 `scripts/create-key.sh` / `revoke-key.sh`,不直连管理面。
3. **Ollama 配置不可动(红线)**:不改 Ollama / CUDA / 模型 / KV Cache 配置;健康检查与测试不得触发模型加载或长上下文请求(见 `docs/operations.md` 健康检查内容)。
4. **镜像固定版本**:`compose.yaml` 禁用 latest;升级镜像要显式改版本号并验证。
5. **脚本幂等与退出码**:`scripts/` 下脚本要可重复执行、失败退出码正确传播;`tests/run-all.sh` 对退出码 127/2 视为 SKIP/ERROR 不计通过。
6. **备份可恢复**:`scripts/backup.sh` / `restore.sh` 改动要确认备份产物仍能被恢复脚本正确读取(备份含数据库转储与 .env,属敏感数据,恢复路径不落 Git)。
7. **不重复造轮子**:公共函数在 `scripts/lib.sh`(锁、日志、环境加载),新脚本复用而不是复制。

## 红线(必须开卡等人,不要自己决定)

- **架构改动**:新增/删除进程或服务、改动双进程职责边界、改数据库 schema 与迁移策略、改网络拓扑与暴露面
- **删数据 / 停服**:删除或改写真实数据库、备份、密钥;停止正在运行的服务
- **花钱 / 对外**:调用付费 API、给仓库以外的人发消息、真实访问外部站点
- **改产品方向**:改变项目定位或核心功能取舍
- **新建或轮换密钥、修改权限**:签发/撤销/轮换 master key、salt key、数据库密码、tunnel token;改动文件权限或访问控制

红线之外的判断(功能实现、bug 修复、测试补充、文档修订、命名、范围取舍)自己定,并在 执行日志.md 留痕「决定:XXX,理由:XXX」。