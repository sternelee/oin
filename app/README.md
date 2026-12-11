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

The UI shares its layout, palette and interactions with the web client (`web/src/`):

- **Projects in the sidebar**: collapsible groups from `/project` (and any directory sessions ran in), a **New session** button, hover actions to start a session in a project or remove it, relative timestamps (`now`, `5m`, `3h`, `2d`), and amber/blue status dots for pending approvals and running turns. The footer shows the connection and version.
- **Home draft**: **New session** (`⌘N`) opens the centered *“What should we build in …?”* hero with a project picker. The session is created on the first prompt, so no empty conversations pile up.
- **Live turns** over `GET /events`: user bubbles (dashed for steers, with image counts), streaming markdown with a live caret, sub-agent activity, notes, and compact turn footers (`1.2k in · 420 out · $0.0800`).
- **Rewind & export**: a user message's `…` menu offers *Edit from here…* (confirming restores workspace files and puts the prompt back in the composer) and *Copy text*; the topbar's `…` menu exports a checkpoint or reloads the session.
- **Thinking** collapses to a quiet *Thought* row with the latest line as its preview, opening to a left-ruled muted block.
- **Tool calls** show a name badge, summary and status; expanding reveals the input (command, content, or a red/green highlighted diff) and the result, plus a link to a sub-agent's session.
- **Selectable conversation**: drag across answers, code and tool output to select it; ⌘C copies, and a drag never toggles a tool card.
- **Smooth scrolling**: a scroll that only moves the conversation reuses the last frame instead of rebuilding long messages; a floating button jumps back to the latest message.
- **Composer**: image attachments (PNG/JPEG/GIF/WebP up to 5 MB, via the clip button) shown as chips, `@path` file mentions, slash commands from `/commands`, queued prompts while a turn runs, and a Stop button.
- **Swarm sessions**: `/swarm <task>` starts a temporary parallel session in the same working tree and branch, even while a turn or another prompt is running. Several run at once; each appears as its own card with its state and, when it finishes, its report, and every swarm is also listed under its parent conversation in the sidebar. Click either to read that swarm's own conversation (live while it runs, its history after), read-only, with Back (or `⌘[`) returning to the parent. `/swarm` lists them, `/swarm stop <id|all>` (or Stop all) cancels them, and the app polls while one runs so reports land without a reload.
- **Inline approvals**: a warning callout above the composer shows the tool, summary, command or colored diff, what *Always allow* saves, and Reject / Always allow / Allow.
- **Model picker**: a three-column popup with Favorites and providers (connected first), searchable models, reasoning effort, and Standard/Fast speed.
- **Wide mode**: the button at the right of the header hides the sidebar (`⌘\`).
- **Refresh** with `⌘R`, **focus composer** with `⌘K`, and **leave a swarm session** with `⌘[`. Auto-starts the local daemon, or attach with `--server`.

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
