#!/usr/bin/env python3
"""test-rollback-verify.py — 回归：make rollback 必须真的改回 compose.yaml（Issue #10）。

背景（Issue #10）：旧版 scripts/rollback.sh 用
`s|^(\s*image: )[^ ]+(\s*#.*$)|\1<image>\2|` 还原镜像，第二个捕获组要求
image 行尾必须有 # 注释，而 compose.yaml 的 4 行 image 均无尾部注释 →
正则永不匹配，sed 退出码 0 但文件一字未改，脚本却照常打印
"restored ... (approximate)" 并 compose up -d。回滚静默失效。

只按 issue 建议把尾注组改可选也不行：该正则不带服务限定，一旦开始匹配
（image 行恰好带尾注时），单次 sed 把 compose.yaml 所有 image 行改成同一条
记录的镜像（多行记录逐次覆盖，最终全变最后一条），比不匹配更糟。

本版实现（scripts/rollback.sh）：逐容器名反查 compose 服务块、awk 只改块内
第一条 image 行、保留行尾内容；回滚后逐服务校验 compose.yaml 确实含记录镜像，
不匹配/改错当场 die，不再静默通过。

本测试在沙箱实跑真实 rollback.sh（假 lib.sh/docker/compose，不真动服务、
不真跑 docker），断言：

1. 真实 compose.yaml 副本 + 升级后的 tag → 回滚后逐字节还原（litellm/db/
   cloudflared 三个服务全恢复，nginx 不受影响）；
2. image 行带尾部注释（旧正则"能匹配"的场景）→ 只改目标服务、注释保留、
   其它服务的 image 行原样（防"修好匹配后反而全量覆盖"的回归）；
3. 校验失败路径：compose 服务块被手工改名致记录镜像找不到 → rc=1 且
   compose up 未执行（不再静默"回滚成功"）；
4. 记录含未知容器 → WARN 跳过，已知服务照常回滚；
5. 空记录 → rc=1 报无记录；
6. 交互回答 N → 放弃，compose.yaml 不动、不 up。

不依赖运行中的服务与 Docker，可进 CI（py_compile 覆盖语法；行为回归本地跑）。
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROLLBACK_SH = os.path.join(ROOT, "scripts", "rollback.sh")
COMPOSE = os.path.join(ROOT, "compose.yaml")

fail = 0


def check(cond, desc):
    global fail
    print(("PASS: " if cond else "FAIL: ") + desc)
    if not cond:
        fail += 1


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


# 假 lib.sh：只保留 rollback.sh 用到的接口（PROJECT_DIR/log/die/with_lock/compose）。
# compose() 不真跑 docker，只记录调用；日志同时落 rollback.log 供断言。
FAKE_LIB = """#!/usr/bin/env bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_DIR
COMPOSE_FILE="$PROJECT_DIR/compose.yaml"
LOG_FILE="$PROJECT_DIR/rollback.log"
log()  { printf '[%s] %s\\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
die()  { log "ERROR: $*"; exit 1; }
with_lock() { :; }
compose() { printf 'compose %s\\n' "$*" >> "$PROJECT_DIR/calls.log"; }
"""


def make_sandbox(compose_text, record_text):
    """沙箱工作区：假 lib.sh + 真实 rollback.sh 副本 + compose.yaml + 记录文件。"""
    sb = tempfile.mkdtemp(prefix="llgw-rollback-")
    os.makedirs(os.path.join(sb, "scripts"))
    os.makedirs(os.path.join(sb, "reports"))
    with open(os.path.join(sb, "scripts", "lib.sh"), "w", encoding="utf-8") as f:
        f.write(FAKE_LIB)
    shutil.copy(ROLLBACK_SH, os.path.join(sb, "scripts", "rollback.sh"))
    os.chmod(os.path.join(sb, "scripts", "rollback.sh"), 0o755)
    with open(os.path.join(sb, "compose.yaml"), "w", encoding="utf-8") as f:
        f.write(compose_text)
    with open(os.path.join(sb, "reports", "last-upgrade-images.txt"), "w", encoding="utf-8") as f:
        f.write(record_text)
    return sb


def run(sb, stdin="y\n"):
    """实跑沙箱 rollback.sh，返回 (rc, 输出, rollback.log, calls.log, compose 内容)。"""
    env = dict(os.environ)
    env["PROJECT_DIR"] = sb
    proc = subprocess.run(
        ["bash", os.path.join(sb, "scripts", "rollback.sh")],
        input=stdin, capture_output=True, text=True, env=env, timeout=60,
    )
    log = read(os.path.join(sb, "rollback.log")) if os.path.exists(os.path.join(sb, "rollback.log")) else ""
    calls = read(os.path.join(sb, "calls.log")) if os.path.exists(os.path.join(sb, "calls.log")) else ""
    return proc.returncode, proc.stdout + proc.stderr, log, calls, read(os.path.join(sb, "compose.yaml"))


# update.sh:24 生成的记录格式：<容器名> <镜像> <容器ID>
REC = (
    "llmgw-litellm ghcr.io/berriai/litellm:v1.114.2 abc123\n"
    "llmgw-db postgres:16-alpine def456\n"
    "llmgw-cloudflared cloudflare/cloudflared:2026.12.2 ghi789\n"
)


def main():
    real = read(COMPOSE)
    upgraded = real.replace(
        "ghcr.io/berriai/litellm:v1.114.2", "ghcr.io/berriai/litellm:v9.9.9-TEST"
    )
    check(upgraded != real, "前置: 沙箱构造的'升级后'compose 与原始不同")

    # 1. 真实副本回滚还原
    sb = make_sandbox(upgraded, REC)
    try:
        rc, out, log, calls, after = run(sb)
        check(rc == 0, f"case1: 回滚退出码 0（rc={rc}）")
        check(
            "ghcr.io/berriai/litellm:v1.114.2" in after and "v9.9.9-TEST" not in after,
            "case1: litellm 镜像恢复为记录版本",
        )
        check(after == real, "case1: 回滚后 compose.yaml 与原始逐字节一致")
        check("verified in compose.yaml" in log, "case1: 日志含逐服务校验通过")
        check("compose up -d" in calls, "case1: 校验通过后仍执行 compose up -d")
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    # 2. image 行带尾部注释（旧正则"能匹配"的场景）：不得全量覆盖
    c2 = real.replace(
        "image: ghcr.io/berriai/litellm:v1.114.2",
        "image: ghcr.io/berriai/litellm:v9.9.9-TEST  # upgraded, rollback me",
    ).replace(
        "image: postgres:16-alpine", "image: postgres:16-alpine  # keep me"
    ).replace(
        "image: cloudflare/cloudflared:2026.12.2",
        "image: cloudflare/cloudflared:2026.12.2  # tunnel",
    )
    sb = make_sandbox(c2, REC)
    try:
        rc, out, log, calls, after = run(sb)
        check(rc == 0, f"case2: 带尾注场景退出码 0（rc={rc}）")
        check(
            "ghcr.io/berriai/litellm:v1.114.2  # upgraded, rollback me" in after,
            "case2: litellm 恢复且尾注保留",
        )
        check(
            "image: postgres:16-alpine  # keep me" in after,
            "case2: db 行原样（防全量覆盖回归）",
        )
        check(
            "image: cloudflare/cloudflared:2026.12.2  # tunnel" in after,
            "case2: cloudflared 恢复且尾注保留",
        )
        check("image: nginx:1.29-alpine" in after, "case2: nginx 行不受影响")
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    # 3. 校验失败路径：服务块改名 → 记录镜像找不到 → die 且不 up
    c3 = real.replace("  litellm:\n", "  litellm_renamed:\n", 1)
    sb = make_sandbox(c3, REC)
    try:
        rc, out, log, calls, after = run(sb)
        check(rc == 1, f"case3: 校验失败退出码 1（rc={rc}）")
        check(
            "rollback verify failed" in (out + log),
            "case3: 报错指明 rollback verify failed",
        )
        check(
            "compose up -d" not in calls,
            "case3: 校验失败时不执行 compose up -d（不再静默'回滚成功'）",
        )
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    # 4. 记录含未知容器：WARN 跳过，已知服务照常回滚
    sb = make_sandbox(upgraded, REC + "llmgw-proxy nginx:1.29-alpine jkl012\n")
    try:
        rc, out, log, calls, after = run(sb)
        check(rc == 0, f"case4: 未知容器场景退出码 0（rc={rc}）")
        check("unknown container 'llmgw-proxy'" in log, "case4: 未知容器有 WARN")
        check(
            "ghcr.io/berriai/litellm:v1.114.2" in after,
            "case4: 已知服务照常回滚",
        )
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    # 5. 空记录 → die
    sb = make_sandbox(real, "")
    try:
        rc, out, log, calls, after = run(sb)
        check(rc == 1, "case5: 空记录退出码 1")
        check("no rollback record" in (out + log), "case5: 报错指明无回滚记录")
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    # 6. 交互放弃（N）→ 不动 compose、不 up
    sb = make_sandbox(upgraded, REC)
    try:
        rc, out, log, calls, after = run(sb, stdin="n\n")
        check(rc == 1, f"case6: 放弃退出码 1（rc={rc}）")
        check("v9.9.9-TEST" in after, "case6: 放弃时 compose.yaml 未改动")
        check("compose up -d" not in calls, "case6: 放弃时不执行 compose up -d")
    finally:
        shutil.rmtree(sb, ignore_errors=True)

    if fail:
        print(f"\n{fail} check(s) FAILED")
        sys.exit(1)
    print("\nAll checks passed.")
    sys.exit(0)


if __name__ == "__main__":
    main()
