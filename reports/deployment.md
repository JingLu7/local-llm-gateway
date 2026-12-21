# 部署报告 — local-llm-gateway

部署时间：2026-12-21 11:26–11:45 (Asia/Shanghai)
部署人：DSH lead agent
项目路径：`/data/taoming/model/a-project/local-llm-gateway`

## 已部署组件

| 组件 | 版本 | 状态 | 端口/网络 |
|---|---|---|---|
| PostgreSQL | 16-alpine | running (healthy) | 仅 Docker 内部网络，不发布宿主机端口 |
| LiteLLM | v1.114.2 (ghcr.io/berriai/litellm) | running (healthy) | 127.0.0.1:4000 |
| cloudflared | 2026.12.2 | 镜像就绪，未启动（待 P3） | profile: tunnel |
| Ollama（现有） | 0.40.21 | running，未改动 | 0.0.0.0:11434（保持） |

## 部署过程记录

1. **镜像获取**：国内网络直连 Docker Hub 超时，daemon 无代理。
   采用 crane（go-containerregistry）经代理 `192.168.150.42:7897` 拉取
   tarball 后 `docker load` 导入。三个镜像均成功导入并 retag 为官方名。
2. **密钥生成**：bootstrap 自动生成 Master Key / Salt Key / DB 密码（openssl rand），
   写入 .env（0600，gitignore）。幂等：重复运行不重新生成。
3. **启动问题修复**：
   - config/litellm.yaml 权限 0600 导致容器内 nonroot 用户读不到 → chmod 644。
   - OLLAMA_API_BASE 未注入容器环境 → 加入 compose environment。
   - cloudflared token 强制校验阻塞 compose config → 改为延迟校验。
4. **数据库迁移**：LiteLLM 首次启动自动建表（133 张），db healthy 后 litellm 启动。

## 验证结果（实测）

| 测试 | 结果 |
|---|---|
| compose 配置校验 | ✅ |
| db 健康检查 | ✅ healthy |
| litellm liveness | ✅ HTTP 200 |
| /v1/models 返回 qwen4 别名 | ✅ |
| 网关→Ollama 推理（非流式） | ✅ |
| 无 key / 错 key 拒绝（401） | ✅ |
| 虚拟 key 推理可用 | ✅ |
| 虚拟 key 管理接口拒绝（403） | ✅ |
| 撤销 key 后拒绝（401，缓存 TTL 60s 后生效） | ✅ |
| SSE 流式 + [DONE] | ✅ 64 chunks，首 token 1.02s |
| Tool Calling（tool_calls + 结果回传） | ✅ |
| 多轮上下文保留 | ✅ |
| litellm 容器崩溃自动恢复 | ✅ 60s 内 |
| db 健康 / Ollama 未受波及 / 错误配置报错 | ✅ |
| 备份 + sha256 + 临时库恢复验证 | ✅ 133 表可恢复 |
| systemd timer（健康 60s / 备份每日） | ✅ 运行中 |
| restart policy unless-stopped + docker 开机自启 | ✅ |

## 安全配置落地

- LiteLLM 仅绑 127.0.0.1:4000；PG 无宿主机端口；Ollama 11434 不暴露。
- .env 0600 + gitignore；备份 0600/0700；脚本输出脱敏。
- 固定版本镜像（无 latest）；日志轮转 20MB×5；no-new-privileges；非 privileged。
- 虚拟 key 限流：默认 rpm/tpm/max_parallel 可配；num_retries=0 防重复推理。
- SSE 保活已启用（sse_keepalive_ping_interval_seconds: 30）。

## 已知限制 / 待办

1. **公网接入未配置**：需用户 Cloudflare 账号 + 域名 + Named Tunnel Token（见 P3 引导）。
2. **Quick Tunnel 不可用**（429 配额），不影响正式方案。
3. **长上下文 + Cloudflare 524**：保活机制已就位，但需 Named Tunnel 后实测
   60–600s 静默 prefill 的真实表现（tests/test-timeout.sh 已备好）。
4. **openai Python SDK** 未安装（测试用 urllib 直连验证，SDK 兼容性待用户环境确认）。
5. 磁盘余量 6GB，建议关注（journal vacuum 需 root，未执行）。

## 使用入口

```bash
cd /data/taoming/model/a-project/local-llm-gateway
make status / health / test / key-create / backup / diagnose
```