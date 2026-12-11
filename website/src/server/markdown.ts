import { readFile, readdir } from "node:fs/promises"
import { join, posix, resolve } from "node:path"
import { Marked, Renderer, type Tokens } from "marked"
import { createHighlighter, type Highlighter } from "shiki"
import type { DocPage } from "./docs"

// Server-only: reads and renders docs/*.md. Never imported by client code.

const DOCS = resolve(process.cwd(), "../docs")
const REPO = "https://github.com/egoist/oi"

// Sidebar order. Files not listed here are appended alphabetically.
const ORDER = [
  "getting-started",
  "configuration",
  "providers",
  "permissions",
  "prompts",
  "tools",
  "rewind",
  "subagents",
  "swarm",
  "codemode",
  "mcp",
  "hooks",
  "plugins",
  "integrations",
  "security",
  "architecture",
  "platforms",
]

// Contributor docs: kept in the repo, linked to on GitHub, not published on the site.
const HIDDEN = new Set(["development"])

const LANGS = ["sh", "powershell", "json", "js", "ts", "c", "markdown"] as const

const slugify = (text: string) =>
  text
    .toLowerCase()
    .replace(/<[^>]+>/g, "")
    .replace(/[^\w\s-]/g, "")
    .trim()
    .replace(/\s+/g, "-")

const titleOf = (source: string, fallback: string) => source.match(/^# (.+)$/m)?.[1].trim() ?? fallback

async function slugs() {
  const files = (await readdir(DOCS))
    .filter((f) => f.endsWith(".md"))
    .map((f) => f.slice(0, -3))
    .filter((s) => !HIDDEN.has(s))
  const rank = (s: string) => (ORDER.includes(s) ? ORDER.indexOf(s) : ORDER.length)
  return files.sort((a, b) => rank(a) - rank(b) || a.localeCompare(b))
}

export async function listDocs() {
  return Promise.all(
    (await slugs()).map(async (slug) => ({
      slug,
      title: titleOf(await readFile(join(DOCS, `${slug}.md`), "utf8"), slug),
    })),
  )
}

// `other.md#x` → /docs/other#x; `../DESIGN.md` → the file on GitHub.
function resolveHref(href: string) {
  if (/^[a-z]+:/i.test(href) || href.startsWith("#")) return href
  const [path, hash = ""] = href.split("#")
  const anchor = hash ? `#${hash}` : ""
  if (!path.includes("/") && path.endsWith(".md") && !HIDDEN.has(path.slice(0, -3))) return `/docs/${path.slice(0, -3)}${anchor}`
  return `${REPO}/blob/main/${posix.normalize(posix.join("docs", path))}${anchor}`
}

let highlighter: Promise<Highlighter> | undefined

export async function renderDoc(slug: string): Promise<DocPage | null> {
  if (!(await slugs()).includes(slug)) return null
  const source = await readFile(join(DOCS, `${slug}.md`), "utf8")
  const title = titleOf(source, slug)

  highlighter ??= createHighlighter({ themes: ["github-light"], langs: [...LANGS] })
  const hl = await highlighter

  const toc: DocPage["toc"] = []
  const marked = new Marked({
    gfm: true,
    renderer: {
      heading({ tokens, depth, text }: Tokens.Heading) {
        const id = slugify(text)
        if (depth === 2) toc.push({ id, text: text.replace(/`/g, "") })
        const inner = this.parser.parseInline(tokens)
        return `<h${depth} id="${id}"><a class="anchor" href="#${id}">${inner}</a></h${depth}>\n`
      },
      code({ text, lang }: Tokens.Code) {
        const language = (LANGS as readonly string[]).includes(lang ?? "") ? lang! : "text"
        return hl.codeToHtml(text, { lang: language, theme: "github-light" })
      },
      link({ href, tokens }: Tokens.Link) {
        const inner = this.parser.parseInline(tokens)
        const url = resolveHref(href)
        const external = /^https?:/.test(url) ? ` target="_blank" rel="noreferrer"` : ""
        return `<a href="${url}"${external}>${inner}</a>`
      },
      table(token: Tokens.Table): string {
        // Wrap tables so wide ones scroll instead of the page.
        return `<div class="table-scroll">${Renderer.prototype.table.call(this, token)}</div>`
      },
    },
  })

  // The page renders its own title.
  const html = await marked.parse(source.replace(/^# .+\n/m, ""))
  return { slug, title, html, toc }
}
