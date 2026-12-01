#!/usr/bin/env python3
"""
Minimal mock server for DreamHost API v1 DNS endpoints.
Simulates zone discovery, TXT record create/delete, and task polling.

Endpoints:
  GET  /v1/dns/{domain}          - returns domain_not_found unless domain is in ZONES
  POST /v1/dns/{domain}          - creates a TXT record, returns taskId
  DELETE /v1/dns/{domain}        - deletes a TXT record, returns taskId
  GET  /v1/tasks/{taskId}        - returns "success" after one poll
"""
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

PORT = 4010
ZONES = {"example.com"}  # zones this mock "owns"

records = {}   # zone -> list of {name, type, value}
tasks = {}     # taskId -> {"status": ..., "polled": int}
task_counter = [1000]


def next_task():
    task_counter[0] += 1
    tid = str(task_counter[0])
    tasks[tid] = {"status": "scheduled", "polled": 0}
    return tid


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f"  {self.command} {self.path} -> {args[1]}", file=sys.stderr)

    def send_json(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        return json.loads(self.rfile.read(length)) if length else {}

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path

        # GET /v1/tasks/{taskId}
        m = re.match(r"^/v1/tasks/(\w+)$", path)
        if m:
            tid = m.group(1)
            if tid not in tasks:
                return self.send_json(404, {"code": "task_not_found",
                                            "message": "The task was not found.",
                                            "correlationId": "mock"})
            t = tasks[tid]
            t["polled"] += 1
            # Return success on the second poll so the plugin doesn't time out
            status = "success" if t["polled"] >= 2 else "scheduled"
            return self.send_json(200, {"taskId": tid, "status": status,
                                        "createdAt": "2026-01-01T00:00:00.000Z",
                                        "completedAt": None if status == "scheduled" else "2026-01-01T00:00:05.000Z"})

        # GET /v1/dns/{domain}
        m = re.match(r"^/v1/dns/([^?]+)", path)
        if m:
            domain = m.group(1).rstrip("/")
            qs = parse_qs(parsed.query)
            if domain not in ZONES:
                return self.send_json(404, {"code": "domain_not_found",
                                            "message": "The domain was not found.",
                                            "correlationId": "mock"})
            name_filter = qs.get("name", [None])[0]
            type_filter = qs.get("type", [None])[0]
            recs = records.get(domain, [])
            if name_filter:
                recs = [r for r in recs if r["name"] == name_filter]
            if type_filter:
                recs = [r for r in recs if r["type"] == type_filter]
            return self.send_json(200, {"data": recs})

        self.send_json(404, {"code": "not_found", "message": "Not found.", "correlationId": "mock"})

    def do_POST(self):
        m = re.match(r"^/v1/dns/([^?/]+)$", self.path)
        if not m:
            return self.send_json(404, {"code": "not_found", "message": "Not found.", "correlationId": "mock"})
        domain = m.group(1)
        if domain not in ZONES:
            return self.send_json(404, {"code": "domain_not_found",
                                        "message": "The domain was not found.",
                                        "correlationId": "mock"})
        body = self.read_body()
        for rec in body.get("records", []):
            name = rec.get("name", "@")
            rtype = rec.get("type", "TXT")
            content = rec.get("fields", {}).get("content", "")
            value = content  # canonical value is raw content, no surrounding quotes
            records.setdefault(domain, []).append({
                "name": name, "type": rtype, "value": value,
                "domain": f"{name}.{domain}" if name != "@" else domain,
                "isProtected": False, "managedBy": None,
                "fields": {"content": content}
            })
            print(f"  + record: {name} TXT {value!r} in {domain}", file=sys.stderr)
        tid = next_task()
        self.send_response(202)
        self.send_header("Content-Type", "application/json")
        self.send_header("Location", f"/v1/tasks/{tid}")
        body_data = json.dumps({"taskId": tid, "status": "scheduled",
                                "createdAt": "2026-01-01T00:00:00.000Z", "completedAt": None}).encode()
        self.send_header("Content-Length", str(len(body_data)))
        self.end_headers()
        self.wfile.write(body_data)

    def do_DELETE(self):
        m = re.match(r"^/v1/dns/([^?/]+)$", self.path)
        if not m:
            return self.send_json(404, {"code": "not_found", "message": "Not found.", "correlationId": "mock"})
        domain = m.group(1)
        if domain not in ZONES:
            return self.send_json(404, {"code": "domain_not_found",
                                        "message": "The domain was not found.",
                                        "correlationId": "mock"})
        body = self.read_body()
        criteria = body.get("record", {})
        before = len(records.get(domain, []))
        records[domain] = [
            r for r in records.get(domain, [])
            if not (r["name"] == criteria.get("name") and
                    r["type"] == criteria.get("type") and
                    r["value"] == criteria.get("value"))
        ]
        after = len(records.get(domain, []))
        if before == after:
            return self.send_json(404, {"code": "dns_record_not_found",
                                        "message": "The DNS record was not found.",
                                        "correlationId": "mock"})
        print(f"  - record: {criteria.get('name')} TXT {criteria.get('value')!r} from {domain}", file=sys.stderr)
        tid = next_task()
        self.send_response(202)
        self.send_header("Content-Type", "application/json")
        self.send_header("Location", f"/v1/tasks/{tid}")
        body_data = json.dumps({"taskId": tid, "status": "scheduled",
                                "createdAt": "2026-01-01T00:00:00.000Z", "completedAt": None}).encode()
        self.send_header("Content-Length", str(len(body_data)))
        self.end_headers()
        self.wfile.write(body_data)


if __name__ == "__main__":
    server = HTTPServer(("127.0.0.1", PORT), Handler)
    print(f"DreamHost mock server listening on http://127.0.0.1:{PORT}", file=sys.stderr)
    print(f"Zones: {ZONES}", file=sys.stderr)
    server.serve_forever()
