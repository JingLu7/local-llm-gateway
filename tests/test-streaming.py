#!/usr/bin/env python3
"""test-streaming.py — SSE 流式输出测试：验证 chunk 序列、[DONE] 终止、首 token 延迟"""
import json, os, sys, time, urllib.request

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")

body = {"model": "qwen4", "stream": True, "max_tokens": 64,
        "messages": [{"role": "user", "content": "从 1 数到 10，每个数字一行"}]}
req = urllib.request.Request(BASE + "/v1/chat/completions",
                             data=json.dumps(body).encode(),
                             headers={"Content-Type": "application/json",
                                      "Authorization": f"Bearer {KEY}",
                                      "Accept": "text/event-stream"})
t0 = time.time()
chunks, first_token_at, done_seen = 0, None, False
text_parts = []
try:
    with urllib.request.urlopen(req, timeout=180) as r:
        ctype = r.headers.get("Content-Type", "")
        if "event-stream" not in ctype:
            print(f"FAIL: Content-Type={ctype} (expected text/event-stream)"); sys.exit(1)
        for raw in r:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                done_seen = True
                break
            try:
                obj = json.loads(data)
            except json.JSONDecodeError:
                continue
            chunks += 1
            delta = obj.get("choices", [{}])[0].get("delta", {})
            if delta.get("content") and first_token_at is None:
                first_token_at = time.time() - t0
            if delta.get("content"):
                text_parts.append(delta["content"])
except Exception as e:
    print(f"FAIL: stream error: {e}"); sys.exit(1)

ok = True
if done_seen:
    print(f"PASS: SSE [DONE] received, {chunks} chunks")
else:
    print("FAIL: no [DONE] terminator"); ok = False
if first_token_at is not None:
    print(f"PASS: first token latency {first_token_at:.2f}s")
else:
    print("FAIL: no content delta received"); ok = False
joined = "".join(text_parts)
print(f"      output preview: {joined[:60]!r}")
sys.exit(0 if ok else 1)