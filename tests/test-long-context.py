#!/usr/bin/env python3
"""test-long-context.py — 长上下文阶梯测试（1K→接近512K）
默认只做 1K/8K/32K 轻量档；完整档位（128K/256K/512K）需 --full 且确认 GPU 空闲。
每次请求用重复填充文本构造近似目标 token 数的 prompt，max_tokens 很小以控制输出。
记录：输入 token（服务端返回 usage）、首 token 延迟、总耗时、HTTP 状态。
"""
import json, os, sys, time, urllib.request, urllib.error

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")

full = "--full" in sys.argv
tiers = [(1_000, "1K"), (8_000, "8K"), (32_000, "32K")]
if full:
    tiers += [(128_000, "128K"), (256_000, "256K"), (480_000, "480K")]

def run(target_tokens, label, stream=True):
    # ~1 token ≈ 1.5 个重复汉字；用固定语料重复构造
    unit = "测试长上下文填充语料。" * 20  # ~ 220 chars
    reps = max(1, target_tokens // 100)
    filler = (unit * reps)[: target_tokens * 3]
    prompt = f"下面是一篇长文档，读完只需回答 OK。\n\n{filler}\n\n文档内容到此结束。请只回答：OK"
    body = {"model": "qwen4", "messages": [{"role": "user", "content": prompt}],
            "max_tokens": 16, "stream": stream}
    req = urllib.request.Request(BASE + "/v1/chat/completions",
                                 data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json",
                                          "Authorization": f"Bearer {KEY}"})
    t0 = time.time()
    first = None
    try:
        with urllib.request.urlopen(req, timeout=3600) as r:
            if stream:
                usage = None
                for raw in r:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    obj = json.loads(data)
                    d = obj.get("choices", [{}])[0].get("delta", {})
                    if d.get("content") and first is None:
                        first = time.time() - t0
                    if obj.get("usage"):
                        usage = obj["usage"]
            else:
                resp = json.loads(r.read())
                usage = resp.get("usage")
                first = time.time() - t0
        total = time.time() - t0
        pt = (usage or {}).get("prompt_tokens", "?")
        print(f"[{label}] prompt_tokens={pt} first_token={first:.1f}s total={total:.1f}s "
              f"decode≈{((usage or {}).get('completion_tokens',1))/max(total-(first or 0),0.1):.0f}tok/s")
        return True
    except urllib.error.HTTPError as e:
        print(f"[{label}] HTTP {e.code}: {e.read()[:200]}")
        return False
    except Exception as e:
        print(f"[{label}] error: {e}")
        return False

fails = 0
for target, label in tiers:
    if not run(target, label):
        fails += 1
    time.sleep(2)  # 档位间隔，避免队列积压

print(f"\nlong-context: {'ALL PASS' if fails==0 else f'{fails} FAILED'}")
sys.exit(1 if fails else 0)