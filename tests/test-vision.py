#!/usr/bin/env python3
"""test-vision.py — 视觉能力测试（qwen4exp 重建模型，经网关）
生成简单测试图（红底白十字），经 OpenAI SDK image_url 发送，验证模型识别。
"""
import base64, io, os, sys

BASE = os.environ.get("GATEWAY_URL", "http://127.0.0.1:4002")
env = {}
with open(os.path.join(os.path.dirname(__file__), "..", ".env")) as f:
    for line in f:
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1); env[k] = v
KEY = env.get("LITELLM_MASTER_KEY", "")

try:
    from openai import OpenAI
    from PIL import Image, ImageDraw
except ImportError as e:
    print(f"FAIL: 缺依赖 {e} (pip install openai pillow)"); sys.exit(1)

img = Image.new("RGB", (224, 224), "red")
d = ImageDraw.Draw(img)
d.rectangle([82, 32, 142, 192], fill="white")
d.rectangle([32, 82, 192, 142], fill="white")
buf = io.BytesIO(); img.save(buf, format="PNG")
b64 = base64.b64encode(buf.getvalue()).decode()

client = OpenAI(base_url=BASE + "/v1", api_key=KEY, timeout=180, max_retries=0)
try:
    r = client.chat.completions.create(
        model=os.environ.get("TEST_MODEL", "qwen4"),
        messages=[{"role": "user", "content": [
            {"type": "text", "text": "这张图的主色调是什么颜色？只回答颜色名"},
            {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{b64}"}}]}],
        max_tokens=64)
    reply = (r.choices[0].message.content or "").strip()
    if "红" in reply:
        print(f"PASS: vision recognized red ({reply[:40]})")
        sys.exit(0)
    else:
        print(f"FAIL: vision reply lacks 红: {reply[:80]}"); sys.exit(1)
except Exception as e:
    print(f"FAIL: vision error: {e}"); sys.exit(1)
