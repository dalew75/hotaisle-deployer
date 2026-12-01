"""Fake HotAisle API for tests/gpu_sh_test.sh. Usage: python3 -I fake_api.py <dir>  (prints its port).

State lives in <dir>: list.json (reply to the VM list), list.code (optional HTTP status for it), available.json
(raw reply to virtual_machines/available/), requests.log ("METHOD path"), posts.log (POST bodies, one per line).
DELETE removes the VM from list.json and answers 204."""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

D = sys.argv[1]


def rd(name, default=""):
    try:
        with open(os.path.join(D, name)) as f:
            return f.read()
    except OSError:
        return default


def app(name, text):
    with open(os.path.join(D, name), "a") as f:
        f.write(text + "\n")


class H(BaseHTTPRequestHandler):
    def reply(self, code, body=""):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if code != 204:
            self.wfile.write(data)

    def do_GET(self):
        app("requests.log", "GET " + self.path)
        if self.path.rstrip("/").endswith("/available"):
            self.reply(200, rd("available.json", "null"))
        elif self.path.rstrip("/").endswith("/virtual_machines"):
            self.reply(int(rd("list.code", "200").strip()), rd("list.json", "[]"))
        else:
            self.reply(404, "{}")

    def do_POST(self):
        app("requests.log", "POST " + self.path)
        n = int(self.headers.get("Content-Length", 0))
        app("posts.log", self.rfile.read(n).decode().replace("\n", " "))
        self.reply(200, "{}")

    def do_DELETE(self):
        app("requests.log", "DELETE " + self.path)
        name = self.path.rstrip("/").rsplit("/", 1)[-1]
        vms = [v for v in json.loads(rd("list.json", "[]")) if v.get("name") != name]
        with open(os.path.join(D, "list.json"), "w") as f:
            json.dump(vms, f)
        self.reply(204)

    def log_message(self, *a):
        pass


srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
