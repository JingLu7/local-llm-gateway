#!/usr/bin/env python3
"""mock-server.py — 模拟推理服务（不依赖 GPU/Ollama）
用于 Cloudflare Tunnel 超时行为与 SSE 兼容性验证。

模拟能力（--scenario）:
  prefill-60/120/180/300/600   首 token 前静默 N 秒，然后正常流式输出
  heartbeat-on / heartbeat-off 流式期间是否发送 SSE 注释心跳(: keepalive)
  error-401/403/429/500        返回对应 HTTP 错误
  upstream-drop                响应头后中断连接
  client-cancel                正常流式（配合客户端取消测试）
  concurrent                   正常流式（配合并发测试）
  incomplete-sse               发送不完整 SSE 块后断开
  tool-calls                   返回 tool_calls 流式数据

端点: POST /v1/chat/completions（OpenAI 兼容），GET /health
"""
import argparse, json, random, string, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCENARIO = "client-cancel"
HEARTBEAT = False
PREFILL_SECS = 0   # 精确首 token 前静默秒数（独立于 scenario，审核意见 P0-2）
WORD_COUNT = 56    # 流式输出词数（超时测试可调小以隔离 prefill 延迟）

def sse(obj):
    return f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()

def chunk(delta, finish=None):
    return {"id": "chatcmpl-mock", "object": "chat.completion.chunk",
            "created": int(time.time()), "model": "mock-model",
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write(f"[mock] {self.address_string()} {fmt%args}\n")

    def do_GET(self):
        if self.path == "/health":
            body = b'{"status":"ok"}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length) if length else b""
        try:
            req = json.loads(body or b"{}")
        except Exception:
            req = {}
        sc = SCENARIO

        # 错误类：立即返回状态码
        if sc.startswith("error-"):
            code = int(sc.split("-")[1])
            msg = {401: "invalid api key", 403: "forbidden",
                   429: "rate limit exceeded", 500: "internal error"}[code]
            payload = json.dumps({"error": {"message": msg, "type": "mock_error"}}).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        # 静默 prefill 类（scenario 指定）
        if sc.startswith("prefill-"):
            secs = int(sc.split("-")[1])
            time.sleep(secs)   # 首 token 前完全静默

        # 精确 prefill 控制（--prefill-secs，审核意见 P0-2：真实控制延迟而非仅改标签）
        if PREFILL_SECS > 0:
            sys.stderr.write(f"[mock] prefill silence {PREFILL_SECS}s start={time.time():.3f}\n")
            time.sleep(PREFILL_SECS)
            sys.stderr.write(f"[mock] prefill silence end={time.time():.3f}\n")

        # 开始 SSE 流
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def send_chunk(data: bytes):
            self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
            self.wfile.flush()

        try:
            if sc == "upstream-drop":
                send_chunk(sse(chunk({"role": "assistant", "content": "start"})))
                time.sleep(1)
                self.wfile.close()   # 上游中断
                return

            if sc == "incomplete-sse":
                send_chunk(b'data: {"id": "x", "cho')   # 不完整 JSON
                self.wfile.close()
                return

            # 正常/心跳/工具流
            is_tool = sc == "tool-calls"
            if is_tool:
                send_chunk(sse(chunk({"role": "assistant", "tool_calls": [
                    {"index": 0, "id": "call_mock1", "type": "function",
                     "function": {"name": "get_weather", "arguments": ""}}]})))
                for piece in ['{"city": "Bei', 'jing"}']:
                    time.sleep(0.3)
                    send_chunk(sse(chunk({"tool_calls": [
                        {"index": 0, "function": {"arguments": piece}}]})))
                send_chunk(sse(chunk({}, finish="tool_calls")))
            else:
                base = ["这是", "一个", "模拟", "流式", "输出", "测试", "。"]
                words = (base * ((WORD_COUNT // len(base)) + 1))[:WORD_COUNT]
                for i, w in enumerate(words):
                    if self.client_cancelled():
                        return
                    send_chunk(sse(chunk({"content": w})))
                    if HEARTBEAT and i % 3 == 2:
                        send_chunk(b": keepalive\n\n")   # SSE 注释心跳
                    time.sleep(0.2)
            send_chunk(b"data: [DONE]\n\n")
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            sys.stderr.write("[mock] client disconnected\n")

    def client_cancelled(self):
        # 粗略检测：对非阻塞 socket 做 peek
        try:
            import socket
            self.connection.setblocking(False)
            data = self.connection.recv(1, socket.MSG_PEEK)
            self.connection.setblocking(True)
            return data == b""
        except (BlockingIOError, InterruptedError):
            return False
        except Exception:
            return False

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--scenario", default="client-cancel")
    ap.add_argument("--heartbeat", action="store_true")
    ap.add_argument("--prefill-secs", type=float, default=0,
                    help="首 token 前精确静默秒数（独立于 scenario）")
    ap.add_argument("--words", type=int, default=56,
                    help="流式输出词数（超时测试设小以隔离 prefill）")
    ap.add_argument("--port", type=int, default=4001)
    args = ap.parse_args()
    SCENARIO = args.scenario
    HEARTBEAT = args.heartbeat
    PREFILL_SECS = args.prefill_secs
    WORD_COUNT = args.words
    srv = ThreadingHTTPServer(("0.0.0.0", args.port), H)
    sys.stderr.write(f"[mock] scenario={SCENARIO} heartbeat={HEARTBEAT} prefill_secs={PREFILL_SECS} words={WORD_COUNT} port={args.port}\n")
    srv.serve_forever()