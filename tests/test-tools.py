#!/usr/bin/env python3
"""test-tools.py — Tool Calling 测试：验证网关透传 tools 定义并返回 tool_calls"""
import json, os, sys, urllib.request

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")

tools = [{
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "获取指定城市的天气",
        "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string", "description": "城市名"}},
            "required": ["city"],
        },
    }
}]
body = {"model": "qwen4", "max_tokens": 128, "tools": tools,
        "tool_choice": "auto",
        "messages": [{"role": "user", "content": "北京今天天气怎么样？用工具查询"}]}
req = urllib.request.Request(BASE + "/v1/chat/completions",
                             data=json.dumps(body).encode(),
                             headers={"Content-Type": "application/json",
                                      "Authorization": f"Bearer {KEY}"})
try:
    with urllib.request.urlopen(req, timeout=180) as r:
        resp = json.loads(r.read())
except Exception as e:
    print(f"FAIL: request error: {e}"); sys.exit(1)

msg = resp.get("choices", [{}])[0].get("message", {})
tc = msg.get("tool_calls")
if tc and tc[0].get("function", {}).get("name") == "get_weather":
    args = tc[0]["function"].get("arguments", "")
    print(f"PASS: tool_calls returned (name=get_weather, args={args[:80]})")
    # 第二轮：把工具结果喂回去，验证多轮工具流程
    # 注：qwen4 偶发第二轮空回复（模型特性，非网关问题），重试至多 3 次
    body2 = {"model": "qwen4", "max_tokens": 128, "tools": tools,
             "messages": body["messages"] + [msg,
                         {"role": "tool", "tool_call_id": tc[0]["id"],
                          "content": json.dumps({"city": "北京", "weather": "晴", "temp": "5C"})}]}
    content2 = ""
    for attempt in range(3):
        req2 = urllib.request.Request(BASE + "/v1/chat/completions",
                                      data=json.dumps(body2).encode(),
                                      headers={"Content-Type": "application/json",
                                               "Authorization": f"Bearer {KEY}"})
        with urllib.request.urlopen(req2, timeout=180) as r2:
            resp2 = json.loads(r2.read())
        content2 = resp2.get("choices", [{}])[0].get("message", {}).get("content", "")
        if content2:
            break
        print(f"  (second round empty, retry {attempt+1}/3 — qwen4 偶发)")
    if content2:
        print(f"PASS: tool result round-trip (reply: {content2[:60]!r})")
        sys.exit(0)
    else:
        print("FAIL: second round empty after 3 retries"); sys.exit(1)
else:
    print(f"FAIL: no tool_calls. finish={resp.get('choices',[{}])[0].get('finish_reason')} content={str(msg.get('content'))[:100]}")
    sys.exit(1)