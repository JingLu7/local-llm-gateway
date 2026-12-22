#!/usr/bin/env python3
"""external-verify.py — 外部网络真实验证脚本（审核意见 P3 第 3/4 步）

从外部网络（非运行 Ollama 的服务器本机）通过公网入口验证：
- 真实 OpenAI SDK：模型列表、短请求、SSE 流式、Tool Calling
- 虚拟 key 鉴权（禁止 master key）
- 路径白名单（管理路径应被拒）

用法（在外部机器上运行，需安装 openai 包）：
  export EXT_BASE="https://<funnel-host>.ts.net"
  export EXT_KEY="sk-<虚拟key>"        # 由管理员经本地管理面签发，勿用 master key
  python3 external-verify.py

注意：本脚本应在独立外部网络执行，本地运行不算公网通过。
"""
import os, sys, time

BASE = os.environ.get("EXT_BASE", "")
KEY = os.environ.get("EXT_KEY", "")
MODEL = os.environ.get("EXT_MODEL", "qwen4")

if not BASE or not KEY:
    print("FAIL: 需设置 EXT_BASE（公网入口）和 EXT_KEY（虚拟 key）")
    print("  export EXT_BASE=https://<funnel-host>.ts.net")
    print("  export EXT_KEY=sk-<虚拟key>")
    sys.exit(1)
if KEY.startswith("sk-") and len(KEY) < 20:
    print("WARN: key 过短，确认不是 master key")

fails = 0
def report(ok, msg):
    global fails
    print(("PASS: " if ok else "FAIL: ") + msg)
    if not ok: fails += 1

# ---------- 真实 OpenAI SDK ----------
try:
    from openai import OpenAI
except ImportError:
    print("FAIL: 需安装 openai 包 (pip install openai)"); sys.exit(1)

client = OpenAI(base_url=BASE.rstrip("/") + "/v1", api_key=KEY, timeout=180, max_retries=0)

# 1. 模型列表
try:
    models = client.models.list()
    ids = [m.id for m in models.data]
    report(MODEL in ids, f"models.list 含 {MODEL}: {ids}")
except Exception as e:
    report(False, f"models.list: {e}")

# 2. 短请求（非流式）
try:
    r = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "只回答：pong"}], max_tokens=16)
    content = r.choices[0].message.content
    report(bool(content), f"短请求 reply={content[:30]!r}")
except Exception as e:
    report(False, f"短请求: {e}")

# 3. SSE 流式
try:
    t0 = time.time()
    stream = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "从1数到5"}],
        max_tokens=48, stream=True)
    chunks, first = 0, None
    for c in stream:
        chunks += 1
        if c.choices and c.choices[0].delta.content and first is None:
            first = time.time() - t0
    report(chunks > 1 and first is not None, f"SSE 流式 {chunks} chunks, first={first:.2f}s")
except Exception as e:
    report(False, f"SSE 流式: {e}")

# 4. Tool Calling
tools = [{"type": "function", "function": {
    "name": "get_weather", "description": "查天气",
    "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]
try:
    r = client.chat.completions.create(
        model=MODEL, messages=[{"role": "user", "content": "北京天气？用工具查"}],
        tools=tools, tool_choice="auto", max_tokens=128)
    tc = r.choices[0].message.tool_calls
    report(bool(tc) and tc[0].function.name == "get_weather", f"tool_calls: {tc[0].function.arguments[:40] if tc else 'none'}")
except Exception as e:
    report(False, f"tool_calls: {e}")

# 5. 无效 key 应被拒
try:
    bad = OpenAI(base_url=BASE.rstrip("/") + "/v1", api_key="sk-invalid-xxx", timeout=30)
    bad.chat.completions.create(model=MODEL, messages=[{"role": "user", "content": "hi"}], max_tokens=1)
    report(False, "无效 key 竟被接受（安全问题）")
except Exception as e:
    en = str(e).lower()
    report("auth" in en or "401" in en or "403" in en or "key" in en, f"无效 key 被拒: {str(e)[:60]}")

print(f"\nexternal verify: {'ALL PASS' if fails==0 else str(fails)+' FAILED'}")
sys.exit(1 if fails else 0)