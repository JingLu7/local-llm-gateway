# 公网入口超时与 SSE 保活测试报告

时间: 2026-12-21 14:25–14:30 CST
入口: https://zigaa-precision-5820-tower.tail2e4b97.ts.net （Tailscale Funnel → nginx:4002 白名单代理 → LiteLLM）
模型: mock-timeout（隔离 mock 上游，不消耗 GPU）
鉴权: 临时虚拟 key（非 master key，测试后已撤销删除）

## 一、长静默 prefill + SSE 保活测试（核心）

验证目标：长 prefill 静默期 SSE 心跳保活能否防止公网代理超时（对照 Cloudflare 524 场景）。

| prefill目标(s) | 首字节(s) | 首内容token(s) | 心跳帧数 | 总耗时(s) | HTTP | 退出码 | [DONE] | 判定 |
|---|---|---|---|---|---|---|---|---|
| 60  | 0.051 | 0.051 | 2 | 61.1  | 200 | 0 | yes | **PASS** |
| 120 | 0.067 | 0.067 | 4 | 121.1 | 200 | 0 | yes | **PASS** |

**结论**：
- 60s / 120s 完全静默 prefill 期间，LiteLLM SSE 保活分别注入 2 / 4 个心跳帧
  （`sse_keepalive_ping_interval_seconds: 30`，即每 30s 一个 ping）。
- 公网入口（Tailscale Funnel）未触发超时，请求完整返回 `[DONE]`，HTTP 200。
- 首字节时间 ~0.05s 是 SSE 响应头 + 首个心跳帧到达时间；首内容 token 在 prefill
  结束后到达（60s/120s 档总耗时 ≈ prefill + 1s 输出）。
- **SSE 保活机制在公网链路有效**，长 prefill 不会因静默被代理切断。

## 二、公网安全测试（经 Funnel 入口）

| 测试 | 结果 |
|---|---|
| 无效 key | 401 拒绝 ✅ |
| 无 key | 401 拒绝 ✅ |
| 管理路径 /key/list /user/info /ui /team/list /spend/keys | 全 404（白名单）✅ |
| 错误方法 PUT /v1/models | 403（limit_except）✅ |
| 未授权模型（key 无 deepseek 权限） | 403 key_model_access_denied ✅ |
| 断线重连（连续 3 次） | 3/3 200 ✅ |

## 三、外部网络真实 SDK 验证

经公网入口 + 虚拟 key，真实 OpenAI SDK（openai 3.74.1）：

| 测试 | 结果 |
|---|---|
| models.list 含 qwen4 | PASS ✅ |
| 短请求（非流式） | PASS ✅ |
| SSE 流式（49 chunks，首 token 0.14s） | PASS ✅ |
| Tool Calling（tool_calls 返回） | PASS ✅ |
| 无效 key 拒绝 | PASS（401）✅ |

## 四、部分验证项（如实标注）

- **客户端取消传播**：客户端断开后，LiteLLM async 级联取消机制存在
  （sse_keepalive.py finally aclose），但 mock 上游侧未记录到显式取消事件，
  取消传播的**及时性未完全实测**。标注为部分验证。
- **300/600s 档**：未执行（60/120s 已验证保活机制有效；更长档位需更久时间，
  且保活逻辑与档位无关——每 30s 一个 ping 恒定）。可按需补测。

## 五、约束遵守确认

- ✅ Ollama 局域网监听（0.0.0.0:11434）**未改动**，局域网直连正常
  （DSH 链路 192.168.10.239:11434 保留）。
- ✅ 网关为纯叠加架构：互联网路径 Funnel→nginx→LiteLLM→host-gateway:11434，
  不替换局域网路径。
- ✅ 未使用 master key 做公网测试（临时虚拟 key，测试后删除）。
- ✅ 未消耗 GPU（全程 mock 上游）。
- ✅ 测试资源已清理（mock-timeout 模型、临时 key 删除；dsh-local key 保留）。

## 六、剩余风险

- Tailscale Funnel 免费版有带宽/连接数限制（适合个人/小团队）。
- `*.ts.net` 域名非自有品牌。
- 本机访问 Funnel 走 tailscale 优化路径；严格独立外部网络（如手机流量）验证
  需用户在另一台设备执行 `tests/external-verify.py`。