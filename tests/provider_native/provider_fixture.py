#!/usr/bin/env python3
"""Local-only HTTP fixture for native macOS regression. No credentials, no external traffic."""
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if not (0 < n <= 65536) or self.path != "/v1/chat/completions":
            self.reply(400, "application/json", b'{"error":"invalid fixture request"}')
            return
        body = json.loads(self.rfile.read(n))
        assert isinstance(body, dict)
        model = body.get("model")
        if self.headers.get("Authorization") or self.headers.get("Cookie") or "stream_options" in body:
            self.reply(422, "application/json", b'{"error":"unexpected auth or streaming options"}')
            return
        if body.get("stream") is not True or len(body.get("messages", [])) != 2:
            self.reply(422, "application/json", b'{"error":"unexpected payload"}')
            return
        with self.server.counter_lock:
            self.server.counts[model] = self.server.counts.get(model, 0) + 1
            self.server.count_file.write_text(json.dumps(self.server.counts, sort_keys=True))
        if model == "fixture-sse":
            payload = (
                'data: {"choices":[{"delta":{"content":"繁體中文"}}]}\n\n'
                'data: {"choices":[{"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7}}\n\n'
                'data: [DONE]\n\n'
            ).encode()
            self.reply(200, "text/event-stream", payload, estimated=True)
        elif model == "fixture-json":
            self.reply(200, "application/json", json.dumps({"choices":[{"message":{"content":"fixture JSON"}}],"usage":{"prompt_tokens":2,"completion_tokens":3,"total_tokens":5}}).encode())
        elif model == "fixture-truncated":
            self.reply(200, "text/event-stream", b'data: {"choices":[{"delta":{"content":"partial"}}]}\n\n')
        elif model == "fixture-400":
            self.reply(400, "application/json", b'{"error":"fixture 400"}')
        else:
            self.reply(404, "application/json", b'{"error":"model not found"}')

    def reply(self, status, content_type, raw, estimated=False):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        if estimated:
            self.send_header("X-Muse2api-Usage", "estimated")
        self.end_headers()
        try:
            for i in range(0, len(raw), 7):
                self.wfile.write(raw[i:i+7])
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

def main():
    from threading import Lock
    p = argparse.ArgumentParser()
    p.add_argument("--port-file", required=True, type=Path)
    p.add_argument("--count-file", required=True, type=Path)
    args = p.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    server.counts = {}
    server.counter_lock = Lock()
    server.count_file = args.count_file
    args.count_file.write_text("{}")
    args.port_file.write_text(str(server.server_port))
    server.serve_forever()

if __name__ == "__main__":
    main()
