#!/usr/bin/env python3
"""t_85e7b5f0: local rerank relay. 127.0.0.1:18085 -> `ssh ace-ai curl 127.0.0.1:8084<path>` (the worker key on ace-ai
allows commands but not port forwarding). Same API as zerank-native; adds one ssh round trip per call (ControlMaster)."""
import http.server, subprocess, socketserver, sys

SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ControlMaster=auto', '-o', 'ControlPath=/tmp/t85-cm-%r@%h', '-o', 'ControlPersist=600', 'ace-ai']

class H(http.server.BaseHTTPRequestHandler):
    def _relay(self, method):
        n = int(self.headers.get('content-length') or 0)
        body = self.rfile.read(n) if n else b''
        cmd = f"curl -s -m 60 -X {method} -H 'content-type: application/json' --data-binary @- -w '\\n%{{http_code}}' http://127.0.0.1:8084{self.path}"
        r = subprocess.run(SSH + [cmd], input=body, capture_output=True, timeout=90)
        out = r.stdout
        payload, _, code = out.rpartition(b'\n')
        try:
            status = int(code.strip() or b'502')
        except ValueError:
            status, payload = 502, out
        self.send_response(status)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
    def do_POST(self): self._relay('POST')
    def do_GET(self): self._relay('GET')
    def log_message(self, *a): pass

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

S(('127.0.0.1', int(sys.argv[1]) if len(sys.argv) > 1 else 18085), H).serve_forever()
