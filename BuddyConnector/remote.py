"""Opt-in Buddy Notes phone and OAuth MCP service. Listens only on 127.0.0.1."""
from __future__ import annotations

import argparse
from collections import defaultdict, deque
import json
import logging
import os
from pathlib import Path
import re
import socket
import sqlite3
import sys
import time
from urllib.parse import urlsplit

from mcp.server import MCPServer
from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.transport_security import RequestBodyLimitMiddleware, TransportSecuritySettings
from pydantic import AnyHttpUrl
from starlette.datastructures import Headers, MutableHeaders
from starlette.exceptions import HTTPException
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route
from starlette.concurrency import run_in_threadpool

import buddy
import store
from remote_oauth import OAuth, valid_redirect
from remote_store import Problem, Service, clear_phone, require_device

LOOPBACK = "127.0.0.1"
DEFAULT_DB = Path.home() / "Library/Application Support/BuddyNotesConnector/remote.sqlite3"
TOO_LARGE = b'{"error":"body_too_large"}'
DEVICE_POSTS = ("pair", "code", "sync", "revoke", "disconnect")
TOOL_SCOPES = {
    "list_meetings": "mcp", "list_meeting_updates": "mcp", "search_meetings": "mcp",
    "get_summary": "read_summaries", "get_transcript": "read_transcripts",
    "get_follow_ups": "read_transcripts", "list_actions": "read_actions",
    "update_action_status": "update_action_status",
}


class RemoteSession(store.Session):
    """Bind the audited Session checks to this HTTP request, never a global grant."""
    def __init__(self, path):
        self.path = path
        self.advertised = set(store.SCOPES)

    def client_version(self, db, meeting_id, action_id, version):
        row = db.execute("SELECT offset FROM version_offsets WHERE meeting_id=? AND action_id=?",
                         (meeting_id, action_id)).fetchone()
        result = version + (row[0] if row else 0)
        if result > store.MAX_VERSION:
            raise store.Rejected("Action version limit reached.")
        return result

    @property
    def grant_id(self):
        token = get_access_token()
        if not token or not token.claims or not token.claims.get("grant_id"):
            raise store.Rejected(store.DENIED)
        return token.claims["grant_id"]


class ScopedServer(MCPServer):
    async def list_tools(self):
        token = get_access_token()
        if not token:
            return []
        return [tool for tool in await super().list_tools() if TOOL_SCOPES.get(tool.name) in token.scopes]


def checked_origin(origin: str) -> str:
    try:
        url = urlsplit(origin)
        if (not origin.isascii() or str(AnyHttpUrl(origin)) != origin + "/"
                or not url.hostname or url.username is not None or url.password is not None
                or url.path or url.query or url.fragment or any(c in origin for c in "?#\\")
                or url.scheme != "https" and not (url.scheme == "http" and url.hostname in
                                                   {"localhost", LOOPBACK, "::1"})):
            raise ValueError
        return origin
    except ValueError:
        raise store.Rejected("Use an HTTPS origin with no trailing slash, path, query or credentials. "
                             "Plain HTTP is only available on loopback.") from None


def bearer(headers) -> str:
    value = headers.get("authorization", "")
    if not re.fullmatch(r"(?i:Bearer) [a-zA-Z0-9_-]{43}", value):
        raise Problem(401, "invalid_device")
    return value[7:]


class PhoneAPI:
    def __init__(self, service):
        self.service = service

    async def handle(self, request: Request):
        op = request.url.path.removeprefix("/v1/")
        raw = await request.body()
        if op == "sync":
            marker = request.headers.get("x-buddy-snapshot-version")
            if marker is not None and (not re.fullmatch(r"[0-9]{1,19}", marker) or int(marker) >= (1 << 63)):
                raise Problem(400, "invalid_snapshot_version")
            preference = request.headers.get("x-buddy-conflict")
            if preference not in (None, "prefer-phone"):
                raise Problem(400, "invalid_resolution")
            result = await run_in_threadpool(self.service.sync, bearer(request.headers), raw,
                                             int(marker) if marker else None, preference is not None)
            return JSONResponse(result)
        try:
            data = json.loads(raw.decode(), object_pairs_hook=store.unambiguous) if raw else {}
        except (ValueError, RecursionError):
            raise Problem(400, "invalid_input") from None
        keys = {"pair": {"code"}, "revoke": {"id"}}.get(op, set())
        if not isinstance(data, dict) or set(data) != keys or any(
                not isinstance(v, str) or not v.isascii() or not 1 <= len(v) <= 128 for v in data.values()):
            raise Problem(400, "invalid_input")
        if op == "pair":
            return JSONResponse(self.service.pair(data["code"]))
        return JSONResponse(self.service.phone(op, bearer(request.headers), data))


def problem_response(request, error):
    if isinstance(error, Problem):
        return JSONResponse({"error": error.code}, error.status)
    if isinstance(error, HTTPException):
        return JSONResponse({"error": "method_not_allowed" if error.status_code == 405 else "not_found"},
                            error.status_code, headers=error.headers)
    if isinstance(error, store.Rejected):
        return JSONResponse({"error": "invalid_snapshot"}, 400)
    return JSONResponse({"error": "service_unavailable"}, 503)


class Guard:
    """Enforce one configured origin before routing, body reads or authorization."""
    LIMITS = {"/register": 20, "/authorize": 40, "/approve": 25, "/v1/pair": 15,
              "/v1/code": 6, "/token": 120, "/revoke": 60}

    def __init__(self, service, app):
        self.service = service
        self.host = urlsplit(service.origin).netloc
        self.app = app
        self.small = RequestBodyLimitMiddleware(app, 16*1024)
        self.large = RequestBodyLimitMiddleware(app, store.LIBRARY_BYTES)
        # One owner behind one tunnel. Never trust a client-supplied IP address.
        self.requests = defaultdict(deque)

    def check(self, scope):
        headers = Headers(scope=scope)
        if headers.getlist("host") != [self.host]:
            raise Problem(421, "invalid_host")
        if headers.getlist("origin") not in ([], [self.service.origin]):
            raise Problem(403, "invalid_origin")
        if any(len(headers.getlist(h)) > 1 for h in ("authorization", "content-type",
                                                     "x-buddy-conflict", "x-buddy-snapshot-version")):
            raise Problem(400, "invalid_headers")
        path = scope["path"]
        if scope.get("raw_path", path.encode()) != path.encode() or (path != "/authorize" and scope["query_string"]):
            raise Problem(400, "invalid_request")
        if path.startswith("/v1/") and path != "/v1/pair":
            token = bearer(headers)
            with store.transaction(self.service.path) as db:
                require_device(db, token)
        if path in self.LIMITS:
            recent = self.requests[path]
            t = time.monotonic()
            while recent and recent[0] <= t-60:
                recent.popleft()
            if len(recent) >= self.LIMITS[path]:
                raise Problem(429, "rate_limited")
            recent.append(t)
        if scope["method"] == "POST" and path != "/mcp":
            expected = ("application/x-www-form-urlencoded" if path in {"/authorize", "/approve", "/token", "/revoke"}
                        else "application/json")
            if headers.get("content-type", "").split(";")[0].strip().lower() != expected:
                raise Problem(415, "invalid_content_type")
        if path == "/mcp":
            return self.app  # SDK enforces its own size limit after authentication.
        return self.large if path == "/v1/sync" else self.small

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)

        oversized = False

        async def protected(message):
            nonlocal oversized
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                if message["status"] == 413:
                    oversized = True
                    headers["Content-Type"] = "application/json"
                    headers["Content-Length"] = str(len(TOO_LARGE))
                headers["Cache-Control"] = "no-store"
                headers["Referrer-Policy"] = "no-referrer"
                headers["X-Content-Type-Options"] = "nosniff"
                headers["X-Frame-Options"] = "DENY"
                headers["Content-Security-Policy"] = ("default-src 'none'; style-src 'unsafe-inline'; "
                                                      "base-uri 'none'; frame-ancestors 'none'")
            elif oversized and message["type"] == "http.response.body":
                message["body"] = TOO_LARGE
            await send(message)
        try:
            target = self.check(scope)
        except (Problem, store.Rejected, sqlite3.Error, OSError) as error:
            target = problem_response(None, error)
        await target(scope, receive, protected)


def build_app(service: Service, redirects=(), *, registration_enabled=True):
    checked_origin(service.origin)
    if any(not uri.startswith("https://") or not valid_redirect(uri, redirects) for uri in redirects):
        raise store.Rejected("Use full, exact HTTPS callback URLs with no query or fragment.")
    oauth = OAuth(service, redirects, registration_enabled=registration_enabled)
    server = buddy.build_server(RemoteSession(service.path), server_class=ScopedServer,
                                auth=oauth.settings, token_verifier=oauth)
    policy = TransportSecuritySettings(enable_dns_rebinding_protection=True,
        allowed_hosts=[urlsplit(service.origin).netloc], allowed_origins=[service.origin])
    app = server.streamable_http_app(host=LOOPBACK, stateless_http=True, json_response=True,
                                     transport_security=policy, max_request_body_size=64*1024)
    app.router.redirect_slashes = False
    phone = PhoneAPI(service)
    app.router.routes.extend(oauth.routes)
    app.router.routes.append(Route("/v1/status", phone.handle, methods=["GET"]))
    app.router.routes.extend(Route("/v1/"+op, phone.handle, methods=["POST"]) for op in DEVICE_POSTS)
    for error in (Problem, HTTPException, store.Rejected, sqlite3.Error, OSError):
        app.add_exception_handler(error, problem_response)
    return Guard(service, app)


def main():
    import uvicorn
    os.umask(0o077)
    parser = argparse.ArgumentParser(description="Buddy Notes phone sync and OAuth MCP on IPv4 loopback only")
    parser.add_argument("--origin", required=True, help="Public HTTPS origin, or HTTP loopback for tests")
    parser.add_argument("--port", type=int, default=8766, help="127.0.0.1 listener port")
    parser.add_argument("--db", type=Path, default=DEFAULT_DB, help="Private dedicated service database")
    parser.add_argument("--allow-redirect", action="append", default=[], help="Additional exact HTTPS client callback")
    parser.add_argument("--no-registration", action="store_true",
                        help="Hide the registration endpoint and refuse new OAuth client registrations")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pair-file", type=Path, help="New absolute private file for a 10-minute single-use code")
    mode.add_argument("--disconnect", action="store_true",
                      help="Invalidate phone and clients, drop the remote cache, and exit")
    args = parser.parse_args()
    try:
        if not 1024 <= args.port <= 65535:
            raise store.Rejected("Use a listener port from 1024 to 65535.")
        if args.disconnect and not args.db.exists():
            raise store.Rejected("No service database to disconnect.")
        service = Service(args.db, checked_origin(args.origin))
        if args.disconnect:
            with store.transaction(service.path, writing=True) as db:
                clear_phone(db)
            return 0
        app = build_app(service, args.allow_redirect, registration_enabled=not args.no_registration)
        # Reserve the exact listener before issuing any pairing code. A port
        # collision must never provision a phone against another process.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                listener.bind((LOOPBACK, args.port))
                listener.listen(128)
            except OSError:
                raise store.Rejected("Cannot bind that loopback port. Choose an available port.") from None
            if args.pair_file:
                service.stage(args.pair_file)
            # The SDK and HTTP stack may otherwise log peer-supplied URLs and payloads on errors.
            logging.disable(logging.CRITICAL)
            config = uvicorn.Config(app, host=LOOPBACK, port=args.port, access_log=False, proxy_headers=False,
                log_config=None, server_header=False, ws="none", limit_concurrency=32, workers=1)
            uvicorn.Server(config).run(sockets=[listener])
        return 0
    except KeyboardInterrupt:
        return 0
    except store.Rejected as error:
        print(str(error), file=sys.stderr)
    except FileExistsError:
        print("Choose a new pairing file. Existing files are never replaced.", file=sys.stderr)
    except (OSError, sqlite3.Error, ValueError):
        print("Service unavailable. Check the origin and owner-only directory.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
