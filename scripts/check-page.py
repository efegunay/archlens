#!/usr/bin/env python3
"""Opens every page of the map in Chrome and reports errors, bad text, overlaps and overflow.

    archlens serve ~/MyApp --port 4190 --no-open
    scripts/check-page.py 4190 [width height]

Tests Sources/archlens/Web/index.html as it is on disk. Button presses that would
send something (to Claude, to an IDE) stop here and never reach ArchLens.
"""
import http.server, json, pathlib, subprocess, sys, tempfile, threading, urllib.error, urllib.request

PORT = sys.argv[1]
SIZE = ",".join(sys.argv[2:4]) or "1440,1000"
PAGE = pathlib.Path(__file__).parent.parent / "Sources/archlens/Web/index.html"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
POLICY = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:"

# Chrome ignores address changes after about 200 of them, so the test keeps the address in a variable.
ADDRESS = "const address = { now: '', get hash() { return this.now }, set hash(to) { this.now = to[0] === '#' ? to : `#${to}`; queueMicrotask(render) } }"
TEST = r"""<script>const send = window.fetch; (async () => {
const bad = new Set(), seen = new Set(), posts = [], report = {}
try {
addEventListener("error", event => bad.add(`${address.hash} error ${event.message}`))
addEventListener("unhandledrejection", event => bad.add(`${address.hash} error ${event.reason}`))
window.fetch = (address, options) => {
  if (options?.method !== "POST") return send(address, options)
  posts.push(address)
  return Promise.resolve(new Response(address.startsWith("/summary/") ? "The answer" : ""))
}
const wait = ms => new Promise(done => setTimeout(done, ms))
const until = async test => { for (let i = 0; i < 600 && !test(); i++) await wait(5); return test() }
const text = () => $("main").innerText
// Comments of the project may say anything.
const own = () => [...document.querySelectorAll(".doc, .step p, #picked p, .node p, .uml p, .say b, .head p")].reduce((rest, doc) => rest.replace(doc.innerText, ""), text())
let opened = 0
const look = async name => {
  if (!await until(() => !/Following the calls/.test(text()))) bad.add(`${name} never ready`)
  await wait(0)
  opened++
  seen.add(text())
  if (/undefined|NaN|\[object|\bnull\b|Infinity/.test(own())) bad.add(`${name} text ${own().match(/.{0,30}(undefined|NaN|\[object|\bnull\b|Infinity).{0,30}/)?.[0]}`)
  if (document.documentElement.scrollWidth > innerWidth) bad.add(`${name} too wide`)
  const boxes = [...document.querySelectorAll(".board :is(.node, .uml, .memo, .who, .band)")].map(box => box.getBoundingClientRect())
  if (boxes.some((a, i) => boxes.some((b, j) => i < j && a.left < b.right - 1 && b.left < a.right - 1 && a.top < b.bottom - 1 && b.top < a.bottom - 1))) bad.add(`${name} boxes overlap`)
  // Straight pieces of two lines may share a start, never cross.
  for (const wires of document.querySelectorAll(".wires")) {
    const pieces = [...wires.querySelectorAll("path")].filter((_, i) => i % 2 === 0).flatMap((path, line) => {
      const points = [...path.getAttribute("d").matchAll(/([\d.]+)[ ,]([\d.]+)(?=[MLQ]|$)/g)].map(([, x, y]) => [+x, +y])
      return points.slice(1).map((to, i) => ({ line, from: points[i], to }))
    })
    const flat = pieces.filter(({ from, to }) => from[1] === to[1]), tall = pieces.filter(({ from, to }) => from[0] === to[0])
    if (flat.some(a => tall.some(b => a.line !== b.line && b.from[0] > Math.min(a.from[0], a.to[0]) + 1 && b.from[0] < Math.max(a.from[0], a.to[0]) - 1
      && a.from[1] > Math.min(b.from[1], b.to[1]) + 1 && a.from[1] < Math.max(b.from[1], b.to[1]) - 1))) bad.add(`${name} lines cross`)
  }
}
const slow = []
const open = async (...parts) => {
  const start = performance.now()
  go(...parts)
  await wait(0)
  slow.push([Math.round(performance.now() - start), parts.join("/")])
  await look(parts.join("/"))
}
for (let i = 0; i < 600 && !D; i++) await wait(100)
await wait(50)
// It opens by itself the first time and has a map of its own; it is checked at the end.
$("intro").close()
for (const page of ["home", "how", "files", "screens", "flows", "changes", "version", "build"]) await open(page)
for (let i = 0; i < 8; i++) await open("tour", i + 1)
for (const app of D.plain.apps) { ui.app = app.id; await open("how") }
ui.app = null
for (const part of D.plain.parts) await open("how", part.id)
if (Object.keys(D.reading?.levels ?? {}).length) {
  localStorage[`drawer ${D.root}`] = "claude"
  for (const level of Object.keys(D.reading.levels)) {
    useLevel(Number(level))
    const { parts, flows } = D.reading.record.reading
    await open("how")
    if (document.querySelector(".cmap path")) bad.add(`level ${level} lines without a picked part`)
    for (const part of parts) {
      await open("how", "claude", part.id)
      const boxes = [...document.querySelectorAll(".cpart")].map(box => box.getBoundingClientRect())
      for (const path of document.querySelectorAll(".cmap path:not(.tip)")) {
        const matrix = path.getScreenCTM(), length = path.getTotalLength()
        for (let at = 4; at < length - 4; at += 4) {
          const { x, y } = path.getPointAtLength(at).matrixTransform(matrix)
          if (boxes.some(box => x > box.left + 1 && x < box.right - 1 && y > box.top + 1 && y < box.bottom - 1)) { bad.add(`level ${level} ${part.id} line through a box`); break }
        }
      }
    }
    for (const index of flows.keys()) await open("flows", "claude", index)
  }
  await open("how", "levels")
  localStorage[`drawer ${D.root}`] = "archlens"
}
for (const file of D.files) await open("file", file.path)
for (const node of D.graph.nodes) if (node.kind === "screen") await open("screens", node.id)
for (const view of ["Step by step", "Who asks whom", "Show the code"]) {
  ui.view = view
  for (const tap of D.taps) {
    await open("flows", tap.node.id, tap.index)
    if (!document.querySelector(".tap[aria-current]")) bad.add(`${tapName(tap)} not in the list`)
    const flow = await flowOf(tap.node.id, tap.index), kinds = D.effectKinds.filter(kind => effectsOf(flow.start).some(effect => effect.kind === kind))
    if (kinds.join() !== tap.kinds.join()) bad.add(`${tap.node.id}/${tap.index} list ${tap.kinds} but flow ${kinds}`)
  }
  for (const node of D.symbols.map(symbol => symbol.node).filter(node => node.kind === "function").filter((_, i, all) => i % Math.ceil(all.length / 80) === 0)) await open("flows", node.id)
}
ui.view = "Step by step"
ui.tests = ui.hot = true
await open("files")
for (const module of D.modules) { zoom(module); await wait(30); await look(`zoom ${module.name}`) }
ui.tests = ui.hot = false
await open("changes")
const press = name => { const button = [...document.querySelectorAll("button")].find(button => button.textContent === name && button.getClientRects().length); button?.click(); return !!button }
let claude = "no request"
if (press("Explain it in my words")) { await wait(20); claude = /The answer/.test(text()) && posts.length === 1 && posts[0] === `/summary/${D.requestID}/en` }
await open("file", D.files[0].path)
press("Open in IDE")
document.querySelector(".cols .code")?.click()
openSearch()
$("query").value = D.files[0].name.slice(0, 4)
find()
const hits = $("hits").querySelectorAll("button").length
$("query").dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }))
// The intro: every stop, then closed.
if (!$("intro").open) await intro()
await until(() => $("intro").querySelector(".title"))
const intros = $("intro").querySelectorAll(".tell").length + 1
for (let i = 0; i < intros; i++) {
  $("intro").scrollTop = i * .75 * innerHeight
  await wait(700)
  const says = [...$("intro").querySelectorAll("h1, h2, .tell p")].filter(node => getComputedStyle(node).visibility === "visible" && node.getClientRects().length).map(node => node.innerText).join(" ")
  if (!says || /undefined|NaN|\[object|\bnull\b/.test(says)) bad.add(`intro stop ${i} says "${says}"`)
}
$("intro").close()
if ($("intro").childElementCount) { await wait(50); if ($("intro").childElementCount) bad.add("intro not cleared") }
Object.assign(report, { intros, claude, ide: posts.filter(post => post.startsWith("/open")).slice(0, 2), hits, closed: !$("search").open, opened, different: seen.size, slowest: slow.sort((a, b) => b[0] - a[0]).slice(0, 3) })
} catch (error) { bad.add(`${address.hash} check stopped: ${error.stack}`) }
await send("/done", { method: "POST", body: JSON.stringify({ project: D?.name, width: innerWidth, ...report, bad: [...bad] }) })
})()</script>"""

result, done = {}, threading.Event()

class Proxy(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def answer(self, status, kind, body):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Security-Policy", POLICY)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] == "/":
            page = PAGE.read_text().replace('"use strict"', '"use strict"\n' + ADDRESS, 1).replace("location.hash", "address.hash")
            return self.answer(200, "text/html; charset=utf-8", page.replace("</body>", TEST + "</body>").encode())
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{PORT}{self.path}") as reply: self.answer(200, reply.headers["Content-Type"], reply.read())
        except urllib.error.HTTPError as error: self.answer(error.code, "text/plain", error.read())

    def do_POST(self):
        if self.path != "/done": return self.answer(403, "text/plain", b"")
        result.update(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.answer(200, "text/plain", b"")
        done.set()

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
threading.Thread(target=server.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as profile:
    chrome = subprocess.Popen([CHROME, "--headless=new", "--no-first-run", f"--user-data-dir={profile}", f"--window-size={SIZE}", "--remote-debugging-port=0",
                               f"http://127.0.0.1:{server.server_port}/"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    finished = done.wait(300)
    chrome.terminate()
    chrome.wait()
if not finished: sys.exit("The page did not finish in 300 seconds.")
bad = result.pop("bad")
print(json.dumps(result, ensure_ascii=False))
for line in bad[:20]: print("  BAD", line)
print(f"{len(bad)} problems")
sys.exit(bool(bad))
