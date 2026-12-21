# Cloudflare Tunnel 网络预检报告

时间: 2026-12-21 11:34:47 CST

```
== cloudflared 版本（官方镜像固定版）==
cloudflared version 2026.12.2 (built 2026-12-17-17:31 UTC)
== DNS 解析 argotunnel 区域端点 ==
2606:4700:a0::6 region1.v2.argotunnel.com
2606:4700:a0::10 region1.v2.argotunnel.com
== TCP 7844 (QUIC) 连通性 ==
198.41.192.7:7844 OK
198.41.200.13:7844 OK
== HTTPS 443 出网 ==
api.cloudflare.com:443 -> 301 (1.853831s)
== Quick Tunnel 尝试 ==
两次尝试均返回 429 (trycloudflare.com 无账号配额限制/限流)。
结论：Quick Tunnel 当前不可用，但不阻塞正式方案（Named Tunnel 需账号，属用户人工清单）。
```

## 补充验证（11:41）

- mock inference server（tests/mock-server.py）本地验证：
  - 错误场景透传：401→401、429→429、500→500 ✅
  - SSE 心跳输出（`: keepalive` 注释帧）✅
  - 长静默 prefill 模拟可用 ✅
- Quick Tunnel（trycloudflare.com 无账号模式）：3 次尝试均 429（配额/限流），
  当前不可用。**不阻塞正式方案**——正式接入使用 Named Tunnel（需用户 Cloudflare 账号）。
- LiteLLM SSE 保活实测（经独立测试网关 + mock 静默 12s 上游）：
  首 token 前收到 `: ping` 注释帧，证明保活在 prefill 静默期生效。详见 docs/sse-compat.md。

## QUIC / HTTP2 说明

cloudflared 2026.12.2 默认优先 QUIC(7844)，失败自动降级 HTTP/2(443)。
TCP 7844 到 argo 端点连通（见上），HTTPS 443 出网正常。实际协议选择将在
Named Tunnel 建立后由 cloudflared 日志确认（Registered tunnel connection ... protocol=...）。
