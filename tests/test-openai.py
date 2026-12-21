#!/usr/bin/env python3
"""test-openai.py — OpenAI SDK 兼容性测试（非流式 + 多轮）
使用 requests 直接打 OpenAI 兼容端点，避免 SDK 依赖；若环境有 openai 包则一并验证。
"""
import json, os, sys, urllib.request, urllib.error

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4000")
# 从 .env 读 master key（仅测试用）
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")
if not KEY:
    print("FAIL: no master key in .env"); sys.exit(1)

def chat(messages, max_tokens=32, stream=False):
    body = {"model": "qwen4", "messages": messages, "max_tokens": max_tokens, "stream": stream}
    req = urllib.request.Request(
        BASE + "/v1/chat/completions",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {KEY}"},
    )
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, e.read()[:300]

fails = 0
# 1. 非流式
st, resp = chat([{"role": "user", "content": "回复一个字：好"}], max_tokens=16)
if st == 200 and resp.get("choices"):
    print(f"PASS: non-stream chat (finish={resp['choices'][0].get('finish_reason')}, usage={resp.get('usage',{}).get('completion_tokens')}tok)")
else:
    print(f"FAIL: non-stream chat: {st} {resp}"); fails += 1

# 2. 多轮上下文
msgs = [
    {"role": "user", "content": "我叫淘铭，记住这个名字。"},
]
st, r1 = chat(msgs, max_tokens=32)
if st == 200:
    msgs += [{"role": "assistant", "content": r1["choices"][0]["message"]["content"]},
             {"role": "user", "content": "我叫什么名字？只回答名字"}]
    st, r2 = chat(msgs, max_tokens=32)
    if st == 200 and "淘铭" in r2["choices"][0]["message"]["content"]:
        print("PASS: multi-turn context retained")
    else:
        print(f"FAIL: multi-turn: {st} {str(r2)[:200]}"); fails += 1
else:
    print(f"FAIL: first turn {st}"); fails += 1

# 3. openai SDK（若可用）
try:
    from openai import OpenAI
    client = OpenAI(base_url=BASE + "/v1", api_key=KEY, timeout=120)
    r = client.chat.completions.create(model="qwen4", messages=[{"role": "user", "content": "1+1=?只回答数字"}], max_tokens=16)
    print(f"PASS: openai SDK ({r.choices[0].message.content.strip()[:20]})")
except ImportError:
    print("SKIP: openai SDK not installed")
except Exception as e:
    print(f"FAIL: openai SDK: {e}"); fails += 1

sys.exit(1 if fails else 0)