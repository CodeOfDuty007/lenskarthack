"""Single-owner MCP OAuth. SDK metadata, DCR, PKCE token exchange and bearer verification."""
from __future__ import annotations

import base64
import hmac
from html import escape
import json
import re
from urllib.parse import unquote, urlsplit
from uuid import uuid4

from mcp.server.auth.handlers.authorize import AuthorizationRequest
from mcp.server.auth.handlers.metadata import MetadataHandler, ProtectedResourceMetadataHandler
from mcp.server.auth.handlers.register import RegistrationHandler
from mcp.server.auth.handlers.token import TokenHandler
from mcp.server.auth.middleware.client_auth import AuthenticationError
from mcp.server.auth.provider import (AccessToken, AuthorizationCode, RefreshToken, RegistrationError,
                                      TokenError, construct_redirect_uri)
from mcp.server.auth.routes import build_metadata
from mcp.server.auth.settings import AuthSettings, ClientRegistrationOptions, RevocationOptions
from mcp.shared.auth import (InvalidRedirectUriError, InvalidScopeError, OAuthClientInformationFull,
                             OAuthToken, ProtectedResourceMetadata)
from pydantic import AnyUrl, ValidationError
from starlette.requests import Request
from starlette.responses import HTMLResponse, RedirectResponse, Response
from starlette.routing import Route

import store
from remote_store import Problem, Service, digest, now, phone_active, revoke, secret

MUSE_REDIRECT = "https://agent.meta.ai/api/hatch/oauth/callback"
FLOW_SECONDS = 600
AUTH_SECONDS = 90
ACCESS_SECONDS = 3600
REFRESH_SECONDS = 30 * 86400
FAMILY_SECONDS = 90 * 86400
METHODS = ["none", "client_secret_basic", "client_secret_post"]
PERMISSIONS = {
    "read_summaries": "Read saved summaries, which may include quotes",
    "read_transcripts": "Read transcripts and suggested follow-ups",
    "read_actions": "Read action items, owners and due dates",
    "update_action_status": "Change action statuses on your next phone sync",
}


def valid_redirect(uri: str, extras=()) -> bool:
    """Only exact HTTPS callbacks or a registered loopback listener. Never fetch DCR URLs."""
    if not uri.isascii() or len(uri) > 1024:
        return False
    try:
        parsed = urlsplit(uri)
        if (str(AnyUrl(uri)) != uri or parsed.username is not None or parsed.password is not None
                or not parsed.hostname or any(char in uri for char in "?#\\")
                or not re.fullmatch(r"/[A-Za-z0-9_./~-]*", parsed.path)):
            return False
        if parsed.scheme == "https":
            return uri == MUSE_REDIRECT or uri in extras
        return (parsed.scheme == "http" and parsed.hostname in {"127.0.0.1", "localhost", "::1"}
                and parsed.port is not None and 1024 <= parsed.port <= 65535)
    except ValueError:
        return False


def valid_scopes(scopes) -> bool:
    selected = set(scopes)
    return (selected == {"mcp"} or bool(selected) and selected.issubset(store.SCOPES)
            and ("update_action_status" not in selected or "read_actions" in selected))


def form_dict(form) -> dict:
    if len(form.multi_items()) != len(form):
        raise Problem(400, "invalid_request")
    return dict(form)


def prune(db):
    for table in ("oauth_flows", "oauth_codes"):
        db.execute(f"DELETE FROM {table} WHERE expires<=?", (now(),))
    db.execute("DELETE FROM oauth_tokens WHERE access_until<=? AND refresh_until<=?", (now(), now()))
    db.execute("""DELETE FROM grants WHERE NOT EXISTS
        (SELECT 1 FROM oauth_tokens WHERE grant_id=grants.id) AND NOT EXISTS
        (SELECT 1 FROM oauth_codes WHERE grant_id=grants.id)""")
    db.execute("""DELETE FROM oauth_clients WHERE created<? AND NOT EXISTS
        (SELECT 1 FROM grants WHERE client=oauth_clients.id)""", (now()-86400,))


class OAuth:
    def __init__(self, service: Service, extras=(), *, registration_enabled=True):
        self.service = service
        self.extras = extras
        self.cookie = "__Host-buddy-approval" if service.origin.startswith("https:") else "buddy-approval"
        self.settings = AuthSettings(
            issuer_url=service.origin, resource_server_url=service.resource,
            required_scopes=["mcp"], validate_token_resource=True,
        )
        registration = ClientRegistrationOptions(enabled=registration_enabled, valid_scopes=["mcp", *store.SCOPES],
                                                 default_scopes=["mcp"], client_secret_expiry_seconds=180*86400)
        self.registration = RegistrationHandler(self, registration)
        self.exchange = TokenHandler(self, self)
        metadata = build_metadata(self.settings.issuer_url, None, registration, RevocationOptions(enabled=True))
        metadata.token_endpoint_auth_methods_supported = METHODS
        metadata.revocation_endpoint_auth_methods_supported = METHODS
        metadata.authorization_response_iss_parameter_supported = True
        # The SDK serves the path-specific PRM. Also support root discovery.
        resource = ProtectedResourceMetadata(resource=self.settings.resource_server_url,
            authorization_servers=[self.settings.issuer_url], scopes_supported=["mcp"], resource_name="Buddy Notes")
        self.routes = [
            Route("/.well-known/oauth-authorization-server", MetadataHandler(metadata).handle),
            Route("/.well-known/oauth-protected-resource", ProtectedResourceMetadataHandler(resource).handle),
            Route("/authorize", self.authorize, methods=["GET", "POST"]),
            Route("/approve", self.approve, methods=["POST"]),
            Route("/token", self.token, methods=["POST"]),
            Route("/revoke", self.token, methods=["POST"]),
        ]

        if registration_enabled:
            self.routes.append(Route("/register", self.register, methods=["POST"]))

    async def register(self, request: Request):
        try:
            raw = json.loads((await request.body()).decode(), object_pairs_hook=store.unambiguous)
        except (ValueError, RecursionError):
            raise Problem(400, "invalid_client_metadata") from None
        uris = raw.get("redirect_uris") if isinstance(raw, dict) else None
        if not isinstance(uris, list) or not 1 <= len(uris) <= 8 or any(
                not isinstance(uri, str) or not valid_redirect(uri, self.extras) for uri in uris):
            raise Problem(400, "invalid_redirect_uri")
        return await self.registration.handle(request)

    async def register_client(self, client: OAuthClientInformationFull) -> None:
        name = client.client_name or "Unnamed MCP app"
        if (not 1 <= len(name) <= 80 or not name.isprintable() or name != name.strip()
                or not valid_scopes((client.scope or "").split())
                or set(client.grant_types) - {"authorization_code", "refresh_token"}
                or client.response_types != ["code"] or client.token_endpoint_auth_method not in METHODS):
            raise RegistrationError("invalid_client_metadata")
        # Persist only the data used by this server, never third-party metadata or raw secrets.
        kept = {"client_id", "client_name", "client_id_issued_at", "client_secret_expires_at",
                "redirect_uris", "scope", "grant_types", "token_endpoint_auth_method"}
        with store.transaction(self.service.path, writing=True) as db:
            prune(db)
            if db.execute("SELECT count(*) FROM oauth_clients").fetchone()[0] >= 2048:
                raise Problem(429, "registration_limit")
            db.execute("INSERT INTO oauth_clients VALUES (?,?,?,?,?)", (
                client.client_id, name, client.model_dump_json(include=kept),
                digest(client.client_secret) if client.client_secret else None, now()))

    def client(self, client_id: str):
        with store.transaction(self.service.path) as db:
            row = db.execute("SELECT metadata,secret_hash FROM oauth_clients WHERE id=?", (client_id,)).fetchone()
        if row is None:
            raise Problem(400, "invalid_client")
        client = OAuthClientInformationFull.model_validate_json(row["metadata"])
        if client.client_secret_expires_at and client.client_secret_expires_at <= now():
            raise Problem(401, "invalid_client")
        return client, row["secret_hash"]

    async def authorize(self, request: Request):
        params = form_dict(request.query_params if request.method == "GET" else await request.form())
        try:
            req = AuthorizationRequest.model_validate(params)
            client, _ = self.client(req.client_id)
            callback = client.validate_redirect_uri(req.redirect_uri)
            if not valid_redirect(str(callback), self.extras) or params.get("redirect_uri") != str(callback):
                raise Problem(400, "invalid_redirect_uri")
            requested = client.validate_scope(req.scope) or (client.scope or "").split()
        except (ValidationError, InvalidRedirectUriError, InvalidScopeError):
            raise Problem(400, "invalid_request") from None
        if (params.get("code_challenge_method") != "S256"
                or not re.fullmatch(r"[A-Za-z0-9_-]{43}", req.code_challenge)
                or not valid_scopes(requested) or req.state is not None and len(req.state) > 2048):
            raise Problem(400, "invalid_request")
        if req.resource is not None and req.resource != self.service.resource:
            raise Problem(400, "invalid_target")
        cookie, csrf = secret(), secret()
        offered = list(store.SCOPES) if "mcp" in requested else requested
        with store.transaction(self.service.path, writing=True) as db:
            if not phone_active(db):
                raise Problem(403, "phone_not_paired")
            prune(db)
            data = {"callback": str(callback), "challenge": req.code_challenge, "state": req.state,
                    "requested": requested, "offered": offered}
            db.execute("INSERT INTO oauth_flows VALUES (?,?,?,?,?)",
                       (digest(cookie), digest(csrf), req.client_id, json.dumps(data), now()+FLOW_SECONDS))
        page = consent_page(client.client_name or "Unnamed MCP app", str(callback), offered, csrf)
        response = HTMLResponse(page)
        response.set_cookie(self.cookie, cookie, max_age=FLOW_SECONDS, httponly=True,
                            secure=self.service.origin.startswith("https:"), samesite="lax", path="/")
        return response

    async def approve(self, request: Request):
        fields = form_dict(await request.form())
        cookie = digest(request.cookies.get(self.cookie, ""))
        with store.transaction(self.service.path, writing=True) as db:
            flow = db.execute("SELECT * FROM oauth_flows WHERE cookie_hash=? AND expires>?", (cookie, now())).fetchone()
            if (not flow or not phone_active(db)
                    or not hmac.compare_digest(flow["csrf_hash"], digest(fields.get("csrf", "")))):
                raise Problem(403, "expired_or_invalid_approval")
            client_id = flow["client_id"]
            data = json.loads(flow["params"])
            if fields.get("decision") == "deny":
                db.execute("DELETE FROM oauth_flows WHERE cookie_hash=?", (cookie,))
                return self.callback(data, error="access_denied")
            selected = [key for key in data["offered"] if fields.get(key) == "on"]
            if fields.get("decision") != "allow" or not valid_scopes(selected):
                return HTMLResponse("Select at least one permission. To edit actions, also allow reading them. "
                                    "Go back to update your choices.", 400)
            state = db.execute("SELECT * FROM remote_state").fetchone()
            if not state["approval_hash"] or state["approval_until"] <= now() or state["attempts"] < 1:
                return HTMLResponse("Request a new code in Buddy Notes, then return and try again.", 403)
            if not hmac.compare_digest(state["approval_hash"], digest(fields.get("code", ""))):
                db.execute("UPDATE remote_state SET attempts=attempts-1")
                return HTMLResponse("That code did not match. Go back and check the latest code on your phone.", 403)
            db.execute("UPDATE remote_state SET approval_hash=NULL, approval_until=NULL, attempts=0")
            # Approval rotates all prior tokens, outstanding codes and browser flows for this client.
            revoke(db, client_id)
            grant_id = str(uuid4())
            db.execute("INSERT INTO grants VALUES (?,?,?)", (grant_id, client_id, json.dumps(selected)))
            db.execute("INSERT INTO all_grants VALUES (?)", (grant_id,))
            code = secret()
            auth = AuthorizationCode(code=code, client_id=client_id, code_challenge=data["challenge"],
                redirect_uri=data["callback"], redirect_uri_provided_explicitly=True, resource=self.service.resource,
                scopes=["mcp"] if "mcp" in data["requested"] else selected, expires_at=now()+AUTH_SECONDS)
            db.execute("INSERT INTO oauth_codes VALUES (?,?,?,?)",
                       (digest(code), grant_id, auth.model_dump_json(exclude={"code"}), auth.expires_at))
        return self.callback(data, code=code)

    def callback(self, data, **values):
        url = construct_redirect_uri(data["callback"], **values, state=data["state"], iss=self.service.origin)
        response = RedirectResponse(url, status_code=303)
        response.delete_cookie(self.cookie, secure=self.service.origin.startswith("https:"), httponly=True)
        return response

    async def token(self, request: Request):
        fields = form_dict(await request.form())
        if "resource" in fields and fields["resource"] != self.service.resource:
            raise Problem(400, "invalid_target")
        if fields.get("grant_type") == "authorization_code":
            if not re.fullmatch(r"[A-Za-z0-9._~-]{43,128}", fields.get("code_verifier", "")):
                raise Problem(400, "invalid_grant")
            if not valid_redirect(fields.get("redirect_uri", ""), self.extras):
                raise Problem(400, "invalid_request")
        if fields.get("scope") is not None and not valid_scopes(fields["scope"].split(" ")):
            raise Problem(400, "invalid_scope")
        # RFC 6749 Basic clients need not repeat the id in the form. The SDK's token
        # handler requires it there. Normalize only after authenticating the raw request.
        client = self.authenticate(request, fields)
        if request.url.path == "/revoke":
            if not fields.get("token"):
                raise Problem(400, "invalid_request")
            key = digest(fields["token"])
            with store.transaction(self.service.path, writing=True) as db:
                hit = db.execute("""SELECT 1 FROM oauth_tokens t JOIN grants g ON g.id=t.grant_id
                    WHERE g.client=? AND (t.access_hash=? OR t.refresh_hash=?)""", (client.client_id, key, key)).fetchone()
                if hit:
                    revoke(db, client.client_id)
            return Response(status_code=200)
        fields["client_id"] = client.client_id
        return await self.exchange.handle(AuthenticatedForm(client, fields))

    def authenticate(self, request, fields):
        user, password = fields.get("client_id"), fields.get("client_secret")
        method = "client_secret_post" if password is not None else "none"
        if "authorization" in request.headers:
            auth = request.headers["authorization"]
            if not auth.lower().startswith("basic ") or password is not None:
                raise Problem(401, "invalid_client")
            try:
                raw = base64.b64decode(auth[6:], validate=True).decode()
                basic_user, password = (unquote(v) for v in raw.split(":", 1))
            except ValueError:
                raise Problem(401, "invalid_client") from None
            if user is not None and user != basic_user:
                raise Problem(401, "invalid_client")
            user, method = basic_user, "client_secret_basic"
        if not user:
            raise Problem(401, "invalid_client")
        client, stored = self.client(user)
        if method != client.token_endpoint_auth_method or (
                method != "none" and (not stored or not hmac.compare_digest(stored, digest(password)))):
            raise Problem(401, "invalid_client")
        return client

    async def authenticate_request(self, request):
        if not isinstance(request, AuthenticatedForm):
            raise AuthenticationError("Client authentication required.")
        return request.client

    async def load_authorization_code(self, client, authorization_code: str):
        with store.transaction(self.service.path) as db:
            row = db.execute("""SELECT params FROM oauth_codes c JOIN grants g ON c.grant_id=g.id
                WHERE c.code_hash=? AND g.client=? AND c.expires>?""",
                (digest(authorization_code), client.client_id, now())).fetchone()
        if row:
            return AuthorizationCode(code=authorization_code, **json.loads(row["params"]))
        return None

    async def exchange_authorization_code(self, client, authorization_code):
        with store.transaction(self.service.path, writing=True) as db:
            row = db.execute("""DELETE FROM oauth_codes WHERE code_hash=? AND expires>?
                AND grant_id IN (SELECT id FROM grants WHERE client=?) RETURNING grant_id""",
                (digest(authorization_code.code), now(), client.client_id)).fetchone()
            if row and phone_active(db):
                return self.issue(db, client, row[0], authorization_code.scopes, now()+FAMILY_SECONDS)
        raise TokenError("invalid_grant")

    async def load_refresh_token(self, client, refresh_token):
        key = digest(refresh_token)
        with store.transaction(self.service.path, writing=True) as db:
            replayed = db.execute("""SELECT 1 FROM oauth_spent s JOIN grants g ON s.grant_id=g.id
                WHERE s.refresh_hash=? AND g.client=?""", (key, client.client_id)).fetchone()
            if replayed:
                revoke(db, client.client_id)
                return None
            row = db.execute("""SELECT scope,refresh_until FROM oauth_tokens t JOIN grants g ON t.grant_id=g.id
                WHERE refresh_hash=? AND g.client=? AND refresh_until>?""", (key, client.client_id, now())).fetchone()
            if row:
                return RefreshToken(token=refresh_token, client_id=client.client_id, scopes=row["scope"].split(),
                                    expires_at=row["refresh_until"], resource=self.service.resource)
        return None

    async def exchange_refresh_token(self, client, refresh_token, scopes):
        with store.transaction(self.service.path, writing=True) as db:
            key = digest(refresh_token.token)
            row = db.execute("""DELETE FROM oauth_tokens WHERE refresh_hash=? AND refresh_until>?
                AND grant_id IN (SELECT id FROM grants WHERE client=?) RETURNING grant_id,family_until""",
                (key, now(), client.client_id)).fetchone()
            if row and phone_active(db):
                db.execute("INSERT INTO oauth_spent VALUES (?,?)", (key, row["grant_id"]))
                if "mcp" not in scopes:  # SDK already checked that this is a subset.
                    db.execute("UPDATE grants SET scopes=? WHERE id=?", (json.dumps(scopes), row["grant_id"]))
                return self.issue(db, client, row["grant_id"], scopes, row["family_until"])
        raise TokenError("invalid_grant")

    def issue(self, db, client, grant_id, scopes, family_until):
        access = secret()
        refresh = secret() if "refresh_token" in client.grant_types else None
        t = now()
        maximum = min(family_until, client.client_secret_expires_at or family_until,
                      db.execute("SELECT device_until FROM remote_state").fetchone()[0])
        access_until = min(t+ACCESS_SECONDS, maximum)
        expires = min(t+REFRESH_SECONDS, maximum) if refresh else 0
        scope = " ".join(scopes)
        db.execute("INSERT INTO oauth_tokens VALUES (?,?,?,?,?,?,?)",
                   (grant_id, digest(access), access_until, digest(refresh) if refresh else None, expires, maximum, scope))
        return OAuthToken(access_token=access, expires_in=access_until-t, refresh_token=refresh, scope=scope)

    async def verify_token(self, token: str):
        with store.transaction(self.service.path) as db:
            row = db.execute("""SELECT grant_id,client,scopes,access_until FROM oauth_tokens t
                JOIN grants g ON g.id=t.grant_id WHERE access_hash=? AND access_until>?""",
                (digest(token), now())).fetchone()
            if row and phone_active(db):
                return AccessToken(token=token, client_id=row["client"], subject="owner",
                                   scopes=["mcp", *json.loads(row["scopes"])], expires_at=row["access_until"],
                                   resource=self.service.resource, claims={"grant_id": row["grant_id"]})
        return None


class AuthenticatedForm:
    """Minimal form interface used by the SDK after Basic/post/public authentication."""
    def __init__(self, client, fields):
        self.client, self.fields = client, fields

    async def form(self):
        return self.fields


def consent_page(name, callback, offered, csrf):
    choices = "".join(
        f'<label><input type="checkbox" name="{key}"'
        + ("" if key == "update_action_status" else " checked")
        + f'><span>{PERMISSIONS[key]}</span></label>'
        for key in offered)
    return f"""<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Connect an app to Buddy Notes</title>
<style>
:root{{font:17px/1.45 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;color:#182927;background:#f3f6f4}}
body{{margin:0}} main{{box-sizing:border-box;width:min(100%,33rem);margin:0 auto;padding:2rem 1.25rem}}
header{{font-weight:700;color:#15634c}}h1{{font-size:1.75rem;line-height:1.15;margin:1rem 0}}
p{{margin:.8rem 0}} small,.hint{{display:block;color:#46615a;font-size:.89rem}}
section{{background:white;border:1px solid #d8e2db;border-radius:1rem;padding:1rem;overflow-wrap:anywhere}}
bdi{{font-weight:650}}code{{display:block;font-size:.83rem;direction:ltr}}
fieldset{{border:0;padding:0;margin:.75rem 0 1rem}}legend{{font-weight:650}}
label{{display:flex;align-items:flex-start;padding:.5rem 0;gap:.65rem}}
input[type=checkbox]{{accent-color:#11614a;flex:none;width:1.2rem;height:1.2rem;margin:.1rem 0}}
input[type=text]{{box-sizing:border-box;width:100%;padding:.7rem;font:1.35rem monospace;letter-spacing:.2rem;
border:1px solid #8bada1;border-radius:.6rem;background:white;color:#192723}}
button{{font:inherit;font-weight:650;cursor:pointer;margin-top:.85rem;padding:.85rem;border-radius:.65rem;
border:none;color:white;background:#115f49;width:100%}}button[value=deny]{{background:transparent;color:#225448}}
:focus-visible{{outline:3px solid #1e6ed9;outline-offset:3px}}
</style></head><body><main>
<header>Buddy Notes</header><h1>Connect this app?</h1>
<section><small>App name supplied by the requester</small><bdi>{escape(name)}</bdi>
<p><small>Access will return to</small><strong>{escape(urlsplit(callback).netloc)}</strong></p>
<code>{escape(callback)}</code></section>
<p>Check that you started this connection and recognize the address. The app can list and search
<strong>all current and future meetings</strong> using the fields you allow. It may keep a copy.</p>
<form method="post" action="/approve" autocomplete="off">
<input type="hidden" name="csrf" value="{csrf}">
<fieldset><legend>Allow this app to</legend>{choices}</fieldset>
<label for="code"><strong>8-digit approval code</strong></label>
<input type="text" name="code" id="code" inputmode="numeric" autocomplete="one-time-code"
       pattern="[0-9]{{8}}" maxlength="8" required aria-describedby="help">
<p class="hint" id="help">Get a fresh code in Buddy Notes on your iPhone. It expires in 5 minutes.
Enter it only here. You can revoke access from your phone.</p>
<button name="decision" value="allow">Allow selected access</button>
<button name="decision" value="deny" formnovalidate>Cancel</button></form>
</main></body></html>"""
