#!/usr/bin/env python3
"""Local synthetic fixtures; never access a real provider."""
import argparse
import base64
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

# Original generated 1x1 PNG and silent 32x32 MP4, not real provider data.
PNG_RESULT = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6bsPAAJrAZJVXzQ1AAAAAElFTkSuQmCC")
MP4_RESULT = base64.b64decode("AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAAA2Btb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAACWAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACi3RyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAACWAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAIAAAACAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAAlgAAAAAAAEAAAAAAgNtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAACgAAAAYAFXEAAAAAAAtaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAGubWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABbnN0YmwAAADqc3RzZAAAAAAAAAABAAAA2m1wNHYAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAIAAgAEgAAABIAAAAAAAAAAETTGF2YzYxLjE5LjEwMSBtcGVnNAAAAAAAAAAAAAAAAAAY//8AAABgZXNkcwAAAAADgICATwABAASAgIBBIBEAAAAAAw1AAAAC6gWAgIAvAAABsAEAAAG1iRMAAAEAAAABIADEjYgALQEEBBRDAAABskxhdmM2MS4xOS4xMDEGgICAAQIAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAMNQAAAAuoAAAAYc3R0cwAAAAAAAAABAAAAAwAACAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAABxzdHNjAAAAAAAAAAEAAAABAAAAAwAAAAEAAAAgc3RzegAAAAAAAAAAAAAAAwAAACIAAAALAAAACwAAABRzdGNvAAAAAAAAAAEAAAOMAAAAYXVkdGEAAABZbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2MS43LjEwMwAAAAhmcmVlAAAAQG1kYXQAAAGzABAHAAABthGBxlm2DmCXG237AADDRlm2DmCXG237AAABtlPAzgAAw28AAAG2VYDOAADDbw==")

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
            raw=self.rfile.read(length)
            if key.startswith("coord-"):
                self.coordinator(key, raw)
                return
            data=json.loads(raw)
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
    def coordinator(self, key, raw):
        mime=self.headers.get("Content-Type","")
        if key=="coord-edit":
            assert self.path=="/v1/images/edits" and mime.startswith("multipart/form-data; boundary=")
            assert b'name="image"; filename="reference-1.png"' in raw
            assert b'name="async"\r\n\r\ntrue' in raw
            assert b'name="size"\r\n\r\n16:9' in raw
            assert bytes([137,80,78,71,13,10,26,10]) in raw
            data={"id":"edit-remote","status":"queued"}
        else:
            assert mime=="application/json"
            payload=json.loads(raw)
            assert payload["model"]=="fixture" and payload["prompt"]=="local fixture"
            if key in ("coord-image","coord-host"):
                assert self.path=="/v1/images/generations" and payload["size"]=="16:9" and payload["response_format"]=="url"
                data={"data":[{"url":"/v1/media/fixture.png"}]}
            elif key=="coord-async":
                assert self.path=="/v1/images/tasks" and payload["size"]=="16:9"
                data={"id":"async-remote","status":"queued"}
            elif key in ("coord-video","coord-frame","coord-uncertain"):
                assert self.path=="/v1/videos" and payload["duration"]==6 and payload["aspect_ratio"]=="16:9"
                if key=="coord-frame":
                    assert payload["images"]==[{"url":"data:image/png;base64,iVBORw0KGgoA"}]
                    data={"id":"frame-remote","status":"completed","result":{"url":"/v1/media/fixture.mp4"}}
                elif key=="coord-uncertain":
                    self.reply(429,headers={"Retry-After":"7200"})
                    return
                else:
                    assert "images" not in payload
                    data={"id":"coord-video-remote","status":"queued"}
            else:
                raise ValueError("unexpected coordinator case")
        self.reply(200,json.dumps(data).encode(),{"Content-Type":"application/json"})
    def do_GET(self):
        if not self.authorized("GET "+self.path): return
        if self.path=="/v1/videos/remote":
            self.reply(429,b"synthetic error body",{"Retry-After":"7200"})
        elif self.path=="/v1/videos/coord-video-remote":
            if counts.get("GET "+self.path)==1:
                self.reply(429,headers={"Retry-After":"7200"})
            else:
                self.reply(200,b'{"id":"coord-video-remote","status":"completed"}',{"Content-Type":"application/json"})
        elif self.path=="/v1/images/tasks/edit-remote":
            self.reply(200,b'{"id":"edit-remote","status":"completed","url":"/v1/media/fixture.png"}',{"Content-Type":"application/json"})
        elif self.path=="/v1/videos/coord-video-remote/content":
            self.reply(200,MP4_RESULT,{"Content-Type":"video/mp4"})
        elif self.path=="/v1/media/fixture.png":
            self.reply(200,PNG_RESULT,{"Content-Type":"image/png"})
        elif self.path=="/v1/media/large.mp4":
            # Transport stress fixture, not a valid playable video. The MP4
            # prefix is genuine synthetic bytes; filler tests multi-chunk copy.
            if self.headers.get("Accept-Encoding") != "identity":
                self.record("invalid-encoding")
                self.reply(400)
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            def chunk(data):
                self.wfile.write(("%x\r\n" % len(data)).encode()+data+b"\r\n")
            chunk(MP4_RESULT[:5])
            chunk(MP4_RESULT[5:])
            remaining=4*1024*1024-len(MP4_RESULT)
            while remaining:
                size=min(32768,remaining)
                chunk(bytes([0xa5])*size)
                remaining-=size
            self.wfile.write(b"0\r\n\r\n")
            self.close_connection=True
        elif self.path=="/v1/media/oversized.png":
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(16*1024*1024+1))
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection=True
        elif self.path in ("/v1/media/partial.png", "/v1/media/range.png", "/v1/media/truncated.png"):
            # Intentionally wrong wire framing, with a valid PNG body prefix.
            if self.headers.get("Accept-Encoding") != "identity":
                self.record("invalid-encoding")
                self.reply(400)
                return
            if self.path.endswith("/truncated.png"):
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Content-Length", str(len(PNG_RESULT)+100))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(PNG_RESULT)
                self.close_connection=True
            else:
                self.reply(206 if self.path.endswith("/partial.png") else 200, PNG_RESULT,
                           {"Content-Type":"image/png", "Content-Range":f"bytes 0-{len(PNG_RESULT)-1}/{len(PNG_RESULT)+100}"})
        else:
            self.reply(404)

server=ThreadingHTTPServer(("127.0.0.1",0),Handler)
Path(args.port_file).write_text(str(server.server_address[1]))
server.serve_forever()
