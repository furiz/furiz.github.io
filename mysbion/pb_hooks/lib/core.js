// Kärnlogik: dagens status per barn, "algoritmen" (flödet), start/framsteg för
// tittande, import av länkar/källor, kontroll av döda klipp och statistik.

const U = require(`${__hooks}/lib/util.js`)
const YT = require(`${__hooks}/lib/yt.js`)

// ---------------------------------------------------------------- status --

// En film får inte startas om den inte ryms i dagens återstående tid (+3 min marginal).
// Längden är känd när den hämtats via YouTube-API:t eller när filmen spelats en gång.
const LONG_GRACE = 180
function tooLong(video, st) {
  if (st.seconds_left === null || st.seconds_left === undefined) return false
  const d = video.getInt("duration")
  return d > 0 && d > st.seconds_left + LONG_GRACE
}

function ticketSeconds(settings) {
  const n = settings ? settings.getInt("ticket_seconds") : 0
  return n > 0 ? n : 20
}

// Dagens status för ett barn. Gemensam för alla skärmar eftersom den räknas
// från tittarloggen på servern.
function childStatus(child, settings) {
  const day = U.today()
  const tSec = ticketSeconds(settings)
  // "Nollställ idag": räkna bara visningar efter nollställningen (statistiken behålls).
  let filter = "child = {:c} && day = {:d}"
  const params = { c: child.id, d: day }
  const reset = child.getDateTime("reset_at")
  if (reset && !reset.isZero() && U.dayString(new Date(reset.unix() * 1000)) === day) {
    filter += " && created >= {:r}"
    params.r = reset.string()
  }
  const rows = $app.findRecordsByFilter("sessions", filter, "", 0, 0, params)
  let used = 0, seconds = 0, fastUsed = 0
  const watched = {}
  for (const r of rows) {
    const s = r.getInt("seconds")
    seconds += s
    if (s >= tSec) {
      used++
      watched[r.getString("video")] = true
      if (r.getBool("is_fast")) fastUsed++
    }
  }
  const tTotal = child.getInt("daily_tickets")
  const mTotal = child.getInt("daily_minutes")
  const ticketsLeft = tTotal > 0 ? Math.max(0, tTotal - used) : null
  const minutesUsed = Math.floor(seconds / 60)
  const secondsLeft = mTotal > 0 ? Math.max(0, mTotal * 60 - seconds) : null
  const bedtime = U.inBedtime(child.getString("bedtime_from"), child.getString("bedtime_to"))
  const fastMax = settings ? settings.getInt("fast_per_day") : 1

  let reason = null
  if (bedtime) reason = "bedtime"
  else if (ticketsLeft === 0) reason = "tickets"
  else if (secondsLeft === 0) reason = "minutes"

  return {
    day: day,
    open: reason === null,
    reason: reason,
    bedtime: bedtime,
    bedtime_to: child.getString("bedtime_to"),
    tickets_total: tTotal > 0 ? tTotal : null,
    tickets_used: used,
    tickets_left: ticketsLeft,
    minutes_total: mTotal > 0 ? mTotal : null,
    minutes_used: minutesUsed,
    seconds_left: secondsLeft,
    fast_used: fastUsed,
    fast_max: fastMax,
    fast_blocked: fastUsed >= fastMax,
    watched: watched,
  }
}

function publicStatus(st) {
  const o = {}
  for (const k in st) if (k !== "watched") o[k] = st[k]
  return o
}

// ------------------------------------------------------------- program --

function programMap() {
  const map = {}
  for (const p of $app.findRecordsByFilter("programs", "id != ''", "sort,name", 0, 0)) map[p.id] = p
  return map
}

function programJson(p) {
  const img = p.getString("image")
  return {
    id: p.id,
    name: p.getString("name"),
    emoji: p.getString("emoji"),
    color: p.getString("color"),
    is_fast: p.getBool("is_fast"),
    image: img ? "/api/files/programs/" + p.id + "/" + img + "?thumb=320x200" : "",
  }
}

// Språkläge i barnvyn: svenska visar allt utom polskt material, polska allt utom svenskt.
// (Utan tal, engelska och övriga språk syns alltså i båda lägena.)
function langFilter(lang) {
  return lang === "pl" ? "language != 'sv'" : "language != 'pl'"
}

// Program som har minst en godkänd video i språkläget.
function programsWithContent(lang) {
  const rows = arrayOf(new DynamicModel({ program: "" }))
  $app.db().newQuery("SELECT DISTINCT program FROM videos WHERE status = 'approved' AND " +
    (lang === "pl" ? "language != 'sv'" : "language != 'pl'")).all(rows)
  const set = {}
  for (const r of rows) if (r.program) set[r.program] = true
  return set
}

function allowedSet(child) {
  const ids = child.getStringSlice("allowed_programs") || []
  if (!ids.length) return null
  const s = {}
  for (const id of ids) s[id] = true
  return s
}

function programAllowed(child, programId, programs) {
  const p = programId ? programs[programId] : null
  if (p && p.getBool("hidden")) return false
  const allowed = allowedSet(child)
  if (!allowed) return true
  return !!(programId && allowed[programId])
}

// ---------------------------------------------------------------- flödet --
// Regler (styrs i inställningar per barn/familj):
//  * bara godkända videor, bara tillåtna program
//  * ingen upprepning samma dag (valbart)
//  * "snabba" program max N per dag
//  * svenskt tal prioriteras, favoriter lite oftare, nya klipp lite oftare,
//    nyligen sedda lite mer sällan
//  * programmen blandas så att samma program inte kommer två gånger i rad
//  * slumpen är stabil under dagen (samma ordning vid omladdning)

function feed(child, settings, opts) {
  opts = opts || {}
  const st = childStatus(child, settings)
  const programs = programMap()
  const noRepeat = settings ? settings.getBool("no_repeat") : true

  const favs = {}
  for (const f of $app.findRecordsByFilter("favorites", "child = {:c}", "", 0, 0, { c: child.id })) favs[f.getString("video")] = true

  // Senaste veckans tittande: hur nyligen och hur mycket per program.
  const since = U.daysAgo(7)
  const recent = {}
  const progSecs = {}
  let totalSecs = 0
  for (const r of $app.findRecordsByFilter("sessions", "child = {:c} && day >= {:d}", "", 0, 0, { c: child.id, d: since })) {
    const v = r.getString("video"), s = r.getInt("seconds")
    recent[v] = (recent[v] || 0) + 1
    const p = r.getString("program")
    if (p) { progSecs[p] = (progSecs[p] || 0) + s; totalSecs += s }
  }

  let filter = "status = 'approved' && " + langFilter(opts.lang)
  const params = {}
  if (opts.program) { filter += " && program = {:p}"; params.p = opts.program }
  const vids = $app.findRecordsByFilter("videos", filter, "", 0, 0, params)

  const seed = child.id + st.day
  const now = Date.now()
  const out = []
  for (const v of vids) {
    const pid = v.getString("program")
    if (!programAllowed(child, pid, programs)) continue
    const isFav = !!favs[v.id]
    if (opts.favorites && !isFav) continue
    const p = pid ? programs[pid] : null
    const isFast = !!(p && p.getBool("is_fast"))

    let locked = null
    if (noRepeat && st.watched[v.id]) locked = "seen"
    else if (isFast && st.fast_blocked) locked = "fast"
    else if (tooLong(v, st)) locked = "long"
    if (locked && !opts.favorites) continue // dolda i vanliga flödet, gråa under favoriter

    let score = U.hash(seed + v.id)
    if (isFav) score += 0.3
    const appr = v.getDateTime("approved_at")
    if (appr && !appr.isZero() && now - appr.unix() * 1000 < 3 * 86400000) score += 0.15
    if (recent[v.id]) score -= Math.min(0.4, 0.15 * recent[v.id])
    if (pid && totalSecs > 0) score += 0.1 * ((progSecs[pid] || 0) / totalSecs)

    out.push({
      id: v.id,
      yt: v.getString("yt_id"),
      title: v.getString("title"),
      program: pid,
      fav: isFav,
      fast: isFast,
      locked: locked,
      score: score,
    })
  }

  out.sort((a, b) => b.score - a.score)

  // Blanda programmen: välj högst poäng som inte är samma program som förra.
  const mixed = []
  const pool = out.slice()
  let last = null
  while (pool.length) {
    let idx = 0
    if (!opts.program) {
      for (let i = 0; i < Math.min(pool.length, 8); i++) {
        if (pool[i].program !== last) { idx = i; break }
      }
    }
    const it = pool.splice(idx, 1)[0]
    last = it.program
    delete it.score
    mixed.push(it)
  }
  if (opts.favorites) mixed.sort((a, b) => (a.locked ? 1 : 0) - (b.locked ? 1 : 0))

  const limit = opts.limit || (opts.program || opts.favorites ? 120 : 36)
  return { status: publicStatus(st), videos: mixed.slice(0, limit) }
}

// -------------------------------------------------------- start/framsteg --

// Kastas av logiken och översätts till JSON-svar i bion.pb.js (se respond()).
function httpError(status, code, message) {
  return { __http: true, status: status, code: code, message: message }
}

function startSession(auth, childId, videoId) {
  const settings = U.settings()
  let child, video
  try { child = $app.findRecordById("children", childId) } catch (_) { throw httpError(404, "no_child", "Barnet finns inte") }
  try { video = $app.findRecordById("videos", videoId) } catch (_) { throw httpError(404, "no_video", "Videon finns inte") }

  const isDevice = auth.collection().name === "devices"
  if (isDevice) {
    const locked = auth.getString("child")
    if (locked && locked !== child.id) throw httpError(403, "wrong_child", "Den här skärmen är låst till ett annat barn")
  }
  if (video.getString("status") !== "approved") throw httpError(403, "not_approved", "Videon är inte godkänd")

  const programs = programMap()
  const pid = video.getString("program")
  if (!programAllowed(child, pid, programs)) throw httpError(403, "program", "Programmet är inte tillåtet")
  const isFast = !!(pid && programs[pid] && programs[pid].getBool("is_fast"))

  const st = childStatus(child, settings)
  if (!st.open) throw httpError(403, st.reason, "Bion är stängd")
  if ((settings ? settings.getBool("no_repeat") : true) && st.watched[video.id]) throw httpError(409, "seen", "Redan sett idag")
  if (isFast && st.fast_blocked) throw httpError(409, "fast", "Snabba program är slut för idag")
  if (tooLong(video, st)) throw httpError(409, "long", "Filmen är för lång för tiden som är kvar")

  const col = $app.findCollectionByNameOrId("sessions")
  const s = new Record(col)
  s.set("child", child.id)
  s.set("video", video.id)
  s.set("program", pid)
  if (isDevice) s.set("device", auth.id)
  s.set("day", st.day)
  s.set("seconds", 0)
  s.set("is_fast", isFast)
  s.set("completed", false)
  $app.save(s)

  return { session: s.id, status: publicStatus(st), finish_current: settings ? settings.getBool("finish_current") : true }
}

function progress(auth, sessionId, seconds, completed, duration) {
  let s
  try { s = $app.findRecordById("sessions", sessionId) } catch (_) { throw httpError(404, "no_session", "Okänd visning") }
  const isDevice = auth.collection().name === "devices"
  if (isDevice && s.getString("device") !== auth.id) throw httpError(403, "forbidden", "Fel skärm")

  // Rimlighetskontroll: inte fler sekunder än verklig tid sedan start (+ marginal).
  const created = s.getDateTime("created").unix()
  const elapsed = Math.floor(Date.now() / 1000) - created + 60
  const secs = Math.max(s.getInt("seconds"), Math.min(Math.max(0, Math.floor(Number(seconds) || 0)), elapsed))
  s.set("seconds", secs)
  if (completed) s.set("completed", true)
  $app.save(s)

  const d = Math.floor(Number(duration) || 0)
  if (d > 0 && d < 6 * 3600) {
    try {
      const v = $app.findRecordById("videos", s.getString("video"))
      if (v.getInt("duration") !== d) { v.set("duration", d); $app.save(v) }
    } catch (_) {}
  }

  const settings = U.settings()
  const child = $app.findRecordById("children", s.getString("child"))
  return { status: publicStatus(childStatus(child, settings)) }
}

function toggleFavorite(auth, childId, videoId, on) {
  if (auth.collection().name === "devices") {
    const locked = auth.getString("child")
    if (locked && locked !== childId) throw httpError(403, "wrong_child", "Fel barn")
  }
  $app.findRecordById("children", childId)
  $app.findRecordById("videos", videoId)
  const existing = $app.findRecordsByFilter("favorites", "child = {:c} && video = {:v}", "", 1, 0, { c: childId, v: videoId })
  if (on && !existing.length) {
    const f = new Record($app.findCollectionByNameOrId("favorites"))
    f.set("child", childId)
    f.set("video", videoId)
    $app.save(f)
  } else if (!on && existing.length) {
    $app.delete(existing[0])
  }
  return { fav: !!on }
}

// ------------------------------------------------------------ videor/import --

function findVideo(ytId) {
  const r = $app.findRecordsByFilter("videos", "yt_id = {:y}", "", 1, 0, { y: ytId })
  return r.length ? r[0] : null
}

function createVideo(data) {
  const v = new Record($app.findCollectionByNameOrId("videos"))
  v.set("yt_id", data.yt_id)
  v.set("title", U.clip(data.title, 300))
  v.set("channel", U.clip(data.channel, 200))
  if (data.program) v.set("program", data.program)
  v.set("status", data.status)
  v.set("origin", data.origin)
  if (data.source) v.set("source", data.source)
  v.set("language", data.language || "sv")
  if (data.ai_reason) v.set("ai_reason", U.clip(data.ai_reason, 1000))
  if (data.status === "approved") v.set("approved_at", U.nowIso())
  v.set("checked", U.nowIso())
  $app.save(v)
  return v
}

function syncSource(src, full) {
  const kind = src.getString("kind"), id = src.getString("yt_id")
  let items = null
  let title = ""
  if (full) {
    const listId = kind === "channel" ? "UU" + id.slice(2) : id
    try { items = YT.playlistAll(listId, 300) } catch (err) { items = null }
  }
  if (!items) {
    const feedRes = YT.latest(kind, id)
    items = feedRes.items
    title = feedRes.title
  }
  if (title && !src.getString("title")) src.set("title", U.clip(title, 200))

  const status = src.getBool("auto_approve") ? "approved" : "pending"
  let added = 0, skipped = 0
  for (const it of items) {
    if (it.short || findVideo(it.id)) { skipped++; continue }
    const oe = YT.oembed(it.id)
    if (!oe.ok || oe.portrait) { skipped++; continue } // ej inbäddningsbar eller Shorts
    createVideo({
      yt_id: it.id, title: oe.title || it.title, channel: oe.author || it.author,
      program: src.getString("program"), status: status, origin: "source",
      source: src.id, language: src.getString("language") || "sv",
    })
    added++
  }
  if (added) { try { fillDurations(added + 20) } catch (_) {} }
  src.set("last_synced", U.nowIso())
  src.set("last_error", "")
  $app.save(src)
  return { added: added, skipped: skipped }
}

function syncAll() {
  const res = []
  for (const src of $app.findRecordsByFilter("sources", "active = true", "", 0, 0)) {
    try {
      const r = syncSource(src, false)
      res.push({ t: src.getString("title") || src.getString("yt_id"), added: r.added })
    } catch (err) {
      src.set("last_error", U.clip(String(err), 1000))
      $app.save(src)
      res.push({ t: src.getString("title") || src.getString("yt_id"), err: true })
    }
  }
  return { k: "sync", items: res }
}

// Tolkar inklistrad text (en eller flera länkar) och lägger till.
function addLinks(text, opts) {
  opts = opts || {}
  const tokens = String(text || "").split(/[\s,]+/).filter((t) => t)
  const results = []
  for (const tok of tokens.slice(0, 50)) {
    const p = U.parseYouTube(tok)
    if (!p) { results.push({ input: tok, ok: false, code: "unknown_link" }); continue }
    try {
      if (p.kind === "video") results.push(addOneVideo(tok, p.id, opts))
      else results.push(addSource(tok, p, opts))
    } catch (err) {
      const msg = String(err && err.message ? err.message : err)
      results.push({ input: tok, ok: false, code: /kanal-id|Kanalsidan/.test(msg) ? "no_channel" : "error", message: msg })
    }
  }
  try { fillDurations(100) } catch (_) {}
  return results
}

function addOneVideo(input, ytId, opts) {
  const existing = findVideo(ytId)
  if (existing) {
    const st = existing.getString("status")
    if (st !== "approved") {
      existing.set("status", "approved")
      existing.set("approved_at", U.nowIso())
      if (opts.program) existing.set("program", opts.program)
      $app.save(existing)
      return { input: input, ok: true, kind: "video", title: existing.getString("title"), code: "exists_approved" }
    }
    return { input: input, ok: true, kind: "video", title: existing.getString("title"), code: "exists" }
  }
  const oe = YT.oembed(ytId)
  if (!oe.ok) return { input: input, ok: false, code: oe.code, message: oe.reason }
  const v = createVideo({
    yt_id: ytId, title: oe.title, channel: oe.author, program: opts.program || "",
    status: "approved", origin: "manual", language: opts.language || "sv",
  })
  return { input: input, ok: true, kind: "video", id: v.id, title: oe.title, code: oe.portrait ? "added_short" : "added" }
}

function addSource(input, p, opts) {
  let id = p.id, title = ""
  if (p.kind === "channel" && !id) {
    const ch = YT.resolveChannel(p.path)
    id = ch.id
    title = ch.title
  }
  const exists = $app.findRecordsByFilter("sources", "kind = {:k} && yt_id = {:y}", "", 1, 0, { k: p.kind, y: id })
  let src
  if (exists.length) {
    src = exists[0]
  } else {
    src = new Record($app.findCollectionByNameOrId("sources"))
    src.set("kind", p.kind)
    src.set("yt_id", id)
    src.set("title", U.clip(title, 200))
    src.set("url", p.kind === "channel" ? "https://www.youtube.com/channel/" + id : "https://www.youtube.com/playlist?list=" + id)
    if (opts.program) src.set("program", opts.program)
    src.set("language", opts.language || "sv")
    src.set("auto_approve", opts.auto_approve !== false)
    src.set("active", true)
    $app.save(src)
  }
  const r = syncSource(src, true)
  return {
    input: input, ok: true, kind: p.kind, id: src.id, title: src.getString("title"),
    code: exists.length ? "source_exists" : "source_added", n: r.added, auto: src.getBool("auto_approve"),
  }
}

// ------------------------------------------------------- döda klipp ---------

// Hämta längd för klipp som saknar den (kräver YOUTUBE_API_KEY). Direktsändningar
// (oändligt långa) tas bort ur bion.
function fillDurations(limit) {
  if (!$os.getenv("YOUTUBE_API_KEY")) return 0
  const vids = $app.findRecordsByFilter("videos", "duration = 0 && (status = 'approved' || status = 'pending')", "-created", limit || 1000, 0)
  let done = 0
  for (let i = 0; i < vids.length; i += 50) {
    const batch = vids.slice(i, i + 50)
    let info
    try { info = YT.details(batch.map((v) => v.getString("yt_id"))) } catch (_) { break }
    if (!info) break
    for (const v of batch) {
      const d = info[v.getString("yt_id")]
      if (!d) continue
      if (d.live) {
        v.set("status", "removed")
        v.set("removed_reason", "live")
      } else if (d.seconds > 0) {
        v.set("duration", d.seconds)
      } else continue
      $app.save(v)
      done++
    }
  }
  return done
}

function checkAll(limit) {
  const vids = $app.findRecordsByFilter("videos", "status = 'approved' || status = 'pending'", "checked", limit || 2000, 0)
  let ok = 0, removed = 0, failed = 0, failStreak = 0
  for (const v of vids) {
    const r = YT.oembed(v.getString("yt_id"))
    if (r.ok) {
      ok++
      failStreak = 0
      v.set("checked", U.nowIso())
      if (!v.getString("title") && r.title) v.set("title", U.clip(r.title, 300))
      $app.save(v)
    } else if (r.gone) {
      removed++
      failStreak = 0
      v.set("status", "removed")
      v.set("removed_reason", r.code)
      v.set("checked", U.nowIso())
      $app.save(v)
    } else {
      failed++
      if (++failStreak >= 5) break // YouTube verkar onåbart – försök igen nästa natt
    }
  }
  fillDurations()
  return { k: "check", total: ok + removed, ok: ok, removed: removed, failed: failed }
}

// ------------------------------------------------------------ statistik ----

function stats(days) {
  days = Math.max(1, Math.min(90, days || 14))
  const from = U.daysAgo(days - 1)
  const tSec = ticketSeconds(U.settings())
  const db = $app.db()

  const perDay = arrayOf(new DynamicModel({ day: "", child: "", secs: 0, cnt: 0 }))
  db.newQuery("SELECT day, child, COALESCE(SUM(seconds),0) AS secs, SUM(CASE WHEN seconds >= {:t} THEN 1 ELSE 0 END) AS cnt FROM sessions WHERE day >= {:from} GROUP BY day, child ORDER BY day")
    .bind({ from: from, t: tSec }).all(perDay)

  const perProgram = arrayOf(new DynamicModel({ program: "", name: "", secs: 0 }))
  db.newQuery("SELECT s.program AS program, COALESCE(p.name,'Utan program') AS name, COALESCE(SUM(s.seconds),0) AS secs FROM sessions s LEFT JOIN programs p ON p.id = s.program WHERE s.day >= {:from} GROUP BY s.program ORDER BY secs DESC")
    .bind({ from: from }).all(perProgram)

  const top = arrayOf(new DynamicModel({ video: "", title: "", yt_id: "", cnt: 0, secs: 0 }))
  db.newQuery("SELECT s.video AS video, COALESCE(v.title,'') AS title, COALESCE(v.yt_id,'') AS yt_id, SUM(CASE WHEN s.seconds >= {:t} THEN 1 ELSE 0 END) AS cnt, COALESCE(SUM(s.seconds),0) AS secs FROM sessions s LEFT JOIN videos v ON v.id = s.video WHERE s.day >= {:from} GROUP BY s.video ORDER BY secs DESC LIMIT 15")
    .bind({ from: from, t: tSec }).all(top)

  const recent = arrayOf(new DynamicModel({ created: "", child: "", title: "", yt_id: "", secs: 0, completed: false, device: "" }))
  db.newQuery("SELECT s.created AS created, COALESCE(c.name,'') AS child, COALESCE(v.title,'') AS title, COALESCE(v.yt_id,'') AS yt_id, s.seconds AS secs, s.completed AS completed, COALESCE(d.name,'') AS device FROM sessions s LEFT JOIN children c ON c.id = s.child LEFT JOIN videos v ON v.id = s.video LEFT JOIN devices d ON d.id = s.device WHERE s.seconds > 0 ORDER BY s.created DESC LIMIT 40")
    .all(recent)

  const settings = U.settings()
  const children = $app.findRecordsByFilter("children", "id != ''", "sort,name", 0, 0).map((c) => ({
    id: c.id, name: c.getString("name"), emoji: c.getString("emoji"), color: c.getString("color"),
    today: publicStatus(childStatus(c, settings)),
  }))

  const counts = {}
  for (const st of ["pending", "approved", "rejected", "removed"]) {
    counts[st] = $app.countRecords("videos", $dbx.hashExp({ status: st }))
  }

  return {
    from: from, today: U.today(), days: days,
    children: children,
    per_day: perDay.map((r) => ({ day: r.day, child: r.child, secs: r.secs, cnt: r.cnt })),
    per_program: perProgram.map((r) => ({ program: r.program, name: r.name, secs: r.secs })),
    top: top.map((r) => ({ video: r.video, title: r.title, yt_id: r.yt_id, cnt: r.cnt, secs: r.secs })),
    recent: recent.map((r) => ({ created: r.created, child: r.child, title: r.title, yt_id: r.yt_id, secs: r.secs, completed: r.completed, device: r.device })),
    counts: counts,
    jobs: settings ? {
      ai_enabled: settings.getBool("ai_enabled"),
      ai_configured: !!$os.getenv("ANTHROPIC_API_KEY"),
      ai_last_run: settings.getString("ai_last_run"), ai_last_status: settings.getString("ai_last_status"),
      check_last_run: settings.getString("check_last_run"), check_last_status: settings.getString("check_last_status"),
      sync_last_run: settings.getString("sync_last_run"), sync_last_status: settings.getString("sync_last_status"),
    } : {},
  }
}

module.exports = {
  childStatus, publicStatus, programMap, langFilter, programsWithContent, programJson, programAllowed, feed,
  startSession, progress, toggleFavorite, addLinks, syncSource, syncAll, checkAll,
  stats, findVideo, fillDurations, createVideo, httpError,
}
