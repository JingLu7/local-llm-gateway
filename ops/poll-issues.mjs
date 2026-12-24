// issue 轮询接取：查 JingLu7/local-llm-gateway 的全部 open issue，发 llg.issue.* 事件给 autoloop。
//
// 用法（autoloop 的 use:"command" agent 调用）：
//   node /data/taoming/model/a-project/local-llm-gateway/ops/poll-issues.mjs
// 输出一个 ```agent-autoloop 代码块，里面是 { events: [...] }，worker 按 agent-autoloop 约定解析。
//
// 去重：事件 id 用 llg-issue-<编号>-<日期>，中台按 (来源, id) 只记一次。
// 要重跑某个 issue：用 agent-autoloop run <规则> --subject <对象> 手动触发，或在 GitHub 关掉再开。
import { execFileSync } from "node:child_process";

const REPO = "JingLu7/local-llm-gateway";
const cut = (text, n) => [...(text ?? "")].slice(0, n).join("");

function gh(...args) {
  return execFileSync("gh", args, { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 });
}

function main() {
  let issues;
  try {
    const listed = gh("issue", "list", "--repo", REPO, "--state", "open", "--limit", "100",
      "--json", "number,title,url,body,labels");
    issues = JSON.parse(listed);
  } catch (error) {
    console.error(`读 ${REPO} 的 issue 失败：${error.message}`);
    process.exit(1);
  }

  const events = issues.map((issue) => ({
    id: `llg-issue-${issue.number}-${new Date().toISOString().slice(0, 10)}`,
    type: "llg.issue.open",
    subject: `#${issue.number}`,
    summary: cut(issue.title, 200),
    detail: cut(issue.body, 4000),
    link: issue.url,
  }));

  console.log(`看了 ${REPO}，${issues.length} 个 open issue`);
  console.log("");
  console.log("```agent-autoloop");
  console.log(JSON.stringify({ events }));
  console.log("```");
}

main();
