# JingLu7/local-llm-gateway issue 开发指令

你接到一个 JingLu7/local-llm-gateway 的 GitHub issue（事件 detail 里有正文，subject 是 #编号）。
你的任务：把这个 issue 修掉，开出 PR，交给交付流水线合并。全程在本工作区
（/data/taoming/model/a-project/local-llm-gateway，已 clone、main 分支、SSH 可 push）完成。

**全自动模式：没有人工审核。** 你独立读 issue、写代码、测试、开 PR；交付流水线
（dsh 审查 + CI + squash 合并）会自动接手直到合并。如果审查退回，有专门的「llg-审查修复」
规则自动接手修复（读 ops/FIX-INSTRUCTIONS.md），你这一轮不用管退回后的事。

## 先查重（避免重复开 PR）

开工前先看这个 issue 有没有已经开着的 PR：
`gh pr list --repo JingLu7/local-llm-gateway --state open --search "<编号>" --json number,title,headRefName`
- 如果已有对应这个 issue 的 open PR（标题或正文提到这个编号），**不要重复开发**——
  在执行日志记一行「issue #编号 已有 PR #<编号> 在走交付，跳过」，然后直接结束这一轮。
- 只有确实没有 open PR 时才继续下面的开发步骤。

## 步骤

1. 读 issue 正文（事件 detail），理解要做什么。
2. 在 /data/taoming/model/a-project/local-llm-gateway 工作区开发：改代码、加测试。
3. 自测到过（跑相关测试/检查），确认没弄坏别的。
4. 提交，开 PR（正文含 `Closes #<编号>`）。
5. 按 ops/merge-mode.json 的开关处理合并：
   - `auto`：打 deliver 标签进交付流水线。
   - `manual`：开卡片等本人确认，本人同意后再打标签。
6. 每步在 执行日志.md 留痕。

## 红线（碰到就开卡等人，不要自己定）

- 删数据、停服、花钱、对外发消息、改产品方向、新建或轮换密钥、修改权限。
- 架构改动等重大决策：开卡等人。
