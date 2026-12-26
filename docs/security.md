# 安全说明 — local-llm-gateway

## 密钥分层

| 密钥 | 持有者 | 暴露面 | 存储 |
|---|---|---|---|
| LITELLM_MASTER_KEY | 管理员（本机） | 仅 127.0.0.1 管理调用 | .env (0600)，不分发 |
| 虚拟 API Key (sk-...) | 各客户端/Agent | 可经公网 Tunnel 调用推理 | 签发时终端显示一次；LiteLLM 库内只存 hash |
| POSTGRES_APP_PASSWORD | 服务内部 | 仅 Docker 内部网络 | .env (0600) |
| CLOUDFLARE_TUNNEL_TOKEN | 服务内部 | outbound 连接凭证 | .env (0600)，禁止粘贴到聊天/Git |
| LITELLM_SALT_KEY | 服务内部 | 库内凭证加密 | .env (0600)，不可变更 |

## 规则落地情况

1. **Master Key 不分发**：普通客户端（DSH 等）使用虚拟 Key；
   管理操作只在本机经 `make key-*`（走 127.0.0.1）。
2. **不落盘泄露**：create-key.sh 只输出到终端；审计文件只记元数据；
   所有脚本输出经 redact 过滤；.env 在 .gitignore；备份权限 0600/0700。
3. **不暴露 Ollama/PG**：11434 与 5432 无公网路径；Tunnel 只指向
   llmgw-proxy 白名单代理（:4002），不直连 LiteLLM/Ollama/PG。
4. **管理接口不上公网**：Tunnel 的 service 只指向白名单代理；路径/方法
   白名单由 llmgw-proxy（nginx）统一实施，只放行推理 API，/ui、/key/*、
   /user/* 等管理路由一律 404/405（见 config/llmgw-proxy.nginx.conf）。
5. **容器加固**：非 privileged、不挂 Docker Socket、no-new-privileges、
   固定版本镜像、日志轮转 20MB×5。
6. **限流保护算力**：虚拟 Key 默认 rpm=60 / tpm=200000 / max_parallel=1；
   Ollama NUM_PARALLEL=1 天然串行；num_retries=0 防重复推理。
7. **无用户注册**：allow 注册关闭，Key 只能管理员签发。

## 待用户注意

- Tunnel Token 由用户在 Cloudflare 控制台生成后**手工**写入 .env，
  不要通过聊天工具转发。
- 若将来开放公网写操作或多人使用，建议增加 Cloudflare Access/WAF 规则
  （当前规模不需要）。
- 备份含敏感配置，异地保存需加密（如 age/gpg）。

## 审计

- Key 签发/撤销元数据：reports/key-audit.txt（不含密钥明文）
- 恢复动作：logs/health-recovery.log
- 健康检查历史：journalctl --user -u gateway-health.service