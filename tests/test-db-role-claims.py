#!/usr/bin/env python3
"""test-db-role-claims.py — 静态回归：脚本声明必须与 PostgreSQL 角色事实一致。

背景（Issue #16）：scripts/db-init/00-roles.sh 曾声称 POSTGRES_USER
（litellm_app）是「非超级用户应用账号」，而 postgres:16-alpine 的
POSTGRES_USER 按设计就是超级用户（rolsuper=t）。安全声明与事实不符会
误导运维与后续改动（以为不需要关注库内权限爆炸半径）。

本测试断言：

1. 仓库脚本与核心文档不得出现「非超级用户 / non-superuser /
   superuser=false」之类与事实不符的角色权限声明；
2. compose.yaml 的 POSTGRES_USER 值为 litellm_app；
3. scripts/db-init/00-roles.sh 明确陈述角色权限事实（超级用户）。

不依赖运行中的服务，可进 CI（check.yml 静态检查阶段）。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 与事实不符的角色权限声明（任何出现都是回归）
FALSE_CLAIM = re.compile(
    r"(非超级用户|不是超级用户|并非超级用户|non-?superuser|superuser\s*=\s*false)",
    re.IGNORECASE,
)

SCAN_FILES = []
for base in ("scripts", "scripts/db-init", "docs"):
    d = os.path.join(ROOT, base)
    if os.path.isdir(d):
        for name in sorted(os.listdir(d)):
            if name.endswith((".sh", ".md", ".yaml", ".yml")):
                SCAN_FILES.append(os.path.join(base, name))
# 根目录的显式文件也纳入：.env.example 等模板/点文件不在上面三个目录里，
# 但同样承载角色权限声明（issue #16 审查发现 .env.example 曾漏网）。
SCAN_FILES += ["compose.yaml", "README.md", ".env.example", "Makefile"]

fail = 0


def check(cond, desc):
    global fail
    if cond:
        print(f"PASS: {desc}")
    else:
        print(f"FAIL: {desc}")
        fail += 1


def main():
    # 1. 不得出现与事实不符的角色权限声明
    for rel in SCAN_FILES:
        full = os.path.join(ROOT, rel)
        if not os.path.isfile(full):
            continue
        with open(full, encoding="utf-8") as f:
            for lineno, line in enumerate(f, 1):
                if FALSE_CLAIM.search(line):
                    check(False, f"{rel}:{lineno} 不得出现非超级用户类错误声明: {line.strip()[:80]}")

    # 2. compose.yaml 与 00-roles.sh 的角色名一致性
    compose_user = None
    with open(os.path.join(ROOT, "compose.yaml"), encoding="utf-8") as f:
        for line in f:
            m = re.match(r"\s*POSTGRES_USER:\s*(\S+)", line)
            if m:
                compose_user = m.group(1)
    check(compose_user == "litellm_app",
          f"compose.yaml POSTGRES_USER 为 litellm_app（实际 {compose_user!r}）")

    init_path = os.path.join(ROOT, "scripts/db-init/00-roles.sh")
    with open(init_path, encoding="utf-8") as f:
        init = f.read()
    check("litellm_app" in init, "00-roles.sh 注释陈述的角色名与 compose 一致")
    # 3. 事实陈述必须在场：明确说 POSTGRES_USER 按设计是超级用户
    check(re.search(r"超级用户|superuser", init, re.IGNORECASE) is not None,
          "00-roles.sh 陈述了角色权限事实（超级用户）")

    print(f"\ndb-role-claims tests: fail={fail}")
    sys.exit(1 if fail else 0)


if __name__ == "__main__":
    main()
