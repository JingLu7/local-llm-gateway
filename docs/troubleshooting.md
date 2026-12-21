# 故障排查 — local-llm-gateway

## 快速入口

```bash
make diagnose     # 一键诊断（只读）
make status       # 状态总览
make logs         # 实时日志
```

## 症状索引

### 1. 公网请求 524（Cloudflare timeout）
- 原因：长 prefill 阶段无数据返回，超过 Cloudflare ~100s 边缘超时。
- 确认：`docker logs llmgw-cloudflared` 看 upstream 超时；Ollama 侧
  `journalctl -u ollama` 确认在正常 prefill 而非卡死。
- 缓解：客户端改用流式（首 token 后持续有 SSE 事件）；缩短 prompt；
  无法根治时评估 FRP + 中转服务器方案（docs/architecture.md §5）。
- **不要**通过加大 LiteLLM timeout 解决——超时在 Cloudflare 边缘。

### 2. 401 Unauthorized
- 虚拟 Key 错误/过期/被撤销：`make key-list` 核对状态。
- 用了 master key 调公网：master key 不应出现在客户端配置。

### 3. 429 Too Many Requests
- 虚拟 Key 限流生效（rpm/tpm/并发）。这是保护 Ollama 的预期行为。
- 确需提升：`make key-create` 重签更高额度的 Key（管理员决策）。

### 4. litellm 容器起不来
```bash
docker logs llmgw-litellm --tail 50
make diagnose
```
- 常见：config/litellm.yaml 语法错误（compose config -q 可预检）；
  数据库未就绪（depends_on healthy 应已处理）；镜像 tag 错误。

### 5. db 容器 unhealthy
```bash
docker logs llmgw-db --tail 30
df -h /        # 磁盘满会导致 PG 拒绝写入
```
- 磁盘 <2GB 时先清理（docker builder prune / journal vacuum）。

### 6. Ollama 无响应（网关侧表现为超时）
**不要急着重启 Ollama**（KV Cache 丢失 = 所有 Agent 会话重算）。
```bash
make diagnose
ollama ps              # 看模型加载状态
journalctl -u ollama -n 50 --no-pager
nvidia-smi             # GPU 是否被占满 / OOM
```
区分：正常长 prefill（等待）/ 队列积压（NUM_PARALLEL=1 串行）/
进程退出（ systemctl status ollama ）/ CUDA OOM（需人工处理）。
确认服务异常且接受 KV Cache 丢失后，才人工 `sudo systemctl restart ollama`。

### 7. cloudflared 连不上
```bash
docker logs llmgw-cloudflared --tail 30
```
- token 错误/过期：重新从控制台复制，更新 .env 后 `make configure-tunnel`。
- 出网被代理干扰：cloudflared 容器不需要 HTTP 代理（outbound 443 直连）。

### 8. 健康检查频繁告警
```bash
cat .health/failures .health/last_recovery
journalctl --user -u gateway-health.service -n 30
```
- 冷却窗口内第 4 次失败会停止自动恢复（exit 2），需人工介入。

## 数据恢复

```bash
make verify-backup                     # 先验证最近备份可恢复
make restore FILE=backups/xxx.tar.gz   # verify-only
scripts/restore.sh backups/xxx.tar.gz --force   # 确认后覆盖生产
```

## 回滚

```bash
make rollback    # 恢复到上次升级前记录的镜像
```
注意：若升级伴随不可逆 DB 迁移，回滚需配合备份恢复。