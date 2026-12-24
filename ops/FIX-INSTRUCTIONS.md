# 审查修复指令（全自动，无人工参与）

你接到一个 JingLu7/local-llm-gateway 的 PR 被交付流水线**退回**的事件（subject 是 JingLu7/local-llm-gateway#<PR编号>）。
退回原因：dsh 审查器在 PR 说明的「## Codex 审查」清单里列了高/中风险发现，等待处理决定。
**没有人工审核——你自己完成全部修复，让 PR 能自动合并。**

## 步骤

1. **读退回详情**：
   - `gh pr view <PR编号> --repo JingLu7/local-llm-gateway --json body,title,headRefName,state`
     读 PR 说明里「## Codex 审查」清单：每条 finding 的级别、位置、怎么发生、后果，
     以及「处理：」后面已有的内容（空的就是要你处理的）。
   - 在 /data/taoming/model/a-project/local-llm-gateway 工作区：
     `git fetch origin && git switch <headRefName> && git pull` 切到 PR 分支。
   - **同步最新 main**：`git merge origin/main`。有冲突就解决掉，`git merge --continue`。

2. **逐条核实并修复**：对每条高/中风险 finding：
   - 先到代码里核实问题是否真实存在（审查器也可能误报）。
   - **真实存在 → 修掉**：改代码/注释/文档，改完跑相关测试确认没弄坏别的。
   - **误报或决定不改 → 在不改的理由里写清楚**（例如：该路径不可达、行为是刻意设计）。

3. **在每条 finding 的「处理：」后写决定**：修了写「已修（提交 sha）。修法」，
   不改写「不改。理由」。

4. **全量自测到过**，提交推送，重打 deliver 标签让交付重审合并。

5. 同一 PR 最多修 2 轮。每步在 执行日志.md 留痕。
