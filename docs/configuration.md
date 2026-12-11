# Configuration

oi reads JSON config from three places. Later ones win, key by key:

1. `~/.config/oi/config.json`: your defaults.
2. `.oi/config.json` in the project: shared with the repository.
3. `~/.config/oi/projects.json`, keyed by project path: your own per-project settings. "Always allow" answers are saved here.

Flags and `OI_MODEL` override config for one run. Lists (`write_roots`, permission rules, hooks) add up across files.

```json
{
  "model": "deepseek/deepseek-v4-pro",
  "effort": "max",
  "permission_mode": "auto",
  "write_roots": ["/tmp/scratch"]
}
```

| Key | Values | Default |
|---|---|---|
| `model` | `provider/model`; see [Providers](providers.md) | `anthropic/claude-opus-5-5` |
| `effort` | `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` | `high` |
| `fast` | `true`/`false` (or `"on"`/`"off"`): fast mode where the model has it; see [Fast mode](providers.md#fast-mode) | `false` |
| `permission_mode` | `auto`, `ask`, `yolo` or `read-only`; see [Permission modes](permissions.md#permission-modes) | `auto` |
| `auto_mode` | the auto-mode reviewer: `model`, and `environment`, `allow` and `deny` lists; see [Auto mode](permissions.md#auto-mode). Read only from your own config | |
| `providers` | custom providers and keys; see [Providers](providers.md) | |
| `prompt_cache` | `5m`, `1h` or `off` | `5m` |
| `sandbox` | `off`, `on` (run shell, hooks and stdio MCP servers in the OS sandbox) or `require` (refuse to run them without one); see [Security model](security.md) | `off` |
| `network` | allow outbound network for shell, MCP, web tools and plugins | `true` |
| `write_roots` | extra writable directories | |
| `max_tokens` | output token cap per request (`0` = model's own limit, fallback `64000`) | model limit |
| `max_steps` | steps per turn | `200` |
| `compact_threshold` | the most input tokens before the conversation is compacted; a model with a smaller context window compacts earlier (see [Context](tools.md#context)) | `400000` |
| `bash_timeout_ms` | shell command timeout | `120000` |
| `auto_update` | install new releases in the background | `true` |
| `titles` | name new sessions with a small model: `true`, `false`, or the `provider/model` to use | `true` |
| `codemode_mem_mb`, `codemode_timeout_ms` | Codemode memory and time limits | `64`, `60000` |
| `plugin_mem_mb` | memory cap per plugin | `128` |
| `plugins` | per-plugin `enabled`, `options`, `net` (hosts `oi.fetch` may reach) and `secrets` (credentials it sends); `net` and `secrets` come only from your own config. See [Plugins](plugins.md#settings) | |
| `subagents` | `true`, `false`, or `"explicit"` (delegate only when asked) | `true` |
| `subagent_max_parallel` | sub-agents running at once | `6` |
| `subagent_max_depth` | how deep sub-agents nest | `1` |
| `budget_usd` | stop a turn once its estimated cost passes this | none |
| `permissions` | allow, ask and deny rules; see [Permission rules](permissions.md#permission-rules) | |
| `hooks` | shell commands run during the loop; see [Hooks](hooks.md) | |
| `skills` | `{"shared_roots": true \| false, "exclude": ["name"], "roots": ["dir"]}`: disable shared `.agents/skills` roots, exclude skills by name, or add extra skill directories; see [Skills](prompts.md#skills). A project `.oi/config.json` cannot re-enable `shared_roots`, remove your exclusions, or add `roots` outside the project | `shared_roots: true` |
| `web_fetch` | `{"allow_private_dns": true \| false}`: allow hostnames whose DNS resolves to a private IP (for fake-IP / TUN proxies such as Mihomo, Clash, Surge, or Tailscale); literal local, private, and cloud-metadata hosts/IPs stay refused. Read only from your own config | `allow_private_dns: false` |
| `web_search` | `{"provider": "brave" \| "tavily" \| "exa" \| "searxng" \| "duckduckgo", "url", "api_key"}` | auto |

Picking a model, effort, fast mode or permission mode in the UI saves it to config. It goes to `.oi/config.json` if that file already sets the key, otherwise to your user config.

A repository's `.oi/config.json` can't run commands on its own: its hooks need your approval. See [Hooks](hooks.md).
