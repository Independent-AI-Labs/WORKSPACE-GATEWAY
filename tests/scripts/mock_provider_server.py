#!/usr/bin/env python3
"""Tiny simulated-provider HTTP server for testing opencode-provider-login.sh.

This is a test fixture, not project runtime code. It exposes the three endpoints
used by the client OAuth flow and records the last User-Agent it received.
"""
import http.server
import json
import socket
import sys
import threading

PORT_FILE = sys.argv[1]
LOG_FILE = sys.argv[2]
lock = threading.Lock()
last_user_agent = ""


def log(msg):
    with open(LOG_FILE, "a") as f:
        f.write(msg + "\n")


def oc2(provider_id):
    return {
        "config_version": 2,
        "plugin_id": "workspace-gateway-oc2-auth",
        "plugin_entry": {
            "package": "workspace-gateway-oc2-auth",
            "options": {"provider": provider_id, "gateway": "http://gateway"},
        },
    }


class Handler(http.server.BaseHTTPRequestHandler):
    def _send_json(self, body, status=200):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _capture_ua(self):
        global last_user_agent
        ua = self.headers.get("User-Agent", "")
        with lock:
            last_user_agent = ua
        log(f"{self.command} {self.path} UA={ua}")

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        if length:
            return self.rfile.read(length)
        return b""

    def do_GET(self):
        self._capture_ua()
        if self.path == "/gateway/providers":
            self._send_json([
                {"id": "test-oauth", "auth_type": "oauth"},
                {"id": "test-api-key", "auth_type": "api_key"},
                {"id": "test-client-oauth", "auth_type": "passthrough"},
                {"id": "test-grok-client-oauth", "auth_type": "passthrough"},
            ])
            return
        if self.path.startswith("/gateway/providers/test-grok-client-oauth/opencode"):
            self._send_json({
                "provider_id": "test-grok-client-oauth",
                "provider": {
                    "name": "Test Grok Client OAuth",
                    "npm": "@ai-sdk/xai",
                    "options": {"baseURL": "http://gateway/grok"},
                    "models": {"grok-4.5": {"name": "Grok 4.5"}},
                },
                "auth_type": "passthrough",
                "auth_methods": [
                    {
                        "id": "grok-client-oauth",
                        "flow": "client_oauth",
                        "label": "xAI Grok OAuth (SuperGrok Subscription)",
                        "engine": "grok",
                    }
                ],
                "oc2": oc2("test-grok-client-oauth"),
            })
            return
        if self.path.startswith("/gateway/providers/test-client-oauth/opencode"):
            self._send_json({
                "provider_id": "test-client-oauth",
                "provider": {
                    "name": "Test Client OAuth",
                    "npm": "@ai-sdk/anthropic",
                    "options": {"baseURL": "http://gateway/anthropic-coding-plan/v1"},
                    "models": {"m1": {"name": "M1"}},
                },
                "auth_type": "passthrough",
                "auth_methods": [
                    {
                        "id": "anthropic-plan-client-oauth",
                        "flow": "client_oauth",
                        "label": "Claude Pro/Max",
                    }
                ],
                "oc2": oc2("test-client-oauth"),
            })
            return
        if self.path.startswith("/gateway/providers/test-oauth/opencode"):
            self._send_json({
                "provider_id": "test-oauth",
                "provider": {
                    "name": "Test OAuth",
                    "npm": "test-oauth",
                    "options": {"baseURL": "http://gateway/test"},
                    "models": {"m1": {"name": "M1"}},
                },
                "auth_type": "oauth",
                "auth_route": "/gateway/providers/test-oauth/auth",
                "auth_methods": [
                    {
                        "id": "test-headless",
                        "flow": "device_authorization",
                        "route": "/gateway/providers/test-oauth/auth",
                    }
                ],
                "oc2": oc2("test-oauth"),
            })
            return
        if self.path.startswith("/gateway/providers/test-browser-only/opencode"):
            self._send_json({
                "provider_id": "test-browser-only",
                "provider": {
                    "name": "Test Browser Only",
                    "npm": "test-browser-only",
                    "options": {"baseURL": "http://gateway/test"},
                    "models": {"m1": {"name": "M1"}},
                },
                "auth_type": "oauth",
                "auth_route": "/test/auth",
                "auth_methods": [
                    {
                        "id": "test-browser",
                        "flow": "authorization_code_pkce",
                        "route": "/test/auth",
                    }
                ],
                "oc2": oc2("test-browser-only"),
            })
            return
        if self.path.startswith("/gateway/providers/test-api-key/opencode"):
            self._send_json({
                "provider_id": "test-api-key",
                "provider": {
                    "name": "Test API Key",
                    "npm": "test-api-key",
                    "options": {"baseURL": "http://gateway/test"},
                    "models": {"m1": {"name": "M1"}},
                },
                "auth_type": "api_key",
                "oc2": oc2("test-api-key"),
            })
            return
        self._send_json({"error": "not found"}, 404)

    def do_POST(self):
        self._capture_ua()
        body = self._read_body()
        log(f"  body={body.decode('utf-8', errors='replace')}")
        if self.path == "/gateway/providers/sync":
            self._send_json({"ok": True, "status": "sync already in progress"}, status=202)
            return
        if self.path.startswith("/gateway/providers/test-oauth/auth/device"):
            if self.path.endswith("/poll"):
                self._send_json({"access_token": "test-access-token"})
            else:
                self._send_json({
                    "user_code": "TESTCODE",
                    "device_code": "DEVCODE",
                    "verification_uri_complete": "http://example.com/verify",
                    "interval": 1,
                    "expires_in": 300,
                })
            return
        self._send_json({"error": "not found"}, 404)

    def log_message(self, fmt, *args):
        pass


# Bind to an ephemeral port and write it out.
sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
sock.bind(("127.0.0.1", 0))
port = sock.getsockname()[1]
sock.close()

with open(PORT_FILE, "w") as f:
    f.write(str(port))

with http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler) as httpd:
    httpd.serve_forever()
