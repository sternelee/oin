import { Textarea } from "@ui-sdk/solid/textarea"
import {
  TriggerMenu,
  TriggerMenuContent,
  TriggerMenuEmpty,
  TriggerMenuInput,
  TriggerMenuItem,
  TriggerMenuList,
  TriggerMenuStatus,
  type TriggerMenuDataItem,
} from "@ui-sdk/solid/trigger-menu"
import { createMemo, createSignal, For, Show } from "solid-js"
import type { ImageInput } from "../api"
import { draft, setDraft, showBanner, state } from "../state"
import { Menu, MenuContent, MenuItem, MenuTrigger } from "@ui-sdk/solid/menu"
import { api } from "../api"
import { CloseIcon, FolderIcon, PaperclipIcon, SendIcon, StopIcon, UploadIcon } from "./icons"
import { openFilePicker } from "./path-picker"
import { ModelPicker } from "./model-picker"

interface Attachment extends ImageInput {
  url: string
}

const IMAGE_TYPES = ["image/png", "image/jpeg", "image/gif", "image/webp"]
const MAX_IMAGE = 5 * 1024 * 1024

function readImage(file: File): Promise<Attachment | null> {
  if (!IMAGE_TYPES.includes(file.type) || file.size > MAX_IMAGE) return Promise.resolve(null)
  return new Promise((resolve) => {
    const r = new FileReader()
    r.onload = () => {
      const url = String(r.result)
      resolve({ media_type: file.type, data: url.slice(url.indexOf(",") + 1), url })
    }
    r.onerror = () => resolve(null)
    r.readAsDataURL(file)
  })
}

/** How a path is written in a message: relative inside the project, quoted with spaces. */
export function mentionFor(path: string, cwd: string, home = ""): string {
  const base = cwd.replace(/[\\/]+$/, "")
  let p = path
  if (base && (p === base || p.startsWith(base + "/") || p.startsWith(base + "\\"))) p = p.slice(base.length + 1) || "."
  // oi expands ~/ in mentions
  else if (home && p.startsWith(home + "/")) p = "~" + p.slice(home.length)
  return /\s|"/.test(p) ? `@"${p.replace(/"/g, '\\"')}"` : `@${p}`
}

export function Composer(props: {
  sessionId: string
  /** The project: attached files are named relative to it. */
  cwd: string
  running: boolean
  placeholder?: string
  onSend: (text: string, images: ImageInput[]) => void
  onStop?: () => void
}) {
  const [images, setImages] = createSignal<Attachment[]>([])
  let box: HTMLDivElement | undefined
  let fileInput: HTMLInputElement | undefined
  // files on their way to oi's machine
  const [uploading, setUploading] = createSignal<string[]>([])

  /** Uploads files from this device, then mentions each by its path on oi's machine. */
  const uploadFiles = async (files: File[]) => {
    for (const f of files) {
      setUploading((u) => [...u, f.name])
      try {
        const r = await api.upload(f)
        attach(r.path)
      } catch (e) {
        showBanner(`Could not upload ${f.name}: ${e instanceof Error ? e.message : e}`)
      } finally {
        setUploading((u) => {
          const i = u.indexOf(f.name)
          return i < 0 ? u : [...u.slice(0, i), ...u.slice(i + 1)]
        })
      }
    }
  }

  /** Puts `@path` at the caret (oi attaches the file when the message is sent). */
  const attach = (path: string) => {
    const text = draft()
    const ta = box?.querySelector("textarea")
    const at = ta && document.activeElement === ta ? ta.selectionStart : text.length
    const before = text.slice(0, at)
    const after = text.slice(at)
    const mention = mentionFor(path, props.cwd, state.home)
    const lead = before && !/\s$/.test(before) ? " " : ""
    const trail = after.startsWith(" ") ? "" : " "
    setDraft(before + lead + mention + trail + after)
    const caret = (before + lead + mention + trail).length
    requestAnimationFrame(() => {
      const el = box?.querySelector("textarea")
      if (!el) return
      el.focus()
      el.setSelectionRange(caret, caret)
    })
  }

  const commands = createMemo<TriggerMenuDataItem[]>(() =>
    state.commands.map((c) => ({ value: c.name, label: c.name })),
  )
  const describe = (name: string) => state.commands.find((c) => c.name === name)

  const canSend = () => !props.running && (draft().trim().length > 0 || images().length > 0)

  const send = () => {
    if (!canSend()) return
    const text = draft().trim()
    const imgs = images().map(({ media_type, data }) => ({ media_type, data }))
    setDraft("")
    setImages([])
    props.onSend(text, imgs)
  }

  const addFiles = async (files: Iterable<File>) => {
    const read = await Promise.all([...files].map(readImage))
    const ok = read.filter((x): x is Attachment => !!x)
    if (ok.length) setImages((prev) => [...prev, ...ok].slice(0, 8))
  }

  return (
    <div class="composer">
      <div
        class="composer-box"
        ref={box}
        onDragOver={(e: DragEvent) => {
          if (e.dataTransfer?.types.includes("Files")) e.preventDefault()
        }}
        onDrop={(e: DragEvent) => {
          const files = [...(e.dataTransfer?.files ?? [])]
          if (!files.length) return
          e.preventDefault()
          const imgs = files.filter((f) => IMAGE_TYPES.includes(f.type) && f.size <= MAX_IMAGE)
          const rest = files.filter((f) => !imgs.includes(f))
          if (imgs.length) addFiles(imgs)
          if (rest.length) uploadFiles(rest)
        }}
      >
        <Show when={uploading().length}>
          <div class="uploads" aria-live="polite">
            <For each={uploading()}>
              {(name) => (
                <span class="upload-chip">
                  <span class="dot dot-busy" /> Uploading {name}…
                </span>
              )}
            </For>
          </div>
        </Show>
        <Show when={images().length}>
          <div class="attachments">
            <For each={images()}>
              {(img, i) => (
                <div class="attachment">
                  <img src={img.url} alt="" />
                  <button
                    type="button"
                    aria-label="Remove image"
                    onClick={() => setImages((prev) => prev.filter((_, j) => j !== i()))}
                  >
                    <CloseIcon />
                  </button>
                </div>
              )}
            </For>
          </div>
        </Show>
        <TriggerMenu triggers={[{ char: "/", boundary: "start", items: commands() }]}>
          <TriggerMenuInput
            render={(p) => (
              <Textarea
                {...p}
                aria-label="Message"
                placeholder={props.placeholder ?? "Ask oi to do something… (/ for commands)"}
                autoResize
                submitShortcut="enter"
                value={draft()}
                onValueChange={(v) => setDraft(v)}
                onSubmit={() => send()}
                onPaste={(e: ClipboardEvent) => {
                  const files = [...(e.clipboardData?.files ?? [])]
                  if (files.length) {
                    e.preventDefault()
                    const imgs = files.filter((f) => IMAGE_TYPES.includes(f.type) && f.size <= MAX_IMAGE)
                    const rest = files.filter((f) => !imgs.includes(f))
                    if (imgs.length) addFiles(imgs)
                    if (rest.length) uploadFiles(rest)
                  }
                }}
              />
            )}
          />
          <div class="visually-hidden">
            <TriggerMenuStatus />
          </div>
          <TriggerMenuContent class="popup popup-commands" side="top" align="start">
            <TriggerMenuEmpty class="popup-empty">No matching command</TriggerMenuEmpty>
            <TriggerMenuList class="popup-list">
              {(s) => (
                <For each={s.items as TriggerMenuDataItem[]}>
                  {(item) => (
                    <TriggerMenuItem class="popup-item" value={item.value} label={item.label}>
                      <span class="cmd-name">/{item.label}</span>
                      <span class="popup-sub">{describe(String(item.value))?.description}</span>
                    </TriggerMenuItem>
                  )}
                </For>
              )}
            </TriggerMenuList>
          </TriggerMenuContent>
        </TriggerMenu>
        <div class="composer-bar">
          <ModelPicker sessionId={props.sessionId} />
          <Menu
            onAction={(value) => {
              // in the press itself, so the browser lets it open the chooser
              if (value === "device") fileInput?.click()
              else if (value === "server") openFilePicker(props.cwd, attach)
            }}
          >
            <MenuTrigger class="btn btn-icon" aria-label="Attach file" title="Attach file">
              <PaperclipIcon />
            </MenuTrigger>
            <MenuContent class="popup" side="top" align="start">
              <MenuItem class="popup-item" value="device">
                <UploadIcon class="icon" /> From this device…
              </MenuItem>
              <MenuItem class="popup-item" value="server">
                <FolderIcon class="icon" /> From oi's machine…
              </MenuItem>
            </MenuContent>
          </Menu>
          <input
            ref={fileInput}
            type="file"
            multiple
            hidden
            onChange={(e) => {
              uploadFiles([...(e.currentTarget.files ?? [])])
              e.currentTarget.value = ""
            }}
          />
          <span class="spacer" />
          <Show
            when={props.running && props.onStop}
            fallback={
              <button type="button" class="btn btn-solid btn-icon" aria-label="Send" title="Send (Enter)" disabled={!canSend()} onClick={send}>
                <SendIcon />
              </button>
            }
          >
            <button type="button" class="btn btn-danger" onClick={() => props.onStop?.()}>
              <StopIcon /> Stop
            </button>
          </Show>
        </div>
      </div>
      <p class="composer-hint">Enter to send · Shift+Enter for a new line · @path or the clip attaches a file · paste an image</p>
    </div>
  )
}
