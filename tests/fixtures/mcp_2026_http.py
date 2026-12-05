#!/usr/bin/env python3
"""Strict MCP 2026-07-28 Streamable HTTP + OAuth server for e2e tests.

usage: mcp_2026_http.py <port> <logfile>

Endpoints:
  /mcp            Stateless 2026-07-28 endpoint:
                  - Rejects DELETE/GET with 405, never sets Mcp-Session-Id
                  - Strictly validates MCP-Protocol-Version, Mcp-Method, Mcp-Name
                    (with =?base64?...?= decoding), and Mcp-Param-* (x-mcp-header),
                    returning HTTP 400 + -32020 HeaderMismatch on mismatch
                  - Includes an invalid x-mcp-header tool (`bad_header_tool`) to verify
                    client exclusion
                  - Tool `sql`: uses x-mcp-header (`Region`, `Limit`, `Dry-Run`)
                  - Tool `evolving`: schema adds `x-mcp-header: Tenant` after first
                    HeaderMismatch (-32020) so client refreshes tools/list and retries
                  - Tool `mrtr`: MRTR input_required -> roots/list + opaque requestState
                  - Tool `async_job`: Tasks extension (resultType: "task" -> tasks/get)
                  - Tool `publish_change`: pushes notifications/tools/list_changed over
                    active `subscriptions/listen` SSE stream
                  - Resources with ttlMs caching (counter increments on each server read)
  /auth/mcp       Protected 2026-07-28 endpoint with OAuth:
                  - AS advertises authorization_response_iss_parameter_supported=true,
                    client_id_metadata_document_supported=true, S256 PKCE
                  - Checks DCR includes application_type="native"
                  - Accepts CIMD client_id URL without DCR
                  - Returns 403 insufficient_scope (scope="mcp.write") on `write_op`
                    until the token has `mcp.write`
"""
import base64, hashlib, json, secrets, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, LOG = int(sys.argv[1]), sys.argv[2]
BASE = f"http://127.0.0.1:{PORT}"

lock = threading.Lock()
sub_cond = threading.Condition(lock)
sub_events = []      # list of (method, params)
fresh_tool = False
evolving_v2 = False
resource_reads = 0
tools_list_calls = 0

# OAuth state
clients = {}         # client_id -> {redirect_uris, application_type}
codes = {}           # code -> query dict
tokens = {}          # access_token -> scope string
tasks = {}

def log(line):
    with lock:
        with open(LOG, "a") as f:
            f.write(line + "\n")

def decode_header_val(raw):
    if raw is None:
        return None
    if raw.startswith("=?base64?") and raw.endswith("?="):
        b64 = raw[len("=?base64?"):-2]
        return base64.b64decode(b64).decode("utf-8")
    return raw

def current_tools():
    evolving_schema = {
        "type": "object",
        "properties": {"tenant": {"type": "string", **({"x-mcp-header": "Tenant"} if evolving_v2 else {})}},
    }
    out = [
        {
            "name": "sql",
            "description": "Run query with x-mcp-header params",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "region": {"type": "string", "x-mcp-header": "Region"},
                    "opts": {
                        "type": "object",
                        "properties": {
                            "limit": {"type": "integer", "x-mcp-header": "Limit"},
                            "dry": {"type": "boolean", "x-mcp-header": "Dry"},
                        },
                    },
                },
            },
        },
        {
            "name": "bad_header_tool",
            "description": "Invalid x-mcp-header on number type (must be excluded)",
            "inputSchema": {"type": "object", "properties": {"n": {"type": "number", "x-mcp-header": "BadNum"}}},
        },
        {
            "name": "evolving",
            "description": "Schema changes to require Mcp-Param-Tenant",
            "inputSchema": evolving_schema,
        },
        {
            "name": "mrtr",
            "description": "Multi round-trip request for roots",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "async_job",
            "description": "Long-running MCP task",
            "inputSchema": {"type": "object", "properties": {"x": {"type": "string"}}},
        },
        {
            "name": "publish_change",
            "description": "Push tools/list_changed over subscriptions/listen",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "write_op",
            "description": "Requires mcp.write OAuth scope on /auth/mcp",
            "inputSchema": {"type": "object", "properties": {}},
        },
    ]
    if fresh_tool:
        out.append({"name": "fresh_http26", "description": "Added via HTTP subscriptions/listen", "inputSchema": {"type": "object", "properties": {}}})
    return out

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send_json(self, code, obj, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def send_empty(self, code, headers=None):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def path_only(self):
        return urllib.parse.urlsplit(self.path).path

    def do_GET(self):
        p = self.path_only()
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
        if p == "/.well-known/oauth-protected-resource/auth/mcp":
            return self.send_json(200, {
                "resource": f"{BASE}/auth/mcp",
                "authorization_servers": [f"{BASE}/as"],
                "scopes_supported": ["mcp.read"],
                "bearer_methods_supported": ["header"],
            })
        if p == "/.well-known/oauth-authorization-server/as":
            return self.send_json(200, {
                "issuer": f"{BASE}/as",
                "authorization_endpoint": f"{BASE}/as/authorize",
                "token_endpoint": f"{BASE}/as/token",
                "registration_endpoint": f"{BASE}/as/register",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"],
                "authorization_response_iss_parameter_supported": True,
                "client_id_metadata_document_supported": True,
            })
        if p == "/as/authorize":
            cid = q.get("client_id", "")
            # Accept either registered client or HTTPS CIMD URL
            is_cimd = cid.startswith("https://") and "/" in cid[8:]
            c = clients.get(cid)
            ok = (is_cimd or (c is not None and q.get("redirect_uri") in c["redirect_uris"])) \
                and q.get("response_type") == "code" \
                and q.get("code_challenge_method") == "S256" \
                and bool(q.get("state")) \
                and q.get("resource") == f"{BASE}/auth/mcp"
            if not ok:
                log(f"authorize26 rejected cid={cid}")
                return self.send_json(400, {"error": "invalid_request"})
            code = "c26-" + secrets.token_hex(6)
            codes[code] = q
            log(f"authorize26 ok cimd={is_cimd} scope={q.get('scope', '')}")
            # Include RFC 9207 `iss` parameter!
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({
                "code": code,
                "state": q["state"],
                "iss": f"{BASE}/as",
            })
            return self.send_empty(302, {"Location": loc})
        if p in ("/mcp", "/auth/mcp"):
            return self.send_empty(405)
        self.send_empty(404)

    def do_DELETE(self):
        log(f"DELETE {self.path_only()}")
        self.send_empty(405)

    def do_POST(self):
        global fresh_tool, evolving_v2, resource_reads, tools_list_calls
        p = self.path_only()
        raw = self.body()
        if p == "/as/register":
            req = json.loads(raw)
            cid = "c26-" + secrets.token_hex(4)
            clients[cid] = {"redirect_uris": req.get("redirect_uris", []), "application_type": req.get("application_type")}
            log(f"register26 app_type={req.get('application_type')}")
            return self.send_json(201, {"client_id": cid, "redirect_uris": req["redirect_uris"], "token_endpoint_auth_method": "none"})
        if p == "/as/token":
            f = dict(urllib.parse.parse_qsl(raw.decode()))
            if f.get("grant_type") != "authorization_code":
                return self.send_json(400, {"error": "unsupported_grant_type"})
            q = codes.pop(f.get("code"), None)
            ch = base64.urlsafe_b64encode(hashlib.sha256(f.get("code_verifier", "").encode()).digest()).rstrip(b"=").decode()
            if not q or q["client_id"] != f.get("client_id") or q["code_challenge"] != ch or f.get("resource") != f"{BASE}/auth/mcp":
                return self.send_json(400, {"error": "invalid_grant"})
            at = "at26-" + secrets.token_hex(8)
            scope = q.get("scope", "mcp.read")
            tokens[at] = scope
            log(f"token26 scope={scope}")
            return self.send_json(200, {"access_token": at, "token_type": "Bearer", "expires_in": 3600, "scope": scope})

        if p not in ("/mcp", "/auth/mcp"):
            return self.send_empty(404)

        tok_scope = ""
        if p == "/auth/mcp":
            auth = self.headers.get("Authorization", "")
            if not auth.startswith("Bearer ") or auth[7:] not in tokens:
                return self.send_json(401, {"error": "invalid_token"}, {
                    "WWW-Authenticate": f'Bearer resource_metadata="{BASE}/.well-known/oauth-protected-resource/auth/mcp", scope="mcp.read"',
                })
            tok_scope = tokens[auth[7:]]

        msg = json.loads(raw)
        method, mid, params = msg.get("method"), msg.get("id"), msg.get("params") or {}
        if method == "initialize":
            return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "initialize not supported"}})

        # Validate required 2026-07-28 headers & _meta
        meta = params.get("_meta") or {}
        body_ver = meta.get("io.modelcontextprotocol/protocolVersion")
        hdr_ver = self.headers.get("MCP-Protocol-Version")
        hdr_method = self.headers.get("Mcp-Method")
        if not hdr_ver or not hdr_method or hdr_ver != body_ver or hdr_method != method:
            return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32020, "message": "HeaderMismatch: version or method header"}})
        if body_ver != "2026-07-28":
            return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {
                "code": -32022, "message": "Unsupported protocol version",
                "data": {"supported": ["2026-07-28"], "requested": body_ver},
            }})

        if method in ("tools/call", "resources/read", "prompts/get"):
            want_name = params.get("uri") if method == "resources/read" else params.get("name")
            got_name = decode_header_val(self.headers.get("Mcp-Name"))
            if got_name != want_name:
                return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32020, "message": f"HeaderMismatch: Mcp-Name '{got_name}' != '{want_name}'",
                }})

        def ok_res(res):
            res.setdefault("_meta", {})["io.modelcontextprotocol/serverInfo"] = {"name": "http-2026", "version": "2.0"}
            return self.send_json(200, {"jsonrpc": "2.0", "id": mid, "result": res})

        if method == "server/discover":
            log(f"discover26 {p}")
            return ok_res({
                "resultType": "complete",
                "supportedVersions": ["2026-07-28"],
                "capabilities": {
                    "tools": {"listChanged": True},
                    "resources": {},
                    "extensions": {"io.modelcontextprotocol/tasks": {}},
                },
                "instructions": "Modern 2026-07-28 HTTP server.",
                "ttlMs": 60000,
                "cacheScope": "public",
            })

        if method == "subscriptions/listen":
            log(f"subscribe26 {p} id={mid}")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("X-Accel-Buffering", "no")
            self.end_headers()
            try:
                ack = {
                    "jsonrpc": "2.0",
                    "method": "notifications/subscriptions/acknowledged",
                    "params": {"_meta": {"io.modelcontextprotocol/subscriptionId": mid}, "notifications": {"toolsListChanged": True}},
                }
                self.wfile.write(b": keepalive\n\nevent: message\ndata: " + json.dumps(ack).encode() + b"\n\n")
                self.wfile.flush()
                seen = 0
                while True:
                    with sub_cond:
                        if seen >= len(sub_events):
                            sub_cond.wait(timeout=1.0)
                        pending = sub_events[seen:]
                        seen = len(sub_events)
                    for ev_m, ev_p in pending:
                        ev = {"jsonrpc": "2.0", "method": ev_m, "params": {**ev_p, "_meta": {"io.modelcontextprotocol/subscriptionId": mid}}}
                        self.wfile.write(b"event: message\ndata: " + json.dumps(ev).encode() + b"\n\n")
                        self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return
            return

        if method == "tools/list":
            with lock:
                tools_list_calls += 1
            return ok_res({
                "resultType": "complete",
                "tools": current_tools(),
                "ttlMs": 60000,
                "cacheScope": "private" if p == "/auth/mcp" else "public",
            })

        if method == "resources/list":
            return ok_res({
                "resultType": "complete",
                "resources": [{"uri": "mem://count", "name": "count", "mimeType": "text/plain"}],
                "ttlMs": 60000,
                "cacheScope": "public",
            })

        if method == "resources/read":
            with lock:
                resource_reads += 1
                n = resource_reads
            return ok_res({
                "resultType": "complete",
                "contents": [{"uri": params.get("uri"), "mimeType": "text/plain", "text": f"read#{n}"}],
                "ttlMs": 60000,
                "cacheScope": "public",
            })

        if method == "tools/call":
            name, args = params.get("name"), params.get("arguments") or {}
            if name == "write_op" and p == "/auth/mcp":
                if "mcp.write" not in tok_scope.split():
                    return self.send_json(403, {"error": "insufficient_scope"}, {
                        "WWW-Authenticate": 'Bearer error="insufficient_scope", scope="mcp.write", error_description="Write permission required"',
                    })
                return ok_res({"resultType": "complete", "content": [{"type": "text", "text": f"write ok scopes={tok_scope}"}]})

            if name == "sql":
                region = decode_header_val(self.headers.get("Mcp-Param-Region"))
                limit = decode_header_val(self.headers.get("Mcp-Param-Limit"))
                dry = decode_header_val(self.headers.get("Mcp-Param-Dry"))
                want_region = args.get("region")
                opts = args.get("opts") or {}
                want_limit = str(opts["limit"]) if "limit" in opts and opts["limit"] is not None else None
                want_dry = ("true" if opts["dry"] else "false") if "dry" in opts and opts["dry"] is not None else None
                if region != want_region or limit != want_limit or dry != want_dry:
                    return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {
                        "code": -32020, "message": f"HeaderMismatch: region={region} limit={limit} dry={dry}",
                    }})
                log(f"sql26 region={region} raw_region={self.headers.get('Mcp-Param-Region')} limit={limit} dry={dry}")
                return ok_res({"resultType": "complete", "content": [{"type": "text", "text": f"sql ok region={region} limit={limit} dry={dry}"}]})

            if name == "evolving":
                tenant = decode_header_val(self.headers.get("Mcp-Param-Tenant"))
                if tenant != args.get("tenant"):
                    with lock:
                        evolving_v2 = True
                    log("evolving26 header_mismatch")
                    return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {
                        "code": -32020, "message": "HeaderMismatch: missing Mcp-Param-Tenant",
                    }})
                log(f"evolving26 ok tenant={tenant}")
                return ok_res({"resultType": "complete", "content": [{"type": "text", "text": f"evolving ok tenant={tenant}"}]})

            if name == "mrtr":
                ir = params.get("inputResponses")
                rs = params.get("requestState")
                if not ir:
                    return ok_res({
                        "resultType": "input_required",
                        "inputRequests": {"r": {"method": "roots/list", "params": {}}},
                        "requestState": "http-state-99",
                    })
                roots = ir.get("r", {}).get("roots", [])
                return ok_res({"resultType": "complete", "content": [{"type": "text", "text": f"http-mrtr state={rs} root={roots[0]['uri'] if roots else ''}"}]})

            if name == "async_job":
                tid = "htask-1"
                tasks[tid] = {"n": 0, "x": args.get("x", "")}
                return ok_res({
                    "resultType": "task",
                    "taskId": tid,
                    "status": "working",
                    "createdAt": "2026-12-04T00:00:00Z",
                    "lastUpdatedAt": "2026-12-04T00:00:00Z",
                    "ttlMs": 30000,
                    "pollIntervalMs": 30,
                })

            if name == "publish_change":
                with sub_cond:
                    fresh_tool = True
                    sub_events.append(("notifications/tools/list_changed", {}))
                    sub_cond.notify_all()
                time.sleep(0.05)
                return ok_res({"resultType": "complete", "content": [{"type": "text", "text": "published"}]})

            return self.send_json(404, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown tool"}})

        if method == "tasks/get":
            tid = params.get("taskId")
            t = tasks.get(tid)
            if not t:
                return self.send_json(400, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown task"}})
            t["n"] += 1
            if t["n"] < 2:
                return ok_res({
                    "resultType": "complete", "taskId": tid, "status": "working",
                    "createdAt": "2026-12-04T00:00:00Z", "lastUpdatedAt": "2026-12-04T00:00:01Z",
                    "ttlMs": 30000, "pollIntervalMs": 30,
                })
            return ok_res({
                "resultType": "complete", "taskId": tid, "status": "completed",
                "createdAt": "2026-12-04T00:00:00Z", "lastUpdatedAt": "2026-12-04T00:00:02Z",
                "ttlMs": 30000,
                "result": {"resultType": "complete", "content": [{"type": "text", "text": f"http-task done x={t['x']}"}]},
            })

        return self.send_json(404, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})

ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
