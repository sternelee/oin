# oi app

oi's native desktop client, built with [nanoui](https://github.com/justrach/nanoui) in Zig. It is a conversation with the same local `oi` kernel the terminal and web clients use, drawn as a native GPU window: no webview, no HTML, no JavaScript.

The TUI and web UI are unchanged; this is another client.

## Build and run

```sh
cd app
mise x -- zig build run
```

Zig 0.17.1 is required. The first build fetches the pinned nanoui revision.

Without a running daemon, the app reuses `oi serve` on `127.0.0.1:4096`, or starts a private one on a free loopback port. The daemon runs in the background and is stopped when the app closes. Sessions live in the same oi database as every other client.

```sh
# A local sample conversation, no server and no model calls
zig build run -- --demo

# Talk to a daemon you started yourself
oi serve --port 4096
zig build run -- --server http://127.0.0.1:4096

# A token-protected daemon
OI_SERVE_TOKEN=... zig build run -- --server http://127.0.0.1:4096 --token ...

# Pick a project directory and appearance
zig build run -- --cwd ~/code/app --light
```

Flags: `--demo`, `--cwd DIR`, `--server URL`, `--token TOKEN`, `--oi PATH`, `--light`, `--dark`, `--version`, `--help`.

## What it does

- **Sessions grouped by directory** in a sidebar, newest first, with the directory path and session count as a first-level heading and conversations indented beneath it. The search field filters both titles and paths. A live mark shows running sessions, and the small **+** beside the brand starts a new conversation.
- **Live turns** over `GET /events`: user messages, streaming assistant text and thinking, tool calls and their output, sub-agent activity, errors, and turn footers.
- **Thinking** blocks are collapsed by default, previewing the latest line as it streams; click the block to read all of it.
- **Markdown** in answers: headings, lists, inline code, code fences, and rich text.
- **Selectable conversation**: drag across answers, code and tool output to select it; ⌘C copies, and a drag never toggles a tool card.
- **Smooth scrolling**: a scroll that only moves the conversation reuses the last frame instead of rebuilding long messages; no nested clips or fading scrollbars stand in the way.
- **Queued prompts**: sending while a turn runs queues the prompt, shows its count in the composer, and sends it when the session is free.
- **Swarm sessions**: `/swarm <task>` starts a temporary parallel session in the same working tree and branch, even while a turn or another prompt is running. Several run at once; each appears as its own card with its state and, when it finishes, its report, and every swarm is also listed under its parent conversation in the sidebar. Click either to read that swarm's own conversation (live while it runs, its history after), read-only, with Back (or `⌘[`) returning to the parent. `/swarm` lists them, `/swarm stop <id|all>` (or Stop all) cancels them, and the app polls while one runs so reports land without a reload.
- **Approvals** as a native card over the conversation: the summary, command, diff, and rules, with Reject / Always allow / Allow.
- **Models** from `/models`, picked from the composer chip for the next turn; the picker opens above the chip, aligned with it, with a filter field for large catalogs.
- **Slash commands** from `/commands` when you type `/`, filtered as you type; ↑/↓ moves the selection, Enter inserts it, Esc closes the menu.
- **Wide mode**: the button at the right of the header hides the sidebar, and the conversation and composer use the whole window; `⌘\` does the same.
- **Stop** a running turn, **New conversation**, and **refresh** with `⌘N`, `⌘R`, `⌘K` to focus the composer, and `⌘[` to leave a swarm session.
- **Auto-start** of the local daemon; `--server` to attach to an existing one.

The app speaks only the documented `oi serve` HTTP API. It does not link the kernel, touch the database directly, or run commands itself.

## Tests and snapshots

```sh
mise x -- zig build test
./zig-out/bin/oi-app --demo --light --nanoui-snapshot=/tmp/oi-app.png
```

`--nanoui-script` can drive a snapshot through the UI:

```sh
./zig-out/bin/oi-app --demo --nanoui-script='click:Ask oi to build, fix, or explain…;type:hello;key:enter;live:2' --nanoui-snapshot=/tmp/oi-app.png
```

## Package (macOS)

```sh
sh macos/package.sh
# dist/oi.app, dist/oi-app-macos-arm64.zip, dist/checksums.txt
```

Set `VERSION=...` to name a release. The bundle is ad-hoc signed; distribute it with a Developer ID signature and notarization for public releases.

## Layout

- `src/client.zig`: request worker and SSE stream, both off the UI thread, handing messages to the view.
- `src/server.zig`: reuse or start `oi serve`.
- `src/app.zig`: sessions, the loaded conversation, swarm sessions, and the SSE/HTTP actions.
- `src/view.zig`: the sidebar, conversation, swarm cards, composer, model picker, approvals, and toast.
- `src/theme.zig`: the flat light and dark palettes.
- `src/jsonx.zig`, `src/sse.zig`: small readers for the API and event stream.
- `src/tests.zig`: the demo conversation, sidebar layout, picker, and welcome state through nanoui's `ui.Tester`.
