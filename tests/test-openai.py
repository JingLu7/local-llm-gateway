#!/usr/bin/env python3
"""test-openai.py — OpenAI SDK 真实兼容性测试（审核意见 P1-3）
使用真实 openai SDK 验证：非流式、流式(SSE)、Tool Calling、模型列表。
要求环境已安装 openai 包；未安装则报错退出（不再静默 SKIP 算通过）。
"""
import json, os, sys, urllib.request, urllib.error

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")
if not KEY:
    print("FAIL: no master key in .env"); sys.exit(1)

MODEL = os.environ.get("TEST_MODEL", "qwen4")
fails = 0

# ---------- 1. 真实 openai SDK ----------
try:
    from openai import OpenAI
except ImportError:
    print("FAIL: openai SDK not installed (pip install openai). 审核要求真实 SDK 测试，不可跳过。")
    sys.exit(1)

client = OpenAI(base_url=BASE + "/v1", api_key=KEY, timeout=180, max_retries=0)

# 1a. 模型列表
try:
    models = client.models.list()
    ids = [m.id for m in models.data]
    if MODEL in ids:
        print(f"PASS: SDK models.list contains {MODEL} (got {ids})")
    else:
        print(f"FAIL: SDK models.list missing {MODEL}: {ids}"); fails += 1
except Exception as e:
    print(f"FAIL: SDK models.list: {e}"); fails += 1

# 1b. 非流式
try:
    r = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "1+1=?只回答数字"}], max_tokens=16)
    print(f"PASS: SDK non-stream ({r.choices[0].message.content.strip()[:20]!r})")
except Exception as e:
    print(f"FAIL: SDK non-stream: {e}"); fails += 1

# 1c. 流式 SSE（真实 SDK 迭代）
try:
    stream = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "从1数到5"}],
        max_tokens=48, stream=True)
    chunks, first, text = 0, None, ""
    import time
    t0 = time.time()
    for c in stream:
        chunks += 1
        if c.choices and c.choices[0].delta.content:
            if first is None:
                first = time.time() - t0
            text += c.choices[0].delta.content
    if chunks > 1 and first is not None:
        print(f"PASS: SDK stream ({chunks} chunks, first={first:.2f}s)")
    else:
        print(f"FAIL: SDK stream chunks={chunks} first={first}"); fails += 1
except Exception as e:
    print(f"FAIL: SDK stream: {e}"); fails += 1

# 1d. Tool Calling（真实 SDK tools 参数）
tools = [{
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "获取城市天气",
        "parameters": {"type": "object",
                       "properties": {"city": {"type": "string"}},
                       "required": ["city"]},
    }
}]
try:
    r = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "北京天气？用工具查"}],
        tools=tools, tool_choice="auto", max_tokens=128)
    tc = r.choices[0].message.tool_calls
    if tc and tc[0].function.name == "get_weather":
        print(f"PASS: SDK tool_calls ({tc[0].function.arguments[:50]})")
    else:
        print(f"FAIL: SDK no tool_calls: {r.choices[0].message.content[:80]!r}"); fails += 1
except Exception as e:
    print(f"FAIL: SDK tools: {e}"); fails += 1

print(f"\nopenai SDK tests: {'ALL PASS' if fails==0 else str(fails)+' FAILED'}")
sys.exit(1 if fails else 0)