# MCP

Configure servers in `.oi/mcp.json` or `~/.config/oi/mcp.json`. Use `command` for a stdio server and `url` for a remote one:

```json
{ "servers": {
    "github": { "command": "github-mcp", "args": ["stdio"],
      "env": { "GITHUB_TOKEN": { "keychain": "github" }, "GH_HOST": "github.com" } },
    "docs": { "url": "https://mcp.example.com/mcp",
      "headers": { "X-Api-Key": { "env": "DOCS_KEY" }, "X-Tenant": "acme" } },
    "tracker": { "url": "https://tracker.example.com/mcp",
      "oauth": { "scopes": ["issues:read"] } } } }
```

- **Secrets** in `env` and `headers` must be `{"keychain": "name"}` (stored with `oi secret set name`) or `{"env": "VAR"}`, optionally with a `"prefix"` like `"Bearer "`. Plaintext is rejected, and secret values are redacted from output.
- **Servers start lazily**, the first time one of their tools, resources or prompts is needed.
- **A project's servers serve sessions in that project.** A session whose directory is another project (a client such as an editor or the web UI can start sessions anywhere) uses that project's `.oi/mcp.json` instead, and its stdio servers run there. The servers in `~/.config/oi/mcp.json` serve every session.
- **Stdio servers run in the sandbox** when it's on, like `bash`. Remote servers must use `https` (plain `http` only for localhost) and are off with `--no-net`.
- **Tool results** pass text and images to the model. Other content becomes a short placeholder.

## Protocol

oi speaks MCP **2026-07-28** (stateless per-request `_meta`, `server/discover`, `Mcp-Method` / `Mcp-Name` / `Mcp-Param-*` (`x-mcp-header`) routing headers, `ttlMs` / `cacheScope` caching, Multi Round-Trip Requests, `subscriptions/listen`, and the `io.modelcontextprotocol/tasks` extension) and automatically falls back to legacy handshake-based servers (`2025-11-25`, `2025-06-18`, `2025-03-26`).

## OAuth

Run `oi mcp login <server>` for a remote server that needs a login. oi opens the browser (and prints the URL), validates RFC 9207 `iss` and PKCE S256, then stores the tokens in your keychain (bound to the authorization server's issuer) and refreshes them as needed.

Client registration follows the MCP 2026-07-28 priority order:

1. `oauth.client_id` (pre-registered client; set `oauth.issuer` to pin the expected authorization server)
2. `oauth.client_metadata_url` (Client ID Metadata Document HTTPS URL, when advertised by the authorization server)
3. Dynamic Client Registration (`application_type: "native"`)

Set `OI_NO_BROWSER=1` to only print the URL. If a server asks for additional scopes at runtime (`HTTP 403 insufficient_scope`), run `oi mcp login <server> --scope "<scopes>"` to step up while keeping previously granted scopes.

## Commands

```
oi mcp list                          servers, status and auth
oi mcp login <server> [--scope <s>]  log in with OAuth
oi mcp logout <server>               forget stored tokens
oi mcp resources [server]            list resources
oi mcp read <server> <uri>           read a resource
oi mcp prompts                       list prompts
oi mcp prompt <server> <name> [arg=value ...]
```

MCP prompts are also available as `/mcp__server__prompt` in the UI.

ACP clients can give a session servers of its own with `mcpServers`; they run in the session's directory (see [Integrations](integrations.md)).
