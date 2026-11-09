// Gemensamma hjälpfunktioner. Laddas med require() inuti varje hook/handler
// (PocketBase kör varje handler i en isolerad JS-miljö).

function pad(n) { return (n < 10 ? "0" : "") + n }

// Datum som "YYYY-MM-DD" i lokal tid (sätt TZ=Europe/Stockholm i containern).
function dayString(d) {
  d = d || new Date()
  return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate())
}

function today() { return dayString(new Date()) }

function daysAgo(n) {
  const d = new Date()
  d.setHours(12, 0, 0, 0)
  d.setDate(d.getDate() - n)
  return dayString(d)
}

function minutesOfDay(hhmm) {
  if (!hhmm || !/^\d{2}:\d{2}$/.test(hhmm)) return null
  return parseInt(hhmm.slice(0, 2), 10) * 60 + parseInt(hhmm.slice(3, 5), 10)
}

// Är klockan nu inom läggdags-fönstret? Fönstret får gå över midnatt.
function inBedtime(from, to, now) {
  const f = minutesOfDay(from), t = minutesOfDay(to)
  if (f === null || t === null || f === t) return false
  now = now || new Date()
  const m = now.getHours() * 60 + now.getMinutes()
  return f < t ? (m >= f && m < t) : (m >= f || m < t)
}

const YT_ID = /^[A-Za-z0-9_-]{11}$/

// Tolkar en rad text till { kind: "video"|"playlist"|"channel", id|handle|path }.
function parseYouTube(raw) {
  let s = String(raw || "").trim()
  if (!s) return null
  if (YT_ID.test(s)) return { kind: "video", id: s }
  if (/^(PL|UU|OL|FL|LL|RD)[A-Za-z0-9_-]{10,}$/.test(s)) return { kind: "playlist", id: s }
  if (/^UC[A-Za-z0-9_-]{22}$/.test(s)) return { kind: "channel", id: s }
  if (/^@[\w.\-]+$/.test(s)) s = "https://www.youtube.com/" + s
  if (!/^https?:\/\//i.test(s)) s = "https://" + s

  const m = s.match(/^https?:\/\/([^\/?#]+)([^?#]*)(\?[^#]*)?/i)
  if (!m) return null
  const host = m[1].toLowerCase().replace(/^www\.|^m\.|^music\./, "")
  const path = m[2] || "/"
  const query = {}
  ;(m[3] || "").replace(/^\?/, "").split("&").forEach((kv) => {
    if (!kv) return
    const i = kv.indexOf("=")
    const k = decodeURIComponent(i < 0 ? kv : kv.slice(0, i))
    const v = i < 0 ? "" : decodeURIComponent(kv.slice(i + 1).replace(/\+/g, " "))
    query[k] = v
  })

  if (host === "youtu.be") {
    const id = path.split("/")[1] || ""
    return YT_ID.test(id) ? { kind: "video", id: id } : null
  }
  if (!/(^|\.)youtube(-nocookie)?\.com$/.test(host)) return null

  if (query.v && YT_ID.test(query.v)) return { kind: "video", id: query.v }
  let p = path.match(/^\/(?:embed|shorts|live|v|e)\/([A-Za-z0-9_-]{11})/)
  if (p) return { kind: "video", id: p[1] }
  if (query.list && !/^(RD|LL|WL)/.test(query.list)) return { kind: "playlist", id: query.list }
  p = path.match(/^\/channel\/(UC[A-Za-z0-9_-]{22})/)
  if (p) return { kind: "channel", id: p[1] }
  p = path.match(/^\/(@[^\/]+|c\/[^\/]+|user\/[^\/]+)/)
  if (p) return { kind: "channel", path: "/" + p[1] }
  return null
}

function settings() {
  const list = $app.findRecordsByFilter("settings", "id != ''", "created", 1, 0)
  return list.length ? list[0] : null
}

function str(v) { return v === undefined || v === null ? "" : String(v) }

function clip(s, n) { s = str(s); return s.length > n ? s.slice(0, n - 1) + "…" : s }

// Liten deterministisk slump (mulberry32) så att flödet är stabilt under en dag.
function hash(s) {
  let h = 1779033703 ^ s.length
  for (let i = 0; i < s.length; i++) {
    h = Math.imul(h ^ s.charCodeAt(i), 3432918353)
    h = (h << 13) | (h >>> 19)
  }
  h = Math.imul(h ^ (h >>> 16), 2246822507)
  h = Math.imul(h ^ (h >>> 13), 3266489909)
  return ((h ^= h >>> 16) >>> 0) / 4294967296
}

function nowIso() { return new Date().toISOString().replace("T", " ") }

// Kör fn och svarar med JSON; översätter fel till { code, message }.
function handle(e, fn) {
  let out
  try {
    out = fn()
  } catch (err) {
    if (err && err.__http) return e.json(err.status, { code: err.code, message: err.message })
    const msg = String(err && err.message ? err.message : err)
    if (/no rows in result set/.test(msg)) return e.json(404, { code: "not_found", message: "Hittades inte" })
    $app.logger().error("mysbion", "error", msg)
    return e.json(400, { code: "error", message: msg })
  }
  return e.json(200, out)
}

function body(e) {
  const b = e.requestInfo().body
  return b || {}
}

// Kör ett bakgrundsjobb och sparar resultatet i inställningarna (visas i föräldravyn).
function runJob(name, fn) {
  let status
  try {
    status = fn()
  } catch (err) {
    status = { k: "error", msg: String(err && err.message ? err.message : err) }
  }
  if (typeof status !== "string") status = JSON.stringify(status)
  const s = settings()
  if (s) {
    s.set(name + "_last_run", nowIso())
    s.set(name + "_last_status", clip(status, 2000))
    $app.save(s)
  }
  $app.logger().info("mysbion job", "job", name, "status", status)
  return status
}

module.exports = {
  dayString, today, daysAgo, inBedtime, minutesOfDay,
  parseYouTube, YT_ID, settings, str, clip, hash, nowIso, handle, body, runJob,
}
