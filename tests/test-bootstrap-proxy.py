#!/usr/bin/env python3
"""test-bootstrap-proxy.py — 静态回归：bootstrap 启动集合必须包含 llmgw-proxy。

背景（Issue #14）：scripts/bootstrap.sh 第 5 步只 `compose up -d db litellm`，
第 6 步健康判定却要求 `curl http://127.0.0.1:4002/healthz`（llmgw-proxy 的
/healthz）通过。proxy 从未被启动 → 循环 24×5s 空转 → WARN + exit 1。
README 快速 start 的第一条命令 `make bootstrap` 在干净机器上永远失败
（尽管 db/litellm 实际健康），"一键初始化（幂等）"名不副实。

本测试断言：

1. bootstrap.sh 的启动命令同时包含 db、litellm、llmgw-proxy 三个服务
   （启动集合与判定集合一致）；
2. bootstrap.sh 健康等待循环检查 llmgw-proxy 容器健康状态
   （docker inspect llmgw-proxy），且探测 /healthz；
3. 启动命令不再出现「只启动 db+litellm」的旧形态（防回归）；
4. 健康判定探测的端口与 .env 默认 PROXY_PORT（4002）一致；
5. docs/deployment.md 的 bootstrap 描述包含 llmgw-proxy（文档与实现一致）。

不依赖运行中的服务与 Docker，可进 CI（check.yml 静态检查阶段）。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.path.join(ROOT, "scripts")

fail = 0


def check(cond, desc):
    global fail
    if cond:
        print(f"PASS: {desc}")
    else:
        print(f"FAIL: {desc}")
        fail += 1


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def main():
    bs = read(os.path.join(SCRIPTS, "bootstrap.sh"))

    # 1. 启动命令包含三个服务（Issue #14 根因：只 up db litellm）
    m = re.search(r"compose up -d ([^\n]+)", bs)
    check(m is not None, "bootstrap.sh 含 compose up 启动命令")
    if m:
        svc = m.group(1).strip()
        check("db" in svc and "litellm" in svc and "llmgw-proxy" in svc,
              f"启动命令同时包含 db/litellm/llmgw-proxy（实际: {svc}）")
        check(svc != "db litellm",
              "启动命令不再是「只启动 db litellm」的旧形态")

    # 2. 健康等待检查 proxy 容器状态 + /healthz
    check("llmgw-proxy" in bs and "State.Health.Status" in bs,
          "bootstrap.sh 健康等待含 llmgw-proxy 容器状态检查")
    check("px_state" in bs, "bootstrap.sh 用独立变量跟踪 proxy 健康状态")
    check("/healthz" in bs, "bootstrap.sh 健康判定探测 /healthz")

    # 3. 探测端口与 .env 默认 PROXY_PORT 一致（4002）
    env_ex = read(os.path.join(ROOT, ".env.example"))
    m2 = re.search(r"^PROXY_PORT=(\d+)", env_ex, re.M)
    check(m2 is not None, ".env.example 定义 PROXY_PORT")
    if m2:
        port = m2.group(1)
        check(f"PROXY_PORT:-{port}" in bs,
              f"bootstrap.sh 探测端口与 PROXY_PORT 默认值一致（{port}）")

    # 4. 文档与实现一致
    dep = read(os.path.join(ROOT, "docs", "deployment.md"))
    check("llmgw-proxy" in dep, "docs/deployment.md bootstrap 描述含 llmgw-proxy")

    if fail:
        print(f"\nFAIL: {fail} 项未过")
        sys.exit(1)
    print("\nall pass")
    sys.exit(0)


if __name__ == "__main__":
    main()
