"""Loopback-only fixture. Logs request shape without headers or body contents."""
import json
import sys
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

log_path = Path(sys.argv[1])


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def respond(self):
        route = self.path if self.path in ("/v1/models", "/v1/responses") else "other"
        with log_path.open("a", encoding="utf-8") as output:
            output.write(json.dumps({
                "time": datetime.now(timezone.utc).isoformat(),
                "method": self.command, "route": route,
                "synthetic": True,
            }) + "\n")
        payload = {"error": {"message": "Synthetic acceptance endpoint", "type": "fixture"}}
        status = 501
        if self.command == "GET" and route == "/v1/models":
            status = 200
            payload = {"object": "list", "data": [{"id": "synthetic-model", "object": "model"}]}
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = respond
    do_POST = respond


HTTPServer(("127.0.0.1", 47861), Handler).serve_forever()
