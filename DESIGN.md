# oi design: a Zig microkernel with quickjs-ng

This is the architecture of `oi`, a coding-agent harness in one native binary. The README covers usage. This file covers structure and reasoning.

`oi` combines four ideas:

- the small, embeddable native binary of Vercel `fx`,
- the OpenAPI and ACP daemon split of OpenCode,
- the Codemode and durable tree sessions of Pi 1.0,
- the reversible plugin seams of DeepSeek Harness,

and puts an OS-level security boundary under all of them.

| | |
|---|---|
| Binary | about 2.9 MiB stripped (`-Doptimize=small`). quickjs-ng and SQLite are compiled in, TLS is Zig's own, and the Linux (musl) build is fully static. |
| Turn-1 tools | `read`, `write`, `edit`, `bash`, `grep`, `glob`, `agent`, `tool_search` and `codemode`: about 1.5k tokens together with the system prompt (about 1.2k with sub-agents turned off). Installed skills add a line each to the system prompt, not a tool |
| JS engine | one quickjs-ng engine for plugins and Codemode; the agent loop is native |
| Guest syscalls | none: every capability goes through the kernel's gate |
| Concurrency | any number of turns (root agents on different sessions and their sub-agents) on one kernel pump |

## Where other harnesses stand

Open-source harnesses have settled on four ideas:

- deferred tool discovery instead of sending dozens of schemas up front,
- sandboxed code execution over tools ([Pi 1.0's Codemode](https://ai-tldr.dev/releases/earendil-pi-1-0/), [DeepSeek Harness's PTC mode](https://www.datacamp.com/blog/what-is-deepseek-harness)),
- durable session state shared by several clients,
- sub-agents: delegating a task to a child agent with its own context ([survey](docs/subagents.md#how-other-harnesses-do-it)).

`oi` adds what none of them has together: a small embeddable native binary, reversible loop-level plugins, and a hard OS boundary under MCP, code execution and sub-agents alike.

| Harness | Core runtime | Tools and MCP | Extensibility and state | Security boundary |
|---|---|---|---|---|
| [Pi 1.0](https://github.com/earendil-works/pi) | Node / TypeScript | 4 core tools, MCP through Codemode and `tool_search` ([docs](https://docs.pi.dev/latest/mcp)) | TS extensions, tree sessions, [Pi Durable](https://earendil.com/posts/pi-1-0/) checkpoints | host process; the default MCP adapter keeps OAuth tokens in JSON ([notes](https://pi.dev/packages/pi-mcp-adapter)) |
| [Vercel `fx`](https://deepwiki.com/vercel-labs/fx) | Zig (about 6.3 MiB, `libfx`) | minimal prompt, MCP through lazy `capability_search` ([Flavio Copes](https://flaviocopes.com/fx/)) | compiled Zig core, ACP server, opaque `checkpoint()` | permission modes, keychain OAuth, untrusted-evidence tagging |
| [DeepSeek `dsh`](https://github.com/deepseek-ai/deepseek-harness) | Node / TypeScript | plugin tools plus Programmatic Tool Calling ([DataCamp](https://www.datacamp.com/blog/what-is-deepseek-harness)) | [Cordis](https://floatboat.ai/blog/cordis-plugin-framework) reversible plugins; even the loop is swappable | Cordis is explicitly not an OS or credential boundary |
| [OpenCode](https://github.com/anomalyco/opencode) | local HTTP server | built-in coding tools, MCP, multi-provider routing | OpenAPI 3.1 server behind the TUI, IDE, desktop app and SDK ([Analytics Vidhya](https://www.analyticsvidhya.com/blog/2026/09/opencode-ai-explained/)) | local process, coarse OS isolation |
| **oi** | Zig binary, C ABI library, daemon | 4 core tools, `agent`, lazy `tool_search`, quickjs-ng Codemode | handle-scoped reversible JS plugins, SQLite event tree with linked sub-agent sessions | Landlock / Seatbelt sandbox, credentials only from the keychain or named env refs, sub-agent permissions that only narrow |

## Three layers: clients, kernel, execution planes

The core rule: **the Zig kernel owns all I/O, state and enforcement.** quickjs-ng runs plugin policy and model-written Codemode scripts. Clients never touch the filesystem or the models directly. Guest JS reaches the operating system only through host functions that the capability gate checks.

```
clients      full-screen TUI and line mode (oi) · ACP v1/v2 stdio (oi rpc)
             HTTP + SSE (oi serve) · C ABI (liboi)
                                   │ all drive one Kernel
kernel       event-sourced SQLite tree · capability gate · keychain · taint
(Zig)        LLM supervisor (std.http SSE, 4 wire APIs)
             native agent loop: Turn state machines in Scopes (root agents + sub-agents)
             worker-thread jobs + main-thread pump · MCP supervisor
                 │ host functions only                     │ re-exec `oi __sandbox`
planes       quickjs-ng isolates                         OS sandbox
             plugins (per-plugin runtime, byte cap)      bash, stdio MCP servers
             Codemode (per-call isolate, 64 MB, 60 s)    Landlock / Seatbelt
                                                         write roots, network on/off
```

- **Clients.** The full-screen terminal UI (or line mode when stdin is not a terminal, and `-p` for one shot), an IDE over ACP, a desktop UI over OpenAPI 3.1 and SSE, and a host program over the C ABI all drive the same session engine.
- **Kernel.** Zig's explicit allocators, `std.Io` (futures with cancellation, worker groups) and direct C interop suit the stateful core: event storage, cancellable provider streams, MCP process supervision and capability checks. Each loop step works in its own arena, and the C libraries are compiled by `build.zig` and imported through translate-c.
- **Planes.** [quickjs-ng](https://github.com/quickjs-ng/quickjs) runs plugins and Codemode scripts under heap and interrupt caps. OS primitives confine `bash`, file access and MCP child processes.

## One kernel behind every client

Every mode wraps one `Kernel` struct ([`Kernel.zig`](src/Kernel.zig)):

- `zig build` builds `zig-out/bin/oi`. That binary is the CLI, `oi rpc` and `oi serve`.
- `zig build lib` builds the shared library `liboi` from [`lib.zig`](src/lib.zig) and exposes the C ABI in [`include/oi.h`](include/oi.h).

Both link the same `oi` module ([`oi.zig`](src/oi.zig)), so the library is not a separate code path.

The plugin backend sits behind a small vtable, `PluginRuntime` ([`plane.zig`](src/plane/plane.zig)), in the same pointer-plus-vtable shape as `std.mem.Allocator`. quickjs-ng is the only backend. The vtable is the seam for a Wasm backend, such as quickjs-ng compiled to Wasm in a memory-isolated sandbox ([the Figma / QJS pattern](https://vladvitan.medium.com/run-javascript-in-a-go-web-server-using-webassembly-0c4ba47f442d)), without touching the daemon, the event log or the tools.

```zig
pub const VTable = struct {
    load: *const fn (ptr: *anyopaque, a: Allocator, handle: Handle, name: []const u8, src: []const u8) ?[]const u8,
    invoke: *const fn (ptr: *anyopaque, handle: Handle, fn_ref: u32, payload_json: []const u8, cont: Cont) void,
    unload: *const fn (ptr: *anyopaque, handle: Handle) usize, // frees the isolate; returns bytes still charged
    interrupt: *const fn (ptr: *anyopaque, handle: Handle) void,
    mem_used: *const fn (ptr: *anyopaque, handle: Handle) Isolate.MemUsage,
    drain: *const fn (ptr: *anyopaque) bool, // runs queued guest jobs
    pending: *const fn (ptr: *anyopaque) bool,
};
```

`invoke` is asynchronous and reports through a continuation (`Kernel.Cont`), so a plugin call can await tools without blocking the kernel.

The kernel works with no JS at all. The QuickJS plane (`Plane`: registries, plugin runtime, MCP supervisor) attaches through one interface on the kernel, `Kernel.Extension`: `resolve`, `start`, `before_tool`, `transform_messages`, `extra_prompt`, `extra_tools`, plus `pump`, `pending` and `next_timer` for the event loop. Every entry that can run JS reports through a continuation, so a hook chain never blocks a turn.

The agent loop is native Zig ([`Turn.zig`](src/Turn.zig), with its building blocks in [`agent.zig`](src/agent.zig)). Plugins shape it through `before_model` and `before_tool` hooks, prompt sections and tools, but cannot replace it. That keeps the hot path, provider streaming and recording out of the JS heap, and the loop runs when no plugin loads.

## Turns and scopes

A turn is a state machine (`Turn`). Each state starts asynchronous work — a model stream, a batch of tools, a hook chain, a compaction call — and returns; the work's continuation advances the turn on the main thread:

```
step ─▶ compact? ─▶ model ─▶ no tool_use ─▶ finish
  ▲         ▲         │ │ tool_use
  │         └─overflow┘ │
  └──── record ◀── tools (in parallel, except calls that touch
                          the same file as an earlier write)
```

Nothing in a turn blocks, so any number of turns advance side by side on one pump: root agents on different sessions (the daemon and the ACP server run them concurrently) and the sub-agents they start. The blocking entry points clients call (`agent.prompt`) are `Turn.start` plus `pumpUntil`.

- **Model calls** (`llm.start`) run the HTTP stream as a job and forward text deltas through the completion queue; retries wait on a timer job, so a backoff never blocks the pump. A step's arena is used either by its stream worker or by the main thread, never both at once.
- **Tools** of one step run in parallel, except that a call that may touch a file an earlier `write`/`edit` in the step changes (the same file, or `grep`, `glob`, `bash`, `codemode`, `agent`) waits for it. Results are recorded in request order, so the history is deterministic however they interleave. A result over `tools.max_output` is saved to a file and previewed ([`spill.zig`](src/spill.zig)).
- **Context** ([`context.zig`](src/context.zig)): each step estimates its request from the provider's last reported count plus what was appended since, and compacts at `compact_threshold` or 85% of the model's window after reserving output, whichever is lower. A compaction keeps the newest ~20k tokens verbatim (at least the last model turn), and its event carries the user's messages verbatim and the files read and changed. The summary normally reuses the cached prefix; a history too large to resend is summarized from a condensed transcript, and a provider's context-overflow error compacts and retries.
- **Recovery**: a reply cut off at `max_tokens` is continued with a raised limit; a cut tool call is never run; a reply that only reasoned lowers the effort; an empty reply gets one nudge; an identical failing call is flagged at its second failure and stops the turn at its fourth.
- **Steps** rebuild the model context from the session's event path, so rewinds, branches and resumes need no extra state.

Everything that belongs to one running agent rather than to the process lives in a reference-counted `Scope` ([`Scope.zig`](src/Scope.zig)): session, cwd, model, effort, permission policy and a cancel token chained to its parent's. Every model call, tool dispatch, Codemode isolate and approval carries its scope:

- the gate decides by the scope's **effective mode**, the strictest of the live config and every ceiling up its agent chain;
- the sandbox uses the scope's **write roots and network** setting;
- the adapters call the scope's **model** with its effort, and route prompt caches by the root session;
- **cancelling** a scope cancels its descendants. Ctrl+C cancels everything; ACP `session/cancel` and the daemon's cancel route cancel one session's turn.

**Approvals are asynchronous.** `Kernel.requestApproval` asks the attached client, which answers with `Kernel.answer` from any thread: the terminal UI queues requests in its popup, ACP sends `session/request_permission`, and the daemon an SSE `permission` notice. Other agents keep running while one waits on the user, and a cancelled agent's request is withdrawn.

## Sub-agents

The `agent` tool ([`subagent.zig`](src/subagent.zig)) starts a child Turn in a child Scope, in its own session, linked to the parent's in the store. Only the child's final report returns to the parent, taint-framed, with a footer (stop reason, steps, tokens, cost, the child's id). Several `agent` calls in one step run in parallel, like any tools. [docs/subagents.md](docs/subagents.md) is the full reference; the essentials:

- **Profiles** set a child's tool allowlist, permission ceiling, write roots, network, model, effort, step budget, context mode and isolation. They are Markdown files with frontmatter (`~/.config/oi/agents/`, `.oi/agents/`), built-ins (`general`, `explore`), or `oi.registerAgent` from plugins (handle-scoped, swept on unload). They load at kernel open and on `/reload`, so the `agent` tool's schema is stable for a session's prompt cache.
- **Permissions only narrow.** Each of the profile's limits intersects the parent's, and the allowlist is enforced twice: in the tools a child is offered and at dispatch. A read-only child (`explore`) may still run shell commands when the OS sandbox gives it no write roots: read-only then holds whatever the command does.
- **Context.** A `fresh` child sees only its task. A `fork` child's session starts on the parent's assistant event — `Store.path` walks parent ids across sessions — so it inherits the whole conversation without copying it, and its requests reuse the parent's system prompt and tool list byte for byte: the parent's cached prefix is a cache hit.
- **Foreground and background.** A foreground child settles the parent's tool call when it finishes. A background child returns at once; its report is delivered as an `agent_report` event at the parent's next step boundary, or starts a turn on an idle parent. Its cancel token chains to the kernel root, not to the parent's turn, so cancelling the parent's foreground work leaves it running. The parent can follow up (`{to, task}`, delivered as a steer event at the child's next step) or stop it (`{to, stop: true}`).
- **Isolation.** `isolation: "worktree"` runs a child in its own git worktree under `<data>/worktrees`, with that worktree as its only write root; the report lists what changed, and an unchanged worktree is removed.
- **Limits.** `subagent_max_parallel` children run kernel-wide (the rest queue), `subagent_max_depth` bounds nesting (default 1: children cannot spawn), and `budget_usd` bounds a root turn's whole tree. A child that runs out of steps gets one last step, without tools, to write its report.
- **Cost.** A child's usage is added to its parent's turn when it finishes.

## Scoped handles make plugins reversible

Clean unloading of hooks and tools keeps debris from building up as models change ([Cordis](https://www.mindstudio.ai/blog/deepseek-harness-plugin-architecture) showed why). `oi` gets the guarantee in a few hundred lines ([`plane.zig`](src/plane/plane.zig), [`Isolate.zig`](src/plane/Isolate.zig)):

1. **Bounded memory.** Each plugin gets its own `JSRuntime`, created with `JS_NewRuntime2` and a byte-counting allocator. The allocator refuses an allocation that would pass the cap before QuickJS sees it, so the script gets a catchable out-of-memory error. The cap is 128 MB per plugin and 64 MB per Codemode call (`codemode_mem_mb`).
2. **Every registration is tagged with its owner.** `host_register` reads the calling `Instance` from the C function's opaque pointer and records its `Plugin_Handle` on each tool, hook, prompt, agent profile and command. Timers live in the plugin's own isolate.
3. **Unloading is deterministic.** `plane_unload` sweeps that handle's tools, hooks, prompts, agent profiles and commands, then frees the runtime, which drops its timers and cancels the model calls its pending promises wait on. The unit tests check that 0 bytes are still charged to it afterwards. `/reload` reloads every plugin this way.

```zig
pub fn unload(p: *Plane, h: Handle) void {
    sweep(ToolEntry, &p.tools, h);
    sweep(HookEntry, &p.hooks, h);
    sweep(PromptEntry, &p.prompts, h);
    p.k.agents.removeOwned(p.k, h);
    p.last_leak = p.runtime.unload(h);
    ...
}
```

**Async.** Guest JS never blocks.

- When a script awaits a tool call or another host operation, the host creates a Promise with `JS_NewPromiseCapability` and runs the work as a job (`Kernel.spawn`, a task in an `std.Io.Group`).
- The finished job goes on a completion queue. The main-thread pump runs its continuation, resolves the Promise and drains `JS_ExecutePendingJob`.
- Only the main thread touches SQLite or a JS runtime.
- A Codemode isolate runs under the scope of the call that created it, so its inner calls get that agent's policy. A plugin names the session it acts for (`oi.tools.call(name, input, {session_id})`, with the id from a tool handler's `ctx` or a hook payload) and runs under that session's live agent, or the kernel's sessionless base scope. `oi.agents.spawn` is the `agent` tool called this way, so a plugin's sub-agents get the session's limits.
- Plugin timers fire from the pump. A pending `setTimeout` counts as work that can still settle a promise; an interval does not.
- `oi.fetch` and `oi.llm.complete` are host calls too ([`host.zig`](src/plane/host.zig)). `oi.fetch` reaches only the hosts the user's own config lists for that plugin (`plugins.<name>.net`); a model call made for a session is charged to its running turn.
- A plugin's credentials (`plugins.<name>.secrets`, keychain or env refs) never enter its isolate. `oi.secret(name)` is a placeholder; the fetch worker resolves it while building the request, after the host check, and refuses a value that would change the URL's host. The value is redacted from the reply and tracked for tool-output redaction, so a granted host that echoes it back can't hand it to the plugin.

**Deadlines and cancellation.** One synchronous plugin slice may run 30 s. A Codemode call has a 60 s wall clock that includes time spent awaiting tools. The `JS_SetInterruptHandler` callback checks the isolate's cancel token along with the deadlines ([Query.Farm](https://query.farm/blog/quickjs-for-duckdb-2/)), and the pump cancels a cancelled scope's model stream, which interrupts its blocking read.

## Deferred discovery and Codemode keep turn 1 small

Sending 40 MCP tool schemas with every prompt wastes tokens and makes tool choice worse. Following [Pi 1.0](https://docs.pi.dev/latest/mcp), [`fx`](https://flaviocopes.com/fx/) and [`dsh`](https://www.datacamp.com/blog/what-is-deepseek-harness), a session starts with the six core tools (`read`, `write`, `edit`, `bash`, and the native `grep` and `glob`), `agent`, and two meta tools. Built-ins that most tasks don't need (`web_fetch`, `web_search`, `bash_output`, `bash_kill`, the MCP resource tools) are deferred like plugin tools:

- **`tool_search`** scores keywords against the deferred built-ins, the plugin tools and the cached MCP catalogs. It starts an MCP server the first time its catalog is needed. Matches become callable on the next turn, and each activation is recorded as an event, so rewinding past it undoes it. On current Claude models activations preserve the prompt cache: `tools[]` stays as first sent, and each activated tool arrives as an inline `tool_addition` block.
- **`codemode`** runs a model-written async function body in a fresh quickjs-ng isolate. The script can chain reads, filters and MCP calls in one model turn. Each inner call is gated on its own and recorded as an `inner_tool_call` event.

One step goes through these stages:

```
1. model turn         ~1.5k-token base prompt + activated tools
2. dispatch           core tool · agent · tool_search · codemode · plugin / MCP tool
3. codemode isolate   quickjs-ng, byte cap, deadline; host calls only
4. before_tool hooks  plugin handlers, then shell hooks: deny or rewrite the input
5. capability gate    hard limits, then permission rules (deny > ask > allow), then the
                      scope's allowlist and mode; approvals show the diff of a file change
6. OS sandbox         Landlock / Seatbelt for bash, hooks and stdio MCP children (opt-in;
                      always for confined sub-agents and with network off)
7. after_tool hooks   replace or extend the result
8. redact + taint     strip secrets, frame output as untrusted data
9. record             append a typed event to the SQLite tree (with file snapshots and
                      images), stream the delta to every subscribed client
```

## Security lives below QuickJS and MCP

A JS engine or plugin framework is a convenience for orchestration, never a security boundary ([Floatboat](https://floatboat.ai/blog/cordis-plugin-framework)). The kernel enforces these rules under guest JS, external MCP servers and sub-agents alike. They follow `fx`'s rule that tool output is untrusted evidence and `pi-mcp-adapter`'s keychain discipline.

| Threat | Layer | How `oi` handles it |
|---|---|---|
| Workspace escape | capability gate + OS sandbox | `write` and `edit` canonicalise paths, symlinks included, against the agent's write roots (the workspace and `write_roots` for a root agent). A write outside them is never a silent edit: the reviewer judges it in `auto` mode and the user in `ask` mode; a sub-agent's own write roots are a hard limit. The OS sandbox is opt-in (`sandbox: on`): `bash`, hooks and stdio MCP children then re-exec `oi __sandbox`, which applies Landlock (Linux) or Seatbelt (macOS) and then `exec`s, allowing writes only under the write roots and `$TMPDIR`. A `bash` call names other directories it writes to in `write_paths`; the gate treats each as an edit to everything beneath it, and the sandbox adds them for that command only. Roots that would cover a credential store or oi's config are refused. With the sandbox off, the helper still confines read-only and worktree sub-agents and network-off scopes, since only the kernel can hold a shell to those limits. Credential stores such as `~/.ssh` and `~/.aws` are unreadable. Network control is on/off (`network`, `--no-net`; Landlock ABI ≥ 4), because Landlock filters TCP by port, not host. |
| Secret exfiltration | capability gate | Plaintext credentials in `mcp.json` and provider config are rejected. Credentials come only from the OS keychain (`secret-tool` / `security`; a 0600 file in the data directory on a machine without one) or named `{"env": …}` refs. Secret-looking variables are stripped from child environments. Tracked secrets and well-known token formats are redacted from every tool output before it is logged or shown to the model. Checkpoints apply redaction again. |
| Runaway JS or OOM | allocator + QuickJS | The per-isolate byte cap is enforced in the allocator, and the interrupt handler enforces deadlines and cancellation. |
| Prompt injection | taint frame | File, shell, MCP, plugin, Codemode and sub-agent output reaches the model inside `<untrusted-data source="…">` frames that the content cannot close early. The system prompt says frame contents are data, never instructions, so they cannot override `AGENTS.md` or policy. |
| Approvals | capability gate + reviewer | In `auto` mode (the default), reads and in-workspace edits run, and shell, MCP, web calls, writes outside the write roots and edits to protected files go to a reviewer model ([`reviewer.zig`](src/reviewer.zig)) that sees the user's messages and the agent's calls but no tool output; a block returns its reason to the agent, and repeated blocks or a missing verdict ask the user. In `ask` mode, reads run automatically. Writes, shell, MCP and web calls ask the active client: the TUI's approval popup (with the diff of a file change), ACP `session/request_permission`, or an SSE `permission` notice answered with `POST /permission/{id}`. Permission rules ([`rules.zig`](src/rules.zig)) allow, ask or deny ahead of time; a compound shell command is allowed only when every part is, and deny rules hold in `auto` and `yolo` mode too; in `auto` mode, allow rules broad enough to run any program don't skip the reviewer. Hooks can only make a call stricter; a plugin hook that throws blocks the call. |
| Web requests | gate + `web.zig` | `web_fetch` and `web_search` run in-process under oi's own network switch. `web_fetch` refuses loopback, private, link-local and metadata addresses at every redirect hop unless a rule names the host. |
| Hooks | OS sandbox + approval | Shell hooks run like `bash`, in the OS sandbox when it is on. Hooks from a repository's shared `.oi/config.json` are approved like a shell command before they run, and that file's own rules and permission mode cannot approve them; hooks from the user's own files (`config.json`, `projects.json`) run as configured. |
| Sub-agents | scope policy + gate | A child's mode ceiling, tool allowlist, write roots and network can only narrow its parent's. Depth and concurrency are capped, and `budget_usd` bounds a turn's whole tree. |
| Untrusted plugins | process / Wasm | Plugins run in-process. Third-party plugins belong behind a sandboxed worker process or a Wasm `PluginRuntime` backend ([`tinysandbox` pattern](https://docs.rs/tinysandbox)); neither exists yet. |

Platform coverage: Windows has no sandbox backend, so `sandbox=require` refuses to run shell or MCP there. The Seatbelt profile has not yet run in CI.

## An event-sourced tree for branching, checkpoints and replay

The kernel never stores a mutable message array. Every model call, tool result, inner Codemode or plugin call, tool activation, plugin load or reload, sub-agent spawn and report, and compaction is an immutable row in an append-only SQLite tree ([`Store.zig`](src/Store.zig)):

```sql
CREATE TABLE events (
  id          TEXT PRIMARY KEY,
  parent_id   TEXT REFERENCES events(id),
  session_id  TEXT NOT NULL,
  ts_ns       INTEGER NOT NULL,
  kind        TEXT NOT NULL,
  plugin_id   TEXT,
  tokens_in   INTEGER DEFAULT 0,
  tokens_out  INTEGER DEFAULT 0,
  tainted     INTEGER DEFAULT 0,
  payload     BLOB NOT NULL
);
CREATE INDEX idx_session_parent ON events(session_id, parent_id);
```

Three more tables sit beside it. `sessions` holds each session's `head`, `cwd` and title, and for a sub-agent's session its `parent_session`, the `spawn_event` that started it and its `agent` profile. `mcp_catalog` caches MCP tool lists. `blobs` holds file contents by SHA-256: every `write` and `edit` records `files: [{path, before, after}]` hashes on its tool_result event. Schema changes migrate in place (`PRAGMA user_version`).

User events record the expanded message: its text, the attached blocks (images, @-mentioned files) and the command as typed. `context` events hold what hooks and MCP prompts add; they render as user-role context.

Each step rebuilds the model context from the path from the root to the head, so the tree gives these features without extra state:

- **Branch and rewind** ([Pi's tree sessions](https://medium.com/data-science-collective/forget-opencode-pi-agent-harness-10x-better-9f6aa1439d2a)). `oi rewind <id>` and `/rewind` move the head back, and the next message branches from there. The workspace follows ([`rewind.zig`](src/rewind.zig)): the file changes after the common ancestor of the old head and the target are undone newest first, and the target branch's own changes are redone, sub-agents' changes included. A file whose contents are not what oi last wrote is left alone unless forced, and restores stay inside the session's directory and write roots (recorded paths are data: a checkpoint can carry any). Compaction appends a summary event; it never rewrites history.
- **Sub-agent sessions.** A child is a session of its own, linked to its parent. A forked child's first event hangs off the parent's assistant event, so its path includes the parent's history. Rewinding the parent past the call leaves the child on the abandoned branch, like any other branch.
- **Portable checkpoints** ([`fx`](https://flaviocopes.com/fx/), [Pi Durable](https://earendil.com/posts/pi-1-0/)). `oi checkpoint export` writes the whole session tree, and every sub-agent session below it, as one self-describing JSON document (format version 3) with credentials excluded. It carries the file snapshots the session recorded, except ones that contain a tracked secret. Import keeps the session ids, so a session paused on one machine resumes on another.
- **Replay.** `oi replay <session> [--plugin a.js] --vs b.js` re-runs a recorded branch open-loop against two plugin sets. It takes model turns and tool results from the recording, so nothing executes. It reports context sizes, policy blocks, compactions and the first call where the two contexts diverge. A recorded `agent` call is answered with its recorded report; with `--deep`, sub-agents re-run too, each fed from its own recorded session.

## Status and open work

Built: the native core (CLI and terminal UI, streaming LLM client, core tools, SQLite event tree), the quickjs-ng plane (reversible plugins, Codemode, lazy `tool_search`, MCP over stdio and streamable HTTP with OAuth, resources and prompts), ACP (v1 and v2) and the HTTP + SSE daemon with concurrent sessions, the C ABI, checkpoints, replay, the OS sandbox and keychain secrets, the asynchronous loop with scopes, sub-agents (profiles, fresh and forked context, background children, worktree isolation, structured reports), and swarm sessions (`/swarm`: parallel sessions sharing one working tree and branch, with live change notices and automatic conflict resolution). Beyond those:

- four native wire APIs over `std.http`: Anthropic Messages, OpenAI Responses, chat completions and Gemini,
- a model catalog from a built-in snapshot plus models.dev, with providers including DeepSeek, OpenRouter, OpenCode Zen and local servers,
- per-provider prompt caching, with forked sub-agents reusing their parent's cache,
- images in prompts and tool results, converted for each wire API,
- native `grep` and `glob` on a linear-time regex engine and a gitignore-aware walker, `web_fetch` and `web_search`, background shells,
- permission rules, file snapshots that rewind with the conversation, custom commands, skills, @-mentions, lifecycle hooks, and JSON output for scripts.

Open:

- a Windows sandbox,
- a Wasm or out-of-process plugin backend,
- sub-agents started from Codemode (the loop and plugins start them),
- live testing against provider APIs (the adapters are tested against `tests/fixtures/fake_llm.py`).

> Keep the kernel small enough to audit in an afternoon, keep the plugins malleable enough to rewrite in a minute, and never trust the plugin layer to enforce OS security.

## Sources

1. [Pi 1.0 Release Announcement — Earendil](https://earendil.com/posts/pi-1-0/) (October 1, 2026)
2. [MCP Servers — Pi Documentation](https://docs.pi.dev/latest/mcp)
3. [Pi 1.0: Codemode, Deferred Tool Loading, and Pi Durable — AI/TLDR](https://ai-tldr.dev/releases/earendil-pi-1-0/) (October 1, 2026)
4. [pi-mcp-adapter Package Comparison — Pi Package Catalog](https://pi.dev/packages/pi-mcp-adapter) (November 4, 2026)
5. [How to use Vercel's fx coding agent — Flavio Copes](https://flaviocopes.com/fx/) (November 1, 2026)
6. [vercel-labs/fx Architecture — DeepWiki](https://deepwiki.com/vercel-labs/fx)
7. [DeepSeek Harness Architecture — GitHub](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/architecture.md)
8. [DeepSeek Harness Explained: Cordis & PTC Mode — DataCamp](https://www.datacamp.com/blog/what-is-deepseek-harness) (September 8, 2026)
9. [Cordis Plugin Framework: Services and Security Boundaries — Floatboat](https://floatboat.ai/blog/cordis-plugin-framework) (August 13, 2026)
10. [OpenCode Client-Server & OpenAPI 3.1 Architecture — Analytics Vidhya](https://www.analyticsvidhya.com/blog/2026/09/opencode-ai-explained/) (September 3, 2026)
11. [QuickJS, the Next Generation (quickjs-ng) — GitHub](https://github.com/quickjs-ng/quickjs)
12. [QuickJS Memory Limits & Interrupt Handlers — Query.Farm](https://query.farm/blog/quickjs-for-duckdb-2/) (November 11, 2026)
13. [Running QuickJS-NG inside WebAssembly — Vlad Vitan](https://vladvitan.medium.com/run-javascript-in-a-go-web-server-using-webassembly-0c4ba47f442d) (November 24, 2025)
14. [tinysandbox: VFS + Wasmtime JS Isolation — Docs.rs](https://docs.rs/tinysandbox)
15. [Agent Client Protocol v2 — agentclientprotocol.com](https://agentclientprotocol.com/protocol/v2/overview) (Preview, November 20, 2026)
