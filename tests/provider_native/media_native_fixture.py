#!/usr/bin/env python3
"""Local synthetic fixtures; never access a real provider."""
import argparse
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("--port-file", required=True)
ap.add_argument("--count-file", required=True)
args = ap.parse_args()
counts = {}
lock = threading.Lock()
count_file = Path(args.count_file)

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_):
        pass
    def reply(self, code, body=b"", headers=None):
        self.send_response(code)
        for k,v in (headers or {}).items():
            self.send_header(k,v)
        self.send_header("Content-Length",str(len(body)))
        self.send_header("Connection","close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection=True
    def record(self, key):
        with lock:
            counts[key]=counts.get(key,0)+1
            tmp=count_file.with_suffix(".tmp")
            tmp.write_text(json.dumps(counts))
            os.replace(tmp,count_file)
    def authorized(self, label):
        if self.headers.get("Authorization") != "Bearer fixture-not-a-real-key" or self.headers.get("Cookie") is not None:
            self.record("invalid-auth")
            self.reply(400)
            return False
        self.record(label)
        return True
    def do_POST(self):
        key=self.headers.get("Idempotency-Key","")
        label="POST "+self.path+" "+key
        if not self.authorized(label): return
        try:
            length=int(self.headers.get("Content-Length",0))
            data=json.loads(self.rfile.read(length))
            assert 0<length<=1024 and data=={"model":"fixture","prompt":"local fixture"}
            assert self.headers.get("Content-Type")=="application/json"
        except Exception:
            self.record("invalid-body")
            self.reply(400)
            return
        if self.path=="/v1/videos" and key=="swift-video":
            self.reply(200,b'{"id":"remote","status":"queued"}',{"Content-Type":"application/json"})
        elif self.path=="/v1/videos" and key=="swift-redirect":
            self.reply(302,headers={"Location":"/v1/videos"})
        elif self.path=="/v1/images/generations" and key=="swift-image":
            self.reply(200,b'{"data":[{"url":"/v1/media/fixture.png"}]}',{"Content-Type":"application/json"})
        else:
            self.reply(400)
    def do_GET(self):
        if not self.authorized("GET "+self.path): return
        if self.path=="/v1/videos/remote":
            self.reply(429,b"synthetic error body",{"Retry-After":"7200"})
        elif self.path=="/v1/media/fixture.png":
            self.reply(200,bytes([137,80,78,71,13,10,26,10,0]),{"Content-Type":"image/png"})
        else:
            self.reply(404)

server=ThreadingHTTPServer(("127.0.0.1",0),Handler)
Path(args.port_file).write_text(str(server.server_address[1]))
server.serve_forever()
