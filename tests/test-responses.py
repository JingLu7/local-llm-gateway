#!/usr/bin/env python3
"""test-responses.py — OpenAI Responses API 测试（Issue #7，Codex CLI 兼容）
验证 /v1/responses：非流式、流式 SSE 事件序列、工具调用结构、instructions/store/reasoning 参数、
无效 key、未知模型。工具闭环用重试容忍 qwen4 行为波动（chat 路径同样特性，见 test-tools.py）。
"""
import json, os, sys, urllib.request, urllib.error

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = os.environ.get("TEST_KEY") or env.get("LITELLM_MASTER_KEY", "")

fails = []

def post(path, body, key=KEY, timeout=150):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, json.load(r)

def check(name, cond, detail=""):
    if cond:
        print(f"PASS: {name}")
    else:
        print(f"FAIL: {name} {detail}")
        fails.append(name)

# 1. 非流式基础
# reasoning effort=none 关闭思考：ollama_chat 路由下思考 token 会挤占
# max_output_tokens，导致小 max_output_tokens 时 status=incomplete（回归点）。
try:
    st, r = post("/v1/responses", {"model": "qwen4", "input": "只回答：pong", "stream": False,
                                   "reasoning": {"effort": "none"}, "max_output_tokens": 32})
    txt = "".join(c.get("text") or "" for out in r.get("output", []) if out.get("type") == "message" for c in out.get("content", []))
    check("non-stream completed", st == 200 and r.get("status") == "completed", f"status={r.get('status')}")
    check("non-stream has id", bool(r.get("id")))
except Exception as e:
    check("non-stream", False, str(e)[:120])

# 2. 流式 SSE 事件序列
try:
    req = urllib.request.Request(BASE + "/v1/responses",
        data=json.dumps({"model": "qwen4", "input": "数到3", "stream": True,
                         "reasoning": {"effort": "none"}, "max_output_tokens": 64}).encode(),
        headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json", "Accept": "text/event-stream"})
    events, deltas = [], []
    with urllib.request.urlopen(req, timeout=150) as resp:
        for raw in resp:
            line = raw.decode().strip()
            if line.startswith("event:"):
                events.append(line[6:].strip())
            elif line.startswith("data:") and "[DONE]" not in line:
                try:
                    d = json.loads(line[5:])
                    if d.get("type") == "response.output_text.delta":
                        deltas.append(d.get("delta", ""))
                except Exception:
                    pass
    check("stream starts response.created", events and events[0] == "response.created", str(events[:3]))
    check("stream has text deltas", len(deltas) > 0)
    check("stream ends response.completed", "response.completed" in events)
except Exception as e:
    check("stream SSE", False, str(e)[:120])

# 3. instructions + store=false + reasoning（Codex 典型参数）
try:
    st, r = post("/v1/responses", {"model": "qwen4", "instructions": "回答简洁", "input": [{"role": "user", "content": "1+1=?"}], "store": False, "reasoning": {"effort": "low"}, "max_output_tokens": 32})
    check("codex params accepted", st == 200 and r.get("status") == "completed")
except urllib.error.HTTPError as e:
    check("codex params accepted", False, f"HTTP {e.code}: {e.read().decode()[:150]}")

# 4. 工具调用结构（function_call 有 name/call_id/arguments/id）
try:
    tools = [{"type": "function", "name": "read_file", "description": "读取文件",
              "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}]
    st, r = post("/v1/responses", {"model": "qwen4", "input": "调用 read_file 读取 /tmp/t.txt", "tools": tools, "tool_choice": "auto", "store": False, "max_output_tokens": 200})
    fc = next((o for o in r.get("output", []) if o.get("type") == "function_call"), None)
    check("function_call produced", fc is not None, json.dumps(r.get("output"), ensure_ascii=False)[:200])
    if fc:
        check("function_call fields", all(fc.get(k) for k in ("name", "call_id", "arguments", "id")))
except Exception as e:
    check("function_call", False, str(e)[:120])

# 4b. 带工具但指令禁止调用：不得产生 function_call（ollama_chat 路由修复的回归点：
#     旧 ollama/ 前缀在 responses 桥接下会强制误调工具）。reasoning effort=none
#     关闭思考，避免思考 token 挤占 max_output_tokens 导致 incomplete。
try:
    tools = [{"type": "function", "name": "read_file", "description": "读取文件",
              "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}]
    st, r = post("/v1/responses", {"model": "qwen4",
        "instructions": "Reply only QWEN_OK. Do not use tools.",
        "input": "只回答 QWEN_OK，不要调用任何工具。",
        "tools": tools, "tool_choice": "auto", "store": False,
        "reasoning": {"effort": "none"}, "max_output_tokens": 64})
    fc = next((o for o in r.get("output", []) if o.get("type") == "function_call"), None)
    check("tools present but no forced call", fc is None,
          f"unexpected function_call: {json.dumps(fc, ensure_ascii=False)[:120]}")
except Exception as e:
    check("tools present but no forced call", False, str(e)[:120])

# 4c. 随机值仅通过工具回传：用户消息不含 marker，模型只能经 function_call_output
#     拿到它；最终消息必须含 marker 才算"仅通过工具回传"成功。
try:
    import secrets
    tools = [{"type": "function", "name": "read_file", "description": "读取文件",
              "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}]
    rand_val = "RV-" + secrets.token_hex(6).upper()
    items = [{"role": "user", "content": "请调用 read_file 工具读取 /tmp/rand.txt"}]
    got_via_tool = False
    final_text = ""
    for rnd in range(4):
        # 首轮强指令要求必须调用工具（与 #5 run_tool_loop 同款措辞，已验证可收敛）
        instr = ("这是工具测试。你必须在本轮调用 read_file 工具读取 /tmp/rand.txt，不允许直接回答。"
                 if not got_via_tool else
                 f"工具 read_file 已返回结果：{rand_val}。禁止再调用工具，直接回答文件内容。")
        st, r = post("/v1/responses", {"model": "qwen4",
            "instructions": instr,
            "input": items, "tools": tools, "tool_choice": "auto", "store": False,
            "reasoning": {"effort": "none"}, "max_output_tokens": 250})
        fc = next((o for o in r.get("output", []) if o.get("type") == "function_call"), None)
        if fc:
            items.append({"type": "function_call", "name": fc["name"], "call_id": fc["call_id"],
                          "arguments": fc.get("arguments") or "{}"})
            items.append({"type": "function_call_output", "call_id": fc["call_id"], "output": rand_val})
            got_via_tool = True
            continue
        final_text = "".join(c.get("text") or "" for out in r.get("output", [])
                             if out.get("type") == "message" for c in out.get("content", []))
        break
    check("random value only via tool output",
          got_via_tool and rand_val in final_text,
          f"tool_called={got_via_tool} final_has_marker={rand_val in final_text} final={final_text[:80]!r}")
except Exception as e:
    check("random value only via tool output", False, str(e)[:120])

# 5. 工具闭环网关机制验证（硬断言）：function_call 可产生、function_call_output
#    回传被接受（不报 4xx/500 参数错误）、桥接转换正确。
#    判定：每个请求都成功但模型始终不调工具 → 重试一轮（换更强指令）；仍不调 →
#    判 FAIL（零断言恒过会让桥接层丢失工具调用能力的回归漏检，见 PR #8 审查）。
#    模型是否最终收敛用输出是 qwen4 行为问题（波动，chat 路径同样存在），OBSERVE 不计 FAIL。
try:
    tools = [{"type": "function", "name": "read_file", "description": "读取文件",
              "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}]
    marker = "HELLO_CODEX_MARKER_42"

    def run_tool_loop(instructions):
        """跑一次工具闭环对话。返回 (gateway_ok, fc_count, final, last_fb, err)。"""
        items = [{"role": "user", "content": "请调用 read_file 工具读取 /tmp/hello.txt"}]
        fc_count, last_fb = 0, ""
        for rnd in range(8):
            if fc_count >= 3:
                return True, fc_count, None, last_fb, None
            instr = instructions if fc_count == 0 else (
                f"工具 read_file 已返回结果：{marker}。禁止再调用工具，直接回答文件内容。")
            try:
                st, r = post("/v1/responses", {"model": "qwen4", "instructions": instr,
                    "input": items, "tools": tools, "tool_choice": "auto", "store": False, "max_output_tokens": 250})
            except urllib.error.HTTPError as e:
                body = e.read().decode()[:150]
                if e.code == 500 and "repeat limit" in body:
                    # ollama 复读循环：已发出过 function_call 则网关机制已验证；从未发出则按未收敛计
                    return fc_count >= 1, fc_count, None, last_fb, None
                return False, fc_count, None, last_fb, f"HTTP {e.code}: {body}"
            fc = next((o for o in r.get("output", []) if o.get("type") == "function_call"), None)
            if fc:
                fc_count += 1
                last_fb = f"{fc.get('name')}({(fc.get('arguments') or '')[:60]})"
                items.append({"type": "function_call", "name": fc["name"], "call_id": fc["call_id"], "arguments": fc["arguments"]})
                items.append({"type": "function_call_output", "call_id": fc["call_id"], "output": marker})
            else:
                final = "".join(c.get("text") or "" for out in r.get("output", []) if out.get("type") == "message" for c in out.get("content", []))
                return True, fc_count, final, last_fb, None
        return True, fc_count, None, last_fb, None

    ok, fc_count, final, last_fb, err = run_tool_loop("你是编程助手。需要读文件时必须调用 read_file 工具。")
    if ok and fc_count == 0:
        # 全程未调工具：换更强指令重试一次，避免单次波动误判
        ok, fc_count, final, last_fb, err = run_tool_loop(
            "这是工具测试。你必须在本轮调用 read_file 工具读取 /tmp/hello.txt，不允许直接回答。")
    if not ok:
        check("tool loop gateway mechanism", False, err)
    elif fc_count >= 1:
        check("tool loop gateway mechanism", True)
        print(f"  (function_call 产生 {fc_count} 次，output 回传均被接受)")
        if final is not None and marker in final:
            print("PASS: tool loop converged with output used")
        else:
            print(f"  OBSERVE: 模型未在轮次内收敛（qwen4 波动，非网关缺陷；last={last_fb or 'none'}）")
    else:
        check("tool loop gateway mechanism", False,
              "重试后模型仍未产生 function_call（网关工具调用路径可能失效）")
except Exception as e:
    check("tool loop gateway mechanism", False, str(e)[:120])

# 6. 无效 key
try:
    req = urllib.request.Request(BASE + "/v1/responses",
        data=json.dumps({"model": "qwen4", "input": "hi"}).encode(),
        headers={"Authorization": "Bearer sk-invalid-test", "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=30)
    check("invalid key rejected", False, "got 200")
except urllib.error.HTTPError as e:
    check("invalid key rejected", e.code in (401, 403), f"HTTP {e.code}")

# 7. 未知模型
try:
    st, r = post("/v1/responses", {"model": "no-such-model-xyz", "input": "hi", "max_output_tokens": 8})
    check("unknown model rejected", st >= 400, f"got {st}")
except urllib.error.HTTPError as e:
    check("unknown model rejected", e.code >= 400, f"HTTP {e.code}")

# 8. Issue #9: Codex User-Agent 自动 drop 不支持参数（parallel_tool_calls + prompt_cache_key）
CODEX_UA = "codex_cli_rs/0.180.0-alpha.5.1"

def post_ua(path, body, ua, timeout=150):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json", "User-Agent": ua})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, json.load(r)

try:
    st, r = post_ua("/v1/responses",
        {"model": "qwen4", "input": "只回答：OK", "stream": False, "max_output_tokens": 64,
         "reasoning": {"effort": "none"},
         "parallel_tool_calls": False, "prompt_cache_key": "issue9-test"},
        CODEX_UA)
    check("codex UA auto-drops unsupported params", st == 200 and r.get("status") == "completed",
          str(r.get("error"))[:120])
except urllib.error.HTTPError as e:
    check("codex UA auto-drops unsupported params", False, f"HTTP {e.code}: {e.read().decode()[:150]}")

# 9. Issue #9: Codex UA + 流式 + 两个参数，确认 response.completed
try:
    req = urllib.request.Request(BASE + "/v1/responses",
        data=json.dumps({"model": "qwen4", "input": "说一个字", "stream": True, "max_output_tokens": 64,
                         "reasoning": {"effort": "none"},
                         "parallel_tool_calls": False, "prompt_cache_key": "issue9-stream"}).encode(),
        headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json",
                 "Accept": "text/event-stream", "User-Agent": CODEX_UA})
    events = []
    with urllib.request.urlopen(req, timeout=150) as resp:
        for raw in resp:
            line = raw.decode().strip()
            if line.startswith("event:"):
                events.append(line[6:].strip())
    check("codex UA stream completes", "response.completed" in events, f"events={events[:3]}")
except Exception as e:
    check("codex UA stream completes", False, str(e)[:120])

# 10. Issue #9: 参数保护不扩大——普通 UA 带不支持参数仍应被拒绝
try:
    req = urllib.request.Request(BASE + "/v1/responses",
        data=json.dumps({"model": "qwen4", "input": "hi", "max_output_tokens": 8,
                         "prompt_cache_key": "x"}).encode(),
        headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=60)
    check("non-CLI UA still strict", False, "got 200, protection widened!")
except urllib.error.HTTPError as e:
    check("non-CLI UA still strict", e.code >= 400, f"HTTP {e.code}")
except Exception as e:
    check("non-CLI UA still strict", False, str(e)[:120])

print()
print(f"responses tests: fail={len(fails)}")
sys.exit(1 if fails else 0)
