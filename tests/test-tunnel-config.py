#!/usr/bin/env python3
"""test-tunnel-config.py — 静态回归：cloudflared 示例必须指向白名单代理。

背景（Issue #17）：config/cloudflared.example.yaml 曾把 ingress 的 service
写成 http://litellm:4000，绕过 llmgw-proxy 白名单代理，照做会把 /ui、/key/*
等管理路由随 hostname 暴露公网。本测试用解析（而非文本匹配）断言：

1. 示例 ingress 中每条业务规则（非 404 兜底）的 service 都指向
   http://llmgw-proxy:4002，绝不指向 litellm:4000 / localhost:4000 /
   ollama 11434 / postgres 5432；
2. 404 兜底规则保留在最后；
3. docs/architecture.md 的数据流不再声称 cloudflared → LiteLLM:4000。

不依赖运行中的服务，可进 CI（check.yml 的 Python compile/运行阶段）。
"""
import os
import re
import sys

try:
    import yaml
except ImportError:  # CI 环境若无 pyyaml，跳过而非失败
    print("SKIP: pyyaml not available")
    sys.exit(0)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXAMPLE = os.path.join(ROOT, "config", "cloudflared.example.yaml")
ARCH = os.path.join(ROOT, "docs", "architecture.md")

# 禁止在 Tunnel service 中出现的直连目标（绕过白名单 / 触红线端口）
FORBIDDEN = re.compile(r"(litellm\s*:\s*4000|localhost\s*:\s*4000|:\s*11434|:\s*5432)")
REQUIRED_SERVICE = "http://llmgw-proxy:4002"

fail = 0


def check(cond, desc):
    global fail
    if cond:
        print(f"PASS: {desc}")
    else:
        print(f"FAIL: {desc}")
        fail += 1


def main():
    with open(EXAMPLE, encoding="utf-8") as f:
        cfg = yaml.safe_load(f)

    ingress = (cfg or {}).get("ingress") or []
    check(isinstance(ingress, list) and len(ingress) >= 2,
          "ingress 至少含一条业务规则 + 一条兜底")

    # 1. 业务规则（非 http_status 兜底）必须指向白名单代理，且无直连
    business = [r for r in ingress if not str((r or {}).get("service", "")).startswith("http_status")]
    check(len(business) >= 1, "存在业务规则")
    for rule in business:
        svc = str((rule or {}).get("service", ""))
        check(svc == REQUIRED_SERVICE,
              f"业务规则 service 指向 {REQUIRED_SERVICE}（实际 {svc!r}）")
        check(not FORBIDDEN.search(svc),
              f"service 不含直连 LiteLLM/Ollama/PG 目标（{svc!r}）")

    # 2. 兜底规则保留在最后
    last = ingress[-1] if ingress else {}
    check(str(last.get("service", "")).startswith("http_status:404"),
          "最后一条为 http_status:404 兜底")

    # 3. architecture.md 数据流不得声称 cloudflared 直连 LiteLLM:4000
    with open(ARCH, encoding="utf-8") as f:
        arch = f.read()
    bad_flow = re.search(r"cloudflared[^\n]{0,40}?LiteLLM\s*:\s*4000", arch)
    check(bad_flow is None,
          "architecture.md 数据流未声称 cloudflared → LiteLLM:4000")
    check("llmgw-proxy" in arch,
          "architecture.md 提及白名单代理 llmgw-proxy")

    print(f"\ntunnel-config tests: fail={fail}")
    sys.exit(1 if fail else 0)


if __name__ == "__main__":
    main()
