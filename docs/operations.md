# 运维说明 — local-llm-gateway

## 日常命令速查

| 命令 | 用途 |
|---|---|
| `make status` | 服务状态总览 |
| `make health` | 手动触发一次健康检查 |
| `make logs` | 跟踪日志 |
| `make diagnose` | 故障诊断（只读） |
| `make key-create / key-list / key-revoke` | 虚拟 Key 管理 |
| `make backup / verify-backup` | 备份与恢复验证 |
| `make update-check / update / rollback` | 版本管理 |
| `make test / test-long-context` | 测试 |

所有脚本幂等、带并发锁（`.lock/`）、输出脱敏、不依赖工作目录。

## 自动化运维周期

| 任务 | 周期 | 机制 |
|---|---|---|
| 轻量健康检查 | 60s | gateway-health.timer → healthcheck.sh |
| 故障自动恢复 | 连续 3 次失败触发 | healthcheck.sh 内置（冷却 10min，窗口最多 3 次） |
| 数据库+配置备份 | 每天 03:30 | gateway-backup.timer → backup.sh |
| 备份保留 | 每日 7 份 + 每周日 4 份 | backup.sh 自动清理 |
| 版本检查 | 手动 `make update-check` | 不自动升级 |

## 健康检查内容（不触发推理）

docker daemon / ollama HTTP / db 容器健康 / litellm 容器健康 /
litellm liveness / cloudflared（启用时）/ 磁盘水位告警。

**明确禁止**：健康检查发送模型请求或长上下文请求。
完整推理探测由人工执行 `make test`。

## 故障恢复策略

- 网关组件（litellm/db/cloudflared）：docker restart policy + timer 兜底，
  有限次数、有冷却，超限进入告警状态（exit 2，journal 可见 "Manual intervention"）。
- **Ollama 永不自动重启**：可能丢失所有 Agent 的 KV Cache（几十万 token 会话）。
  Ollama 无响应时先 `make diagnose` 区分：长 prefill / GPU 忙 / 队列积压 /
  进程退出 / CUDA OOM，人工决策。
- 恢复动作全部记录在 `logs/health-recovery.log`。

## 备份与恢复

- `make backup`：pg_dump（custom 格式，容器内官方工具）+ .env/compose/config 打包，
  sha256 校验和，权限 0600/0700，磁盘 <2GB 拒绝执行。
  配置打包失败或 db.dump 完整性校验（pg_restore --list）失败时**立即中止且不产出备份**
  （Issue #13 修复：旧版 `|| true` 把失败吞成"成功"，会产出缺 .env 或 dump 损坏的"备份"）。
- `make verify-backup`：恢复到**临时数据库**验证可读，不动生产。
- `make restore FILE=...`：先 verify-only，确认后 `--force` 覆盖生产（二次确认）。
- 密钥文件（.env）包含在备份 tar 内且权限收紧；如需异地备份，
  手动复制 backups/ 下文件到受保护位置。

## 升级流程（人工授权）

1. `make update-check` 看新版本
2. 阅读上游 release notes，确认 DB 迁移与 API 兼容性
3. `make update img=... tag=...`：自动先备份 → 记录当前镜像 → 改 tag →
   拉取重启 → 冒烟测试（llmgw-litellm 容器健康 + 白名单代理 /healthz 双检；
   litellm 容器不发布宿主机端口，不能直连 4000 探测，见 Issue #11）
4. 冒烟失败 → `make rollback`（注意：rollback.sh 当前有缺陷，见 Issue #10；
   冒烟失败时先 `make diagnose` 看 litellm 日志确认是否真坏，再决定回滚）
5. **数据库迁移不可逆时，回滚旧镜像可能无法工作**——升级前确认迁移方向
6. 禁止自动升级 Ollama / CUDA / 驱动 / 模型

## 资源监控（轻量）

healthcheck 记录磁盘水位；GPU/显存/温度在 `make diagnose` 与
`nvidia-smi` 查看。API 错误统计可查 LiteLLM 日志（json_logs）中的
429/500/502/503/524。预留 Webhook：LiteLLM general_settings.alerting 可接
slack/generic webhook（未部署，按需开启）。

## 常见故障

见 docs/troubleshooting.md。