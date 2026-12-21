# P0 环境检查报告 — local-llm-gateway

检查时间：2026-12-21 10:36–10:55 (Asia/Shanghai)
检查人：DSH lead agent
项目路径：`/data/taoming/local-llm-gateway`（原建议 `/opt`，因权限与磁盘原因改址，见"阻塞项"）

## 1. 操作系统与硬件

| 项目 | 实测结果 |
|---|---|
| OS | Ubuntu 22.04.5 LTS (Jammy), x86_64 |
| CPU | Xeon W-2223（8 核） |
| 内存 | 15 GiB 总 / 约 2.7 GiB 可用（另有 30 GiB swap，已用 11 GiB） |
| GPU | NVIDIA RTX 4090 D，49140 MiB 显存，已用 27923 MiB，利用率 0%，42°C |
| 磁盘 | **根分区 204G 已用 192G，仅剩 1.1G（100%）** ⚠️ 阻塞项 |

## 2. Docker

| 项目 | 实测结果 |
|---|---|
| Docker Engine | 28.1.1，daemon active |
| Docker Compose | v2.35.1（V2 插件） |
| 用户权限 | zigaa 在 docker 组，可免 sudo 操作 docker ✅ |
| Docker Root Dir | /var/lib/docker（与根分区同一文件系统） |
| 磁盘占用 | 镜像 27.07GB（可回收 20.73GB）+ 构建缓存 6.16GB + 容器 302MB |
| 现有容器 | aihot-worker/api/web、reader-miniflux/postgres、aihot-db、aihot-test-db、open-webui（共 8 个运行中，不可干扰） |
| daemon 代理 | 无（dockerd 未配置代理） |

## 3. Ollama（基线，不做任何修改）

| 项目 | 实测结果 |
|---|---|
| 版本 | 0.40.21，systemd 服务 active |
| 监听 | `0.0.0.0:11434`（OLLAMA_HOST，容器可通过 host-gateway 访问）✅ |
| 模型 | qwen4-35b-a3b:latest（35GB，当前加载，显存 27.9GB）等 7 个 |
| override.conf | NUM_PARALLEL=1、KEEP_ALIVE=-1、CONTEXT_LENGTH=524288、FLASH_ATTENTION=1、KV_CACHE_TYPE=q4_0、User=zigaa |
| 模型目录 | /home/zigaa/.ollama/models，实测 **108G**（ollama list 显示的是量化后大小） |
| 直连验证 | `curl 127.0.0.1:11434/api/version` 与 `192.168.10.239:11434` 均返回 0.40.21 ✅ |

## 4. DSH 现有调用链路（必须保持不破坏）

- `~/.dsh/profiles/web/cordis.patch.yml`：baseURL = `http://192.168.10.239:11434/v1`（局域网直连 Ollama）。
- 结论：DSH 走局域网 IP 直连 11434，**不经过未来网关**。网关部署只要不占用 11434、不重启 Ollama，就不会影响该链路。
- 另有用户级服务 `ollama-proxy.service`（127.0.0.1:11435 → 11434），同样不受影响。
- 端口 4000（LiteLLM 默认）实测空闲 ✅；5432 已被容器端口映射占用（见下）。

## 5. 端口冲突

| 端口 | 状态 |
|---|---|
| 4000 | 空闲 ✅（LiteLLM 使用） |
| 11434 | Ollama 占用（预期，保留） |
| 5432 | **已被占用**：某 postgres 容器映射到 127.0.0.1:5432（reader-postgres 或 aihot-db）。→ 本项目 PostgreSQL **不发布宿主机端口**，仅走 Docker 内部网络，天然避开冲突 ✅ |

## 6. 网络与外部连通性

| 项目 | 结果 |
|---|---|
| 代理 | 默认代理 `http://192.168.150.42:7897`（~/.bashrc，非交互 shell 需手动 source） |
| DNS | github.com / api.cloudflare.com 解析正常 |
| Docker Hub 直连 | ❌ 不可达（daemon 无代理）；镜像加速 `docker.1ms.run` 可达（现有镜像即来自该源） |
| Cloudflare API | ✅ 可达（301 正常响应） |
| GitHub API | ✅ 经代理可达 |
| cloudflared 二进制 | 未安装（系统级）；计划用官方 Docker 镜像 |

## 7. 上游版本（2026-12-21 实测）

| 组件 | 最新稳定版 | 备注 |
|---|---|---|
| LiteLLM | v1.114.2（2026-12-19 发布） | 本地已克隆 master（1.116.0-dev） |
| cloudflared | 2026.12.2（2026-12-17 发布） | 本地已克隆 |
| PostgreSQL | 计划用 16-alpine 固定版本 | 宿主机 5432 上的旧 postgres 不动 |

## 8. 防火墙

- ufw / iptables 命令均不存在，未见活动防火墙规则。
- 结论：宿主机无主机防火墙。安全边界依赖：LiteLLM 只绑 127.0.0.1、PG 不发布端口、Tunnel 仅暴露推理路由。修改防火墙不属于本任务（也避免影响现有服务）。

## 9. 已有 Cloudflare 资产

- `~/.cloudflared`、`/etc/cloudflared` 均不存在；未发现已有 Tunnel 配置。
- 公网接入阶段（P3）需要用户提供：Cloudflare 账号 + 域名 + Named Tunnel Token。

## 10. 阻塞项与决策请求（需用户确认）

1. **根分区 100% 满（剩 1.1G）**：
   - Docker 拉取 litellm 镜像（约 1–2GB）+ postgres 镜像（约 80MB–500MB）+ 数据库数据 + 日志，1.1G 不够，且磁盘满会导致 Ollama/DSH/数据库写入故障，风险高。
   - 可回收空间（需授权）：`docker image prune`（悬空镜像 ~5GB）、`docker builder prune`（构建缓存 6.16GB）、journal 日志 4.1GB 可压缩至 ≤500MB（`journalctl --vacuum-size=500M`）。合计可释放 **约 10–11GB**，全部为安全清理，不触碰模型与运行中容器。
2. **项目路径**：`/opt` 无写权限（root 所有，sudo 需密码）。建议改用 `/data/taoming/local-llm-gateway`（已创建，/data 可写）。如需 /opt 请提供 sudo 方案。
3. **systemd 服务层级**：zigaa 用户级 systemd 可用且 Linger=yes（现有 dsh-web、agent-autoloop 等均为用户级服务）。健康检查/备份 timer 计划装到用户级，无需 root。
4. **Cloudflare 人工清单**（P3 前需你准备，不阻塞本地部署）：Cloudflare 账号、域名、Named Tunnel Token、API 子域名。

## 11. 结论

- 本地网关部署（P1/P2/P5）技术条件齐备：Docker ✅、端口 ✅、Ollama 可达 ✅、不影响 DSH 链路 ✅。
- **磁盘空间为硬阻塞**，需先完成清理（等你授权）。
- 公网接入（P3/P4 公网部分）等待 Cloudflare 人工输入。