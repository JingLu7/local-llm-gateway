#!/usr/bin/env python3
"""test-update-check-proxy.py — 静态回归：版本检查脚本不得内置硬编码代理。

背景（Issue #15）：scripts/update-check.sh 曾硬编码
`export http_proxy="${http_proxy:-http://<内网IP>:<port>}"`：

1. 该代理从本机不可达（curl exit 28 超时），环境没设 proxy 变量时强制走死
   代理，两个版本号都输出 "?"——升级检查静默失效（看起来像"没有新版本"）；
2. 私有 LAN 代理地址写入公开 GitHub 仓库，属信息泄漏。

本测试断言：

1. 仓库脚本不得给 proxy 类环境变量设「带 URL 的默认值」
   （`xxx_proxy="${xxx_proxy:-http://...}"` 形态），防硬编码代理回归；
2. scripts/update-check.sh 必须成对处理 http_proxy 与 https_proxy
   （curl 对 https 目标只认 https_proxy，只设一个等于没设）；
3. scripts/update-check.sh 检查失败时必须输出 WARN（"?" 不再静默），
   且提示 .env 的 UPSTREAM_PROXY 配置入口；
4. scripts/update-check.sh 从 .env 取 UPSTREAM_PROXY 用 sed 提取单键，
   不得 source 整个 .env（避免把 master key 等敏感键导入子进程环境）；
5. .env.example 记录 UPSTREAM_PROXY 配置项。

不依赖运行中的服务与网络，可进 CI（check.yml 静态检查阶段）。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# proxy 类变量被赋予「带协议头的默认值」= 硬编码代理（任何形态都算回归）
PROXY_DEFAULT_URL = re.compile(
    r"(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|all_proxy)"
    r"\s*=\s*[\"']?\$\{[^}]*:-[^}]*://",
    re.IGNORECASE,
)

SCRIPTS_DIR = os.path.join(ROOT, "scripts")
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
    # 1. 全仓脚本不得给 proxy 变量设带 URL 的默认值
    for name in sorted(os.listdir(SCRIPTS_DIR)):
        if not name.endswith(".sh"):
            continue
        rel = f"scripts/{name}"
        text = read(os.path.join(SCRIPTS_DIR, name))
        for lineno, line in enumerate(text.splitlines(), 1):
            if PROXY_DEFAULT_URL.search(line):
                check(False, f"{rel}:{lineno} 不得给 proxy 变量设硬编码 URL 默认值: {line.strip()[:80]}")
    check(True, "scripts/*.sh 无硬编码代理 URL 默认值")

    uc_path = os.path.join(SCRIPTS_DIR, "update-check.sh")
    uc = read(uc_path)

    # 2. http_proxy 与 https_proxy 必须成对 export（https 目标只认 https_proxy）
    check(re.search(r"export\s+http_proxy=", uc) is not None,
          "update-check.sh 设置了 http_proxy")
    check(re.search(r"export\s+https_proxy=", uc) is not None,
          "update-check.sh 设置了 https_proxy（与 http_proxy 成对）")

    # 3. 失败必须出声：WARN + UPSTREAM_PROXY 提示，"?" 不再静默
    check("WARN" in uc and "UPSTREAM_PROXY" in uc,
          "update-check.sh 检查失败时输出 WARN 并提示 UPSTREAM_PROXY 配置入口")

    # 4. 不得 source 整个 .env（防敏感键导入子进程环境），用 sed 提取单键
    check(re.search(r'source\s+"?\$ENV_FILE"?', uc) is None
          and re.search(r'source\s+"?\$PROJECT_DIR/\.env"?', uc) is None,
          "update-check.sh 不 source 整个 .env")
    check("UPSTREAM_PROXY" in uc and re.search(r"sed\s+-n", uc) is not None,
          "update-check.sh 用 sed 从 .env 提取 UPSTREAM_PROXY 单键")

    # 5. .env.example 记录配置项
    ex = read(os.path.join(ROOT, ".env.example"))
    check(re.search(r"^UPSTREAM_PROXY=", ex, re.MULTILINE) is not None,
          ".env.example 包含 UPSTREAM_PROXY 配置项")

    print(f"\nupdate-check-proxy tests: fail={fail}")
    sys.exit(1 if fail else 0)


if __name__ == "__main__":
    main()
