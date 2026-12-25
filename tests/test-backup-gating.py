#!/usr/bin/env python3
"""test-backup-gating.py — 回归：backup.sh 的完整性校验失败必须中止备份（Issue #13）。

背景（Issue #13）：scripts/backup.sh 的旧写法里——
- 配置打包 `tar ... || true`：tar 失败（如 .env 缺失，rc=2）被吞成"成功"，
  产出缺密钥配置的"备份"并报告成功；
- `pg_restore --list` 的退出码被 `&& rm verify-fail || true` 结构完全吞掉：
  对损坏的 db.dump（rc=1）脚本毫无反应，损坏的 dump 照样打包；
  verify-fail 标记文件从未被创建，属无操作。
每日自动备份（gateway-backup.timer）可能在缺 .env 或 dump 损坏的情况下
"成功"，灾难恢复时才发现备份不可用——违背 AGENTS.md 审查要点 6「备份可恢复」。

修复后的门控：tar 打包失败即 die；pg_restore --list 非零即 die，不进入打包步骤；
失败路径清理暂存目录，不留下半截敏感包。

本测试在沙箱里用假 docker（无需真实 Docker/容器/数据库）实跑 backup.sh：
1. tar 打包失败（沙箱缺 .env）→ 脚本非零退出，不产出备份文件，报错含「打包失败」；
2. pg_restore --list 校验失败 → 脚本非零退出，不产出备份文件，报错含「完整性校验失败」；
3. 全步骤成功 → 正常产出备份 tar 包与 sha256（修复不破坏正常路径）；
4. 失败路径不残留 tmp-* 暂存目录；
5. 静态防回归：verify-fail 无操作标记逻辑已移除。

不依赖运行中的服务与 Docker，可进 CI（check.yml）。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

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


# 假 docker：pg_dump/cp/rm/exec 一律成功；pg_restore --list 的退出码由
# FAKE_PG_RESTORE_RC 控制（默认 0）。docker cp 的最后一个参数是目标路径，
# 创建该文件以模拟拷贝成功。
FAKE_DOCKER = """#!/bin/sh
case "$*" in
  *"pg_restore --list"*)
    exit "${FAKE_PG_RESTORE_RC:-0}"
    ;;
esac
if [ "$1" = "cp" ]; then
  for last; do :; done
  printf 'PGDMP\\n' > "$last"
fi
exit 0
"""


def make_sandbox(tmp, with_env=True):
    """搭一个最小项目沙箱：scripts/{backup,lib}.sh + compose.yaml + config/，
    with_env=False 时不放 .env（令 tar 打包失败，rc=2）。"""
    proj = os.path.join(tmp, "proj")
    os.makedirs(os.path.join(proj, "scripts"))
    os.makedirs(os.path.join(proj, "config"))
    shutil.copy(os.path.join(SCRIPTS, "backup.sh"), os.path.join(proj, "scripts", "backup.sh"))
    shutil.copy(os.path.join(SCRIPTS, "lib.sh"), os.path.join(proj, "scripts", "lib.sh"))
    shutil.copy(os.path.join(ROOT, "compose.yaml"), os.path.join(proj, "compose.yaml"))
    with open(os.path.join(proj, "config", "litellm.yaml"), "w", encoding="utf-8") as f:
        f.write("# fake litellm config for test\n")
    if with_env:
        with open(os.path.join(proj, ".env"), "w", encoding="utf-8") as f:
            f.write("LITELLM_MASTER_KEY=sk-fake-test-value\n")
    bindir = os.path.join(tmp, "bin")
    os.makedirs(bindir)
    docker = os.path.join(bindir, "docker")
    with open(docker, "w", encoding="utf-8") as f:
        f.write(FAKE_DOCKER)
    os.chmod(docker, 0o755)
    return proj, bindir


def run_backup(proj, bindir, env_extra=None):
    env = dict(os.environ)
    env["PATH"] = bindir + os.pathsep + env["PATH"]
    if env_extra:
        env.update(env_extra)
    try:
        return subprocess.run(
            ["bash", os.path.join(proj, "scripts", "backup.sh")],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )
    except subprocess.TimeoutExpired:
        class R:
            returncode = -99
            stdout = ""
            stderr = "timeout"

        return R()


def backup_files(proj):
    d = os.path.join(proj, "backups")
    if not os.path.isdir(d):
        return [], []
    tars = [f for f in os.listdir(d) if f.startswith("llmgw-backup-") and f.endswith(".tar.gz")]
    stages = [f for f in os.listdir(d) if f.startswith("tmp-")]
    return tars, stages


def main():
    with tempfile.TemporaryDirectory(prefix="llgw-backup-test-") as tmp:
        # 1. tar 打包失败（缺 .env）：必须中止，不产出备份
        proj, bindir = make_sandbox(os.path.join(tmp, "case1"), with_env=False)
        r = run_backup(proj, bindir)
        tars, stages = backup_files(proj)
        out = r.stdout + r.stderr
        check(r.returncode != 0, f"缺 .env 时 backup.sh 非零退出（实际 rc={r.returncode}）")
        check(not tars, f"缺 .env 时不产出备份 tar 包（实际: {tars}）")
        check("打包失败" in out, "缺 .env 时报错含「打包失败」")
        check(not stages, f"失败后不残留 tmp-* 暂存目录（实际: {stages}）")

        # 2. pg_restore --list 校验失败：必须中止，不进入打包步骤
        proj2, bindir2 = make_sandbox(os.path.join(tmp, "case2"), with_env=True)
        r2 = run_backup(proj2, bindir2, {"FAKE_PG_RESTORE_RC": "1"})
        tars2, stages2 = backup_files(proj2)
        out2 = r2.stdout + r2.stderr
        check(r2.returncode != 0, f"pg_restore 校验失败时 backup.sh 非零退出（实际 rc={r2.returncode}）")
        check(not tars2, f"pg_restore 校验失败时不产出备份 tar 包（实际: {tars2}）")
        check("完整性校验失败" in out2, "pg_restore 校验失败时报错含「完整性校验失败」")
        check(not stages2, f"校验失败后不残留 tmp-* 暂存目录（实际: {stages2}）")

        # 3. 正常路径：产出备份 tar 包 + sha256，退出码 0
        proj3, bindir3 = make_sandbox(os.path.join(tmp, "case3"), with_env=True)
        r3 = run_backup(proj3, bindir3)
        tars3, stages3 = backup_files(proj3)
        out3 = r3.stdout + r3.stderr
        check(r3.returncode == 0, f"全步骤成功时 backup.sh 退出码 0（实际 rc={r3.returncode}）")
        check(len(tars3) == 1, f"全步骤成功时产出 1 个备份 tar 包（实际: {tars3}）")
        if tars3:
            sha = os.path.join(proj3, "backups", tars3[0].replace(".tar.gz", ".sha256"))
            check(os.path.isfile(sha), "备份 sha256 校验和文件存在")
        check("backup done" in out3, "全步骤成功时输出 backup done")
        check(not stages3, f"成功后不残留 tmp-* 暂存目录（实际: {stages3}）")

    # 4. 静态防回归：verify-fail 无操作标记逻辑已移除、配置打包不再 || true 吞失败
    # （只看代码行，注释里对旧写法的描述不算；|| true 检查用 DOTALL 跨行匹配，
    #  旧版 tar 续行后换行才写 || true，单行正则会漏判）
    with open(os.path.join(SCRIPTS, "backup.sh"), encoding="utf-8") as f:
        bs = f.read()
    code = "\n".join(ln for ln in bs.splitlines() if not ln.lstrip().startswith("#"))
    check(
        "verify-fail" not in code,
        "backup.sh 代码中不再出现 verify-fail 无操作标记逻辑",
    )
    check(
        not re.search(r"config\.tar\.gz.{0,120}?\|\|\s*true", code, re.DOTALL),
        "backup.sh 的配置打包不再用 || true 吞失败（跨行检查）",
    )

    if fail:
        print(f"\nFAIL: {fail} 项未过")
        sys.exit(1)
    print("\nall pass")
    sys.exit(0)


if __name__ == "__main__":
    main()
