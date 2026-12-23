#!/usr/bin/env python3
"""dev-accel GitHub streaming proxy (self-hostable, stdlib only).

Contract
--------
  GET|HEAD|POST /gh/<https://github.com/...>     (explicit URL form)
  GET|HEAD|POST /gh/<owner>/<repo>/...            (short form -> https://github.com/...)
  GET            /healthz                          -> "ok\n"

Rules
-----
* Upstream scheme is forced to https; host must be in the allowlist
  (github.com / codeload / raw / objects / gist / *.githubusercontent.com).
  Anything else -> 403 (no DNS lookup, no outbound request).
* Redirects are followed internally (max 5) and only to allowlisted hosts.
* Streaming pass-through in 64 KiB chunks; no buffering to disk; no cache.
* Request headers forwarded: User-Agent, Range, If-*, Accept (plus Content-Type
  for POST). Authorization / Cookie / Host are never forwarded.
* Upstream connection errors -> 503 "[gateway:upstream-error] ...".

Environment overrides (all optional; defaults preserve original behavior):
  PORT            listen port (default 8080)
  ALLOWED_HOSTS   comma-separated extra exact hosts to allow (merged with defaults)
  ALLOWED_SUFFIXES comma-separated extra host suffixes to allow (merged with defaults)
"""
import http.client
import os
import socket
import ssl
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urljoin, urlsplit

PORT = int(os.environ.get("PORT", "8080"))
CHUNK = 64 * 1024
CONNECT_TIMEOUT = 15
READ_TIMEOUT = 90
MAX_REDIRECTS = 5
MAX_POST_BODY = 16 * 1024 * 1024
UPSTREAM_UA = "dev-accel-gh-proxy/0.1"

DEFAULT_ALLOWED_HOSTS = {
    "github.com",
    "codeload.github.com",
    "raw.githubusercontent.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "gist.github.com",
    "gist.githubusercontent.com",
}
DEFAULT_ALLOWED_SUFFIXES = (".githubusercontent.com",)


def _env_set(name, default):
    raw = os.environ.get(name)
    if not raw:
        return set(default)
    return {h.strip().lower() for h in raw.split(",") if h.strip()}


# Merge env-provided allowlist entries with the built-in defaults (backward compatible).
ALLOWED_HOSTS = DEFAULT_ALLOWED_HOSTS | _env_set("ALLOWED_HOSTS", set())
ALLOWED_SUFFIXES = tuple(sorted(DEFAULT_ALLOWED_SUFFIXES | _env_set("ALLOWED_SUFFIXES", set())))

SSL_CTX = ssl.create_default_context()

FORWARD_REQ_HEADERS = (
    "Range",
    "If-None-Match",
    "If-Modified-Since",
    "If-Range",
    "Accept",
)
FORWARD_RESP_HEADERS = (
    "Content-Type",
    "Content-Length",
    "Content-Range",
    "Accept-Ranges",
    "Last-Modified",
    "ETag",
    "Cache-Control",
)


def host_allowed(host: str) -> bool:
    h = (host or "").lower().rstrip(".")
    if h in ALLOWED_HOSTS:
        return True
    return any(h.endswith(s) for s in ALLOWED_SUFFIXES)


def parse_target(rest: str):
    """Return (host, path, query) or None if the target is not allowed."""
    if rest.startswith("https://") or rest.startswith("http://"):
        u = urlsplit(rest)
        scheme, netloc, path, query = u.scheme, u.netloc, u.path or "/", u.query
    else:
        u = urlsplit("https://github.com/" + rest)
        scheme, netloc, path, query = "https", u.netloc, u.path, u.query
    if scheme != "https":
        return None
    if "@" in netloc or ":" in netloc:
        return None
    if not host_allowed(netloc):
        return None
    return netloc.lower(), path or "/", query


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "dev-accel-proxy"
    sys_version = ""

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s %s\n" % (
            time.strftime("%Y-%m-%dT%H:%M:%S"), self.address_string(), fmt % args))
        sys.stderr.flush()

    # ---- method entry points ----
    def do_GET(self):
        self._handle("GET")

    def do_HEAD(self):
        self._handle("HEAD")

    def do_POST(self):
        self._handle("POST")

    def do_CONNECT(self):
        self._send_plain(405, "method not allowed\n")

    def do_PUT(self):
        self._send_plain(405, "method not allowed\n")

    def do_DELETE(self):
        self._send_plain(405, "method not allowed\n")

    # ---- helpers ----
    def _send_plain(self, code, text):
        body = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(body)
            except OSError:
                pass

    def _handle(self, method: str):
        if self.path == "/healthz":
            return self._send_plain(200, "ok\n")
        if not self.path.startswith("/gh/"):
            return self._send_plain(404, "not found\n")

        rest = self.path[4:]
        target = parse_target(rest)
        if target is None:
            return self._send_plain(403, "forbidden target: only github.com / *.githubusercontent.com\n")
        if method not in ("GET", "HEAD", "POST"):
            return self._send_plain(405, "method not allowed\n")

        body = b""
        if method == "POST":
            cl = self.headers.get("Content-Length")
            if cl is None or not cl.isdigit():
                return self._send_plain(411, "length required\n")
            n = int(cl)
            if n > MAX_POST_BODY:
                return self._send_plain(413, "payload too large\n")
            body = self.rfile.read(n) if n else b""

        host, path, query = target

        # Build upstream request headers (never forward Authorization / Cookie / Host)
        req_headers = {"User-Agent": self.headers.get("User-Agent", UPSTREAM_UA),
                       "Accept-Encoding": "identity"}
        for h in FORWARD_REQ_HEADERS:
            v = self.headers.get(h)
            if v:
                req_headers[h] = v
        if method == "POST":
            req_headers["Content-Type"] = self.headers.get("Content-Type", "application/octet-stream")
            req_headers["Content-Length"] = str(len(body))

        # Follow redirects internally (allowlisted hosts only)
        hops = 0
        cur_method = method
        cur_body = body
        conn = None
        resp = None
        try:
            while True:
                conn = http.client.HTTPSConnection(host, 443, timeout=CONNECT_TIMEOUT, context=SSL_CTX)
                conn.connect()
                conn.sock.settimeout(READ_TIMEOUT)
                full_path = path + (("?" + query) if query else "")
                hdrs = dict(req_headers)
                if cur_method != "POST":
                    hdrs.pop("Content-Length", None)
                    hdrs.pop("Content-Type", None)
                conn.request(cur_method, full_path, body=(cur_body if cur_method == "POST" else None),
                             headers=hdrs)
                resp = conn.getresponse()
                if resp.status in (301, 302, 303, 307, 308) and hops < MAX_REDIRECTS:
                    loc = resp.getheader("Location")
                    resp.read()
                    conn.close()
                    conn = None
                    if not loc:
                        break
                    nxt = urlsplit(urljoin("https://%s%s" % (host, full_path), loc))
                    if nxt.scheme != "https" or not host_allowed(nxt.netloc):
                        return self._send_plain(403, "forbidden redirect target\n")
                    host, path, query = nxt.netloc.lower(), nxt.path or "/", nxt.query
                    hops += 1
                    if resp.status in (301, 302, 303) and cur_method == "POST":
                        cur_method = "GET"
                        cur_body = b""
                    continue
                break

            if resp is None:
                return self._send_plain(503, "[gateway:upstream-error] empty upstream response\n")

            # ---- relay response ----
            self.send_response(resp.status)
            length = resp.getheader("Content-Length")
            for h in FORWARD_RESP_HEADERS:
                v = resp.getheader(h)
                if v is not None:
                    self.send_header(h, v)
            self.send_header("X-Content-Type-Options", "nosniff")
            if length is None and cur_method != "HEAD" and resp.status not in (204, 304):
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()

            if cur_method != "HEAD" and resp.status not in (204, 304):
                try:
                    while True:
                        chunk = resp.read(CHUNK)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError, socket.timeout):
                    self.close_connection = True
        except (OSError, http.client.HTTPException, ssl.SSLError) as exc:
            self.log_message("upstream error for %s: %s", self.path, exc)
            try:
                self._send_plain(503, "[gateway:upstream-error] upstream connect failed\n")
            except OSError:
                pass
        finally:
            try:
                if resp is not None:
                    resp.close()
                if conn is not None:
                    conn.close()
            except Exception:
                pass


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    srv = Server(("0.0.0.0", PORT), ProxyHandler)
    sys.stderr.write("dev-accel proxy listening on :%d\n" % PORT)
    sys.stderr.flush()
    srv.serve_forever()
