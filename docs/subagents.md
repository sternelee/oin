# Sub-agents

A sub-agent is a separate agent that the main agent starts with the `agent` tool. It works in its own context, often on a cheaper model, and only its final report comes back. That keeps the main conversation small, and lets independent work run in parallel.

Ask for one in plain words ("use an explore agent to find where retries happen"), or let the model decide. Set `"subagents": "explicit"` to delegate only when you ask, or `false` to turn them off.

## The `agent` tool

| Input | Meaning |
|---|---|
| `task` | full instructions; a fresh sub-agent sees nothing else |
| `description` | 3–6 words shown in the UI |
| `type` | an agent profile (default `general`) |
| `effort` | reasoning effort override (`none`..`max`; default: profile or inherit) |
| `context` | `fresh` (default) or `fork` (start from a copy of the parent's conversation) |
| `background` | return at once; the report arrives later |
| `isolation` | `worktree`: work in a separate git worktree |
| `output_schema` | a JSON Schema the report must match |
| `to` + `task` | send a follow-up to a sub-agent |
| `to` + `stop: true` | stop a sub-agent |

Several `agent` calls in one step run in parallel. The report ends with a footer showing steps, elapsed time, tokens and cost:

```
[agent explore · end_turn · 14 steps · 18s · 61k in (48k cached) / 3.2k out · $0.04 · id s_18eca4…]
```

## Agent profiles

A profile is a Markdown file in `~/.config/oi/agents/` or `.oi/agents/`. The file name is the profile name:

```markdown
---
description: Reviews a diff for correctness bugs
tools: [read, bash, mcp__github__*]
mode: read-only
model: openai/gpt-6.2-sol
effort: low
max_steps: 30
---
You review; you never edit. Quote the lines you rely on.
```

| Field | Default | Meaning |
|---|---|---|
| `description` | required | when to use this agent |
| `tools` | the parent's tools | allowed tools; `*` globs work |
| `mode` | `inherit` | a ceiling: `read-only`, `ask`, `auto` or `yolo` |
| `model`, `effort` | `inherit` | the model to run on |
| `max_steps` | `50` | step budget |
| `spawn` | `false` | may it start its own sub-agents |
| `context`, `isolation`, `background` | `fresh`, `none`, `false` | defaults for the `agent` tool inputs |
| `network` | `true` | `false` turns network off |

The body is added to the sub-agent's instructions. Plugins can add profiles with `oi.registerAgent`, and start sub-agents for a running session with [`oi.agents.spawn`](plugins.md#sub-agents).

Two profiles are built in:

- **`general`:** the parent's tools, permissions and model.
- **`explore`:** read-only search with `read`, `grep`, `glob`, web tools and a shell that can't write outside `$TMPDIR`. It uses the OS sandbox even when `sandbox` is off; on Windows, or without Landlock, it has no shell.

## Background and worktrees

- **Background** sub-agents keep running while the main agent works. Their reports arrive as messages when they finish. `/agents` lists them, and `/agents stop <id|all>` stops them.
- **Worktree** sub-agents work in a new git worktree on branch `oi/<id>`. The report lists its commits and diff stat. A worktree with no changes is removed. Use worktrees, or separate files, for normal sub-agents that write in parallel.

For several independent coding tasks in parallel, `/swarm <task>` starts a
temporary parallel session in the same working tree and branch. Swarms get
live file-change notices and stale writes are three-way merged; overlapping
edits are resolved by a `swarm-resolver` child; see
[Swarm sessions](swarm.md).

## Permissions

A sub-agent can never have more access than its parent. Its mode is the stricter of the parent's mode and the profile's `mode`, and its tools, write roots and network can only narrow.

Approvals from sub-agents show up in the same place as yours, labelled with the agent:

```
[explore · find retry logic] bash: rg -n backoff src/
```

## Limits

- `subagent_max_parallel` (default 6) caps how many run at once; the rest wait in a queue.
- `subagent_max_depth` (default 1) stops sub-agents from starting their own, unless a profile sets `spawn: true`.
- `budget_usd` stops a turn, sub-agents included, once its cost passes the budget.
- Cancelling a turn (Esc twice) cancels the sub-agents it is waiting on.
- A sub-agent's cost is added to its parent's turn.

Sub-agents are saved as sessions linked to their parent. `oi log <child>` shows one's history, rewinding the parent also restores files its sub-agents changed, and checkpoints include them.
