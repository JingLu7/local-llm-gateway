#!/usr/bin/env python3
"""test-update-smoke.py — 回归：升级冒烟测试必须探测真实可达入口（Issue #11）。

背景（Issue #11）：litellm 容器只 `expose: 4000`（compose.yaml），不发布
宿主机端口；旧版 scripts/update.sh 冒烟测试探测宿主机
`http://127.0.0.1:4000/health/liveness` 必然连接被拒——即使升级完全成功，
`make update` 也打印 "SMOKE TEST FAILED. Rollback with: make rollback" 并
退出 1，把操作者引向（本身有缺陷的，见 #10）无效回滚。

同时旧版 `compose pull "${@/=*/}"` 只处理第一个位置参数（= 后内容未全部
剥除），多镜像升级时 $2 起仍带 `=` 导致拉取失败。

本测试断言（全部不依赖运行中的服务，可进 CI）：

1. 静态防回归：update.sh 不得再出现宿主机 4000 直连探测
   （`127.0.0.1:${LITELLM_PORT:-4000}` 形态），也不得出现旧的位置替换
   `"${@/=*/}"`；
2. 冒烟入口：update.sh 必须探测白名单代理 /healthz
   （`http://127.0.0.1:${PROXY_PORT:-4002}/healthz`，与 healthcheck.sh
   同一探针），并同时检查 llmgw-litellm 容器健康状态；
3. compose 事实不变：litellm 服务保持只 expose 4000、不发布宿主机端口
   （若未来改为发布端口，本测试的入口假设需重新评估——这里锁住现状）；
4. 行为级（沙箱实跑 update.sh，假 docker/backup/curl，不真升级）：
   a) 无效参数（缺 = 分隔符）→ 退出码 1，且在触碰 compose.yaml 之前
      就 die（预校验在备份/改配置之前）；
   b) 多镜像参数 → 传给 compose pull 的每个引用都不带 =（旧写法漏剥）；
   c) 冒烟探测全部就绪 → 退出码 0、日志出现 smoke test OK；
   d) 冒烟探测始终失败 → 退出码 1、日志出现 SMOKE TEST FAILED。

不依赖运行中的服务与 Docker，可进 CI（check.yml）。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UPDATE_SH = os.path.join(ROOT, "scripts", "update.sh")
COMPOSE = os.path.join(ROOT, "compose.yaml")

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


# ---------------------------------------------------------------- 静态断言

def static_checks():
    src = read(UPDATE_SH)

    # 1. 不得再探测宿主机 4000（旧冒烟入口）
    check(
        not re.search(r"127\.0\.0\.1:\$\{LITELLM_PORT:-4000\}", src),
        "update.sh 不再直连宿主机 4000 探测（旧冒烟入口，#11 根因）",
    )
    # 严格版：可执行代码行（非注释）不得出现 liveness 探测
    code_lines = [
        ln for ln in src.splitlines()
        if ln.strip() and not ln.strip().startswith("#")
    ]
    check(
        not any("/health/liveness" in ln for ln in code_lines),
        "update.sh 可执行代码中无 /health/liveness 探测（只允许注释提及）",
    )

    # 旧的位置替换写法不得回归（只看可执行代码行，注释中允许提及）
    check(
        not any('"${@/=*/}"' in ln for ln in code_lines),
        "update.sh 可执行代码中不再使用 \"${@/=*/}\" 位置替换（多镜像漏剥，#11）",
    )

    # 2. 必须走代理 /healthz + litellm 容器健康双检
    check(
        re.search(r"PROXY_PORT:-4002\}/healthz", src) is not None,
        "update.sh 冒烟探测白名单代理 /healthz（PROXY_PORT:-4002）",
    )
    check(
        "docker inspect" in src and "llmgw-litellm" in src and "healthy" in src,
        "update.sh 冒烟同时检查 llmgw-litellm 容器健康状态",
    )

    # 3. compose 事实锁：litellm 只 expose、不发布宿主机端口
    compose_src = read(COMPOSE)
    m = re.search(r"  litellm:\n(.*?)\n  [a-z]", compose_src, re.DOTALL)
    check(m is not None, "compose.yaml 能定位 litellm 服务块")
    if m:
        block = m.group(1)
        check(
            not re.search(r"^\s*ports:", block, re.MULTILINE),
            "compose.yaml litellm 服务无 ports:（不发布宿主机端口）",
        )
        check(
            re.search(r"expose:\s*\n\s*-\s*\"4000\"", block) is not None,
            "compose.yaml litellm 服务 expose 4000（仅容器网络内）",
        )


# ---------------------------------------------------------------- 行为断言

def make_sandbox():
    """构造沙箱工作区：假 scripts（lib.sh 同款接口）、假 docker/backup/curl。

    返回 (sandbox_dir, env_extra, helper_path) —— helper 记录被调用的命令。
    """
    sandbox = tempfile.mkdtemp(prefix="llgw-update-smoke-")
    os.makedirs(os.path.join(sandbox, "scripts"))
    os.makedirs(os.path.join(sandbox, "reports"))
    shutil.copy(COMPOSE, os.path.join(sandbox, "compose.yaml"))

    # 假 lib.sh：只保留 update.sh 用到的接口（PROJECT_DIR/log/die/with_lock/compose）
    with open(os.path.join(sandbox, "scripts", "lib.sh"), "w", encoding="utf-8") as f:
        f.write(
            """#!/usr/bin/env bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_DIR
COMPOSE_FILE="$PROJECT_DIR/compose.yaml"
log()  { printf '[%s] %s\\n' "$(date '+%F %T')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
with_lock() { :; }
compose() {
  printf 'compose %s\\n' "$*" >> "$PROJECT_DIR/calls.log"
  return 0
}
"""
        )

    # 假 backup.sh：只记录调用
    with open(os.path.join(sandbox, "scripts", "backup.sh"), "w", encoding="utf-8") as f:
        f.write(
            """#!/usr/bin/env bash
echo "backup called" >> "$PROJECT_DIR/calls.log"
exit 0
"""
        )

    # 更新后的 update.sh 放进沙箱
    shutil.copy(UPDATE_SH, os.path.join(sandbox, "scripts", "update.sh"))
    os.chmod(os.path.join(sandbox, "scripts", "update.sh"), 0o755)
    os.chmod(os.path.join(sandbox, "scripts", "backup.sh"), 0o755)

    return sandbox


FAKE_DOCKER = """#!/usr/bin/env bash
# 假 docker：记录调用；inspect 返回 SMOKE_HEALTH 指定的健康状态
echo "docker $*" >> "${PROJECT_DIR:-/tmp}/calls.log"
case "$1" in
  ps) echo "llmgw-litellm ghcr.io/berriai/litellm:v1.114.2 abc123" ;;
  inspect) echo "${SMOKE_HEALTH:-healthy}" ;;
  *) exit 0 ;;
esac
"""

FAKE_CURL_OK = """#!/usr/bin/env bash
echo "curl $*" >> "${PROJECT_DIR:-/tmp}/calls.log"
exit 0
"""

FAKE_CURL_FAIL = """#!/usr/bin/env bash
echo "curl $*" >> "${PROJECT_DIR:-/tmp}/calls.log"
exit 7
"""

# 假 sleep：立即返回（否则失败路径要真等 8x15s，CI 不可接受）
FAKE_SLEEP = """#!/usr/bin/env bash
exit 0
"""


def run_update(sandbox, extra_env=None, curl_ok=True, stdin="y\n", args=None):
    """在沙箱里实跑 update.sh，返回 (rc, stdout+stderr, calls_log)。"""
    bin_dir = os.path.join(sandbox, "fakebin")
    os.makedirs(bin_dir, exist_ok=True)
    for name, body in (
        ("docker", FAKE_DOCKER),
        ("curl", FAKE_CURL_OK if curl_ok else FAKE_CURL_FAIL),
        ("sleep", FAKE_SLEEP),
    ):
        p = os.path.join(bin_dir, name)
        with open(p, "w", encoding="utf-8") as f:
            f.write(body)
        os.chmod(p, 0o755)

    env = dict(os.environ)
    env["PATH"] = bin_dir + os.pathsep + env["PATH"]
    env["PROJECT_DIR"] = sandbox
    # 沙箱 update.sh 通过 BASH_SOURCE 定位 lib.sh，PROJECT_DIR 会被覆盖为沙箱；
    # 假 docker/curl 依赖 PROJECT_DIR 记录调用，上面已设。
    if extra_env:
        env.update(extra_env)

    calls = os.path.join(sandbox, "calls.log")
    if os.path.exists(calls):
        os.remove(calls)

    proc = subprocess.run(
        ["bash", os.path.join(sandbox, "scripts", "update.sh")] + (args or []),
        input=stdin,
        capture_output=True,
        text=True,
        env=env,
        timeout=300,
    )
    log = ""
    if os.path.exists(calls):
        log = read(calls)
    return proc.returncode, proc.stdout + proc.stderr, log


def behavior_checks():
    sandbox = make_sandbox()
    try:
        # a) 无效参数：缺 = 分隔符 → rc=1 且未触碰 compose/backup
        rc, out, calls = run_update(
            sandbox, args=["postgres:16-alpine"], stdin="y\n"
        )
        check(rc == 1, "行为a: 无效参数（无 = 分隔符）退出码 1")
        check(
            "invalid spec" in out,
            "行为a: 报错指明 invalid spec（<image>=<tag> 格式）",
        )
        check(
            "backup called" not in calls and "compose" not in calls,
            "行为a: 无效参数在备份/改配置前就中止（calls.log 无 backup/compose）",
        )
        compose_after = read(os.path.join(sandbox, "compose.yaml"))
        check(
            compose_after == read(COMPOSE),
            "行为a: 无效参数未改动 compose.yaml",
        )

        # b) 多镜像参数：compose pull 收到的每个引用都不带 =
        rc, out, calls = run_update(
            sandbox,
            args=["ghcr.io/berriai/litellm=main-v1.115.0", "postgres=16-alpine"],
            stdin="y\n",
        )
        pull_lines = [ln for ln in calls.splitlines() if ln.startswith("compose pull")]
        check(len(pull_lines) >= 1, "行为b: compose pull 被调用")
        if pull_lines:
            first_pull = pull_lines[0]
            check(
                "=" not in first_pull.split("pull", 1)[1],
                "行为b: pull 参数已全部剥掉 =tag（多镜像逐个处理）",
            )
            check(
                "ghcr.io/berriai/litellm" in first_pull
                and "postgres" in first_pull,
                "行为b: 两个镜像引用都传给 pull",
            )
        # compose.yaml 被正确改成两个新 tag
        compose_after = read(os.path.join(sandbox, "compose.yaml"))
        check(
            "ghcr.io/berriai/litellm:main-v1.115.0" in compose_after
            and "postgres:16-alpine" in compose_after,
            "行为b: compose.yaml 两个镜像 tag 均已更新",
        )

        # c) 冒烟全部就绪 → rc=0
        rc, out, calls = run_update(
            sandbox, args=["ghcr.io/berriai/litellm=main-v1.115.0"],
            stdin="y\n", curl_ok=True,
        )
        check(rc == 0, "行为c: 冒烟就绪时退出码 0")
        check(
            "smoke test OK" in out,
            "行为c: 日志出现 smoke test OK",
        )
        check(
            any("/healthz" in ln for ln in calls.splitlines() if ln.startswith("curl")),
            "行为c: 冒烟实际探测了 /healthz",
        )

        # d) 冒烟始终失败 → rc=1 + SMOKE TEST FAILED（探测次数有限，不无限等）
        #    用 SMOKE_HEALTH=unhealthy 让 litellm 健康检查失败 + curl 失败
        rc, out, calls = run_update(
            sandbox,
            args=["ghcr.io/berriai/litellm=main-v1.115.0"],
            stdin="y\n",
            curl_ok=False,
            extra_env={"SMOKE_HEALTH": "unhealthy"},
        )
        check(rc == 1, "行为d: 冒烟失败时退出码 1")
        check(
            "SMOKE TEST FAILED" in out,
            "行为d: 日志出现 SMOKE TEST FAILED 并提示回滚",
        )
        curl_attempts = [ln for ln in calls.splitlines() if ln.startswith("curl")]
        check(
            0 < len(curl_attempts) <= 8,
            f"行为d: 冒烟探测次数有限（{len(curl_attempts)} 次 <= 8，不无限等待）",
        )
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)


def main():
    static_checks()
    behavior_checks()
    if fail:
        print(f"\n{fail} check(s) FAILED")
        sys.exit(1)
    print("\nAll checks passed.")
    sys.exit(0)


if __name__ == "__main__":
    main()
