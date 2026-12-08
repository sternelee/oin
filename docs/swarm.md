# Swarm sessions

`/swarm <task>` starts a temporary parallel conversation in the same working
tree and on the same branch as its parent. Changes are live immediately: the
swarm is not isolated in a worktree and there is no branch merge or commit
step. Several coding problems can run at once, and when a swarm finishes its
report joins the parent conversation.

```
/swarm fix the retry loop in src/net.zig
```

The command returns at once, including while the parent is in the middle of a
turn. The worker appears as `swarm` in `/agents`, and its session is recorded
like any other sub-agent session (`oi log <id>`, children under the parent).

## What happens

1. **Start.** oi starts a background child session with the parent's working
   directory, model, tools and permission mode. The worker gets a fresh
   context, the swarm instructions and the task.
2. **Work.** The swarm reads, edits and runs commands in the same checkout as
   the parent and every other swarm. All agents keep running side by side.
3. **Coordinate.** While a swarm is working, oi remembers the contents each
   agent read (and keeps them, so they can serve as a merge base). When
   another agent changes a file that a swarm has seen:
   - the swarm gets a `steer` message before its next model step, telling it
     to re-read the file before editing;
   - if the swarm writes anyway, oi three-way merges the peer's current
     contents with the swarm's intended change (`git merge-file`);
   - a clean merge is written immediately and the writer's tool result says
     the concurrent edit was merged;
   - an overlapping text merge is written with conflict markers and a
     `swarm-resolver` child resolves it in the same checkout, then notices the
     involved swarms to re-read the file;
   - a write that arrives while a resolver owns that file is rolled back, so
     it cannot replace the markers or the resolver's result; the writer is
     told to re-read and retry.
4. **Integrate.** When the worker finishes, oi records an `agent_report` with
   its final message and wakes the parent at its next step boundary (or starts
   a turn when it is idle). The parent sees the report; the files are already
   in the workspace.

There is no `swarm_merge` event and no automatic commit. The parent and the
swarm see the same `git diff`.

The HTTP daemon has the same three forms, for clients other than the terminal:
`POST /session/{id}/swarm {"task": "…"}` starts one and answers at once (also
during a turn), `GET /session/{id}/swarms` lists this session's swarms with
their state and, once settled, their report, `GET /swarms` lists every
swarm in the daemon with its `parent_session_id`, and
`POST /session/{id}/swarm/stop {"id": "s_…"}` (or `{"all": true}`) cancels
them. The native app uses these routes: `/swarm <task>` works in its composer
while a turn runs, several swarm cards run side by side, and each card shows
its report when it lands. Each swarm is also listed under its parent
conversation in the sidebar. Clicking a card's **Open** or the sidebar row
switches the app to that swarm's own child session (`GET /session/{id}` works
for sub-agent sessions too, and its `running` flag follows the worker), so its
live messages and tools can be read while it works and its full history after;
the view is read-only and **Back** (`⌘[`) returns to the parent.

## Commands

| Command | What it does |
| --- | --- |
| `/swarm <task>` | Start a parallel session. Also works while a turn is running. |
| `/swarm` or `/swarm status` | List this session's swarms and their state. |
| `/swarm stop <id\|all>` | Cancel workers and conflict resolvers. |

## Watching a swarm

While a session has swarms, the terminal UI shows a strip of chips directly
above the input box: one chip per swarm with its state (a spinner while it
runs, `✓` done, `✗` failed, `■` stopped, `·` queued), its short id, its task
and its age, plus an active count on the right. The conversation shrinks by
the strip's row, so nothing is covered.

`ctrl+g` cycles the panel through three views:

- **off** — just the strip; the status bar mentions `ctrl+g swarm`.
- **focused** — the strip plus a detail box with the selected swarm's latest
  activity (its own prompts, tool calls and results, newest at the bottom). A
  swarm that has not started yet shows its task instead.
- **full** — the conversation area becomes the selected swarm's activity, with
  a header line: short id, state, age and token usage.

In the focused and full views `↑`/`↓` (or `ctrl+p`/`ctrl+n`) move the
selection between swarms and `esc` closes the panel. Everything else keeps
going to the composer: you can type the next prompt, or `/swarm stop <id>`,
while watching a worker.

## Requirements and limits

- Swarm sessions write files, so they are refused in `read-only` mode. A swarm
  is explicit user intent, so it works even when `subagents` is off.
- `subagent_max_parallel` caps how many agents run at once; extra swarms wait
  in the queue. A swarm cannot start its own swarms.
- Coordination is based on the `read`, `write` and `edit` tools. Changes made
  through `bash` (redirects, formatters, code generators) are not tracked and
  do not trigger a stale-write merge; agents should re-read after such changes.
- If an agent writes a file it never read, a *live* agent's last read is used
  as the merge base when one is available; otherwise the write is not merged
  and the tool result says to re-read the file. Reading before writing gives
  the safest merge.
- Binary files and files changed by `bash` are never overwritten by an
  automatic merge. The conflict resolver, when one is started, sees the file
  in the shared checkout.
- One resolver runs per file at a time. If it leaves conflict markers, the
  workspace keeps them and the parent is told; oi does not guess a result.
- Nothing is committed automatically. Use `git status` / `git diff` and commit
  when the combined work looks right.
- Rewinding the parent and parent checkpoints only cover file changes recorded
  in that session. A swarm's writes are recorded in the swarm's own session;
  review `git diff` before rewinding across swarm work.
- Coordination is per directory and only while a swarm is live: when the last
  swarm in a directory settles, the contents recorded for it are dropped, so a
  later write is never merged against an old read. Reads made where no swarm is
  working are not recorded at all.
- Swarm state (the `/swarm` listing) lives in the running process. A settled
  swarm is listed for a few minutes and then forgotten; the swarm sessions
  themselves are stored in SQLite and remain available through
  `oi log` and `oi sessions`.
- The terminal UI pumps idle swarms while you type. A line-mode client pumps
  them while a prompt runs and waits for outstanding reports before returning
  to the prompt; use the TUI for fully background work.
