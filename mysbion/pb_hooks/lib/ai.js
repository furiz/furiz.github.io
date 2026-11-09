// Dagliga AI-förslag via Claude API (rå HTTP – PocketBase JSVM har inget SDK).
// Claude söker på YouTube med serververktyget web_search och föreslår klipp som
// liknar det ni redan godkänt. Varje förslag kontrolleras via oEmbed och hamnar
// som "pending" så att en förälder alltid godkänner innan barnen ser något.

const U = require(`${__hooks}/lib/util.js`)
const YT = require(`${__hooks}/lib/yt.js`)
const C = require(`${__hooks}/lib/core.js`)

const API_URL = "https://api.anthropic.com/v1/messages"

function callClaude(body) {
  const key = $os.getenv("ANTHROPIC_API_KEY")
  const res = $http.send({
    url: API_URL,
    method: "POST",
    timeout: 300,
    headers: {
      "content-type": "application/json",
      "x-api-key": key,
      "anthropic-version": "2026-10-21",
      "anthropic-beta": "server-side-fallback-2026-07-01",
    },
    body: JSON.stringify(body),
  })
  if (res.statusCode !== 200) {
    let msg = ""
    try { msg = res.json && res.json.error ? res.json.error.message : toString(res.body) } catch (_) {}
    throw new Error("Claude API " + res.statusCode + ": " + U.clip(msg, 300))
  }
  return res.json
}

function buildContext(settings) {
  const programs = $app.findRecordsByFilter("programs", "hidden = false", "sort,name", 0, 0)
  const programNames = programs.map((p) => p.getString("name"))

  // Mest sedda/favoriter först, sedan senast godkända.
  const liked = arrayOf(new DynamicModel({ title: "", channel: "", program: "", score: 0 }))
  $app.db().newQuery(
    "SELECT v.title AS title, v.channel AS channel, COALESCE(p.name,'') AS program, " +
    "(SELECT COUNT(*) FROM favorites f WHERE f.video = v.id) * 3 + (SELECT COUNT(*) FROM sessions s WHERE s.video = v.id AND s.seconds >= 60) AS score " +
    "FROM videos v LEFT JOIN programs p ON p.id = v.program WHERE v.status = 'approved' ORDER BY score DESC, v.approved_at DESC LIMIT 60"
  ).all(liked)

  const rejected = $app.findRecordsByFilter("videos", "status = 'rejected'", "-updated", 30, 0)

  // Vilka språk barnen har i sina profiler (svenska och/eller polska).
  const langs = {}
  for (const c of $app.findRecordsByFilter("children", "id != ''", "", 0, 0)) langs[c.getString("language") || "sv"] = true
  const names = { sv: "svenska", pl: "polska" }

  return {
    languages: Object.keys(langs).map((l) => names[l] || l),
    programs: programNames,
    liked: liked.map((r) => "- " + r.title + " (" + r.channel + (r.program ? ", " + r.program : "") + ")"),
    rejected: rejected.map((r) => "- " + r.getString("title") + " (" + r.getString("channel") + ")"),
    guidance: settings.getString("ai_guidance"),
  }
}

function extractJson(text) {
  const start = text.indexOf("{")
  const end = text.lastIndexOf("}")
  if (start < 0 || end <= start) throw new Error("Inget JSON-svar från Claude")
  return JSON.parse(text.slice(start, end + 1))
}

function run(force) {
  const settings = U.settings()
  if (!settings) return { k: "error", msg: "no settings" }
  if (!$os.getenv("ANTHROPIC_API_KEY")) return { k: "ai_nokey" }
  if (!settings.getBool("ai_enabled") && !force) return { k: "ai_off" }

  const pending = $app.countRecords("videos", $dbx.hashExp({ status: "pending" }))
  if (pending >= 40 && !force) return { k: "ai_skip", n: pending }

  const count = Math.max(1, Math.min(30, settings.getInt("ai_daily_count") || 10))
  const ctx = buildContext(settings)

  const system =
    "Du hjälper svenska föräldrar att hitta YouTube-klipp för barn 0–5 år till en egen, låst barnvy. " +
    "Föräldrarna granskar allt innan barnen ser det. Du ska föreslå konkreta, befintliga YouTube-videor " +
    "(watch-länkar till enskilda klipp, inte kanaler, spellistor eller Shorts) som liknar det familjen redan gillar. " +
    "Använd webbsökningen för att hitta och bekräfta riktiga länkar – hitta aldrig på video-id:n. " +
    "Prioritera tal på barnens språk (anges i uppgiften), lugnt tempo, pedagogiskt eller musikaliskt innehåll och officiella kanaler. " +
    "Undvik unboxing, överraskningsägg, leksaksrecensioner, clickbait, snabba klipp och reklam riktad till barn."

  const user =
    "Hitta " + count + " nya klipp.\n\n" +
    "Barnens språk: " + (ctx.languages.join(" och ") || "svenska") + ". " +
    (ctx.languages.length > 1 ? "Fördela förslagen ungefär jämnt mellan språken (för polska passar t.ex. klassiker som Reksio, Bolek i Lolek, Miś Uszatek och Pszczółka Maja). " : "") +
    "Ange language korrekt för varje klipp (sv = svenska, pl = polska, none = utan tal).\n\n" +
    "Föräldrarnas önskemål:\n" + (ctx.guidance || "(inga)") + "\n\n" +
    "Programkategorier som finns (använd exakt namn, eller tom sträng om inget passar):\n" +
    (ctx.programs.join(", ") || "(inga än)") + "\n\n" +
    "Klipp som familjen redan har godkänt och gillar:\n" + (ctx.liked.join("\n") || "(inga än – föreslå klassiska svenska barnprogram)") + "\n\n" +
    "Klipp som föräldrarna har nekat (föreslå inget liknande):\n" + (ctx.rejected.join("\n") || "(inga)") + "\n\n" +
    "Svara till sist med ENDAST ett JSON-objekt, utan annan text, enligt formatet:\n" +
    '{"videos":[{"url":"https://www.youtube.com/watch?v=XXXXXXXXXXX","title":"…","program":"…","language":"sv|pl|en|none|other","reason":"kort motivering på svenska"}]}'

  const body = {
    model: $os.getenv("CLAUDE_MODEL") || "claude-opus-5-5",
    max_tokens: 16000,
    thinking: { type: "adaptive" },
    output_config: { effort: "medium" },
    fallbacks: "default",
    system: system,
    tools: [{
      type: "web_search_20260209",
      name: "web_search",
      max_uses: 12,
      allowed_domains: ["youtube.com"],
      user_location: { type: "approximate", country: "SE", timezone: "Europe/Stockholm" },
    }],
    messages: [{ role: "user", content: user }],
  }

  let resp = callClaude(body)
  // Serververktyg kan pausa turen – skicka tillbaka och låt servern fortsätta.
  for (let i = 0; i < 4 && resp.stop_reason === "pause_turn"; i++) {
    body.messages = [{ role: "user", content: user }, { role: "assistant", content: resp.content }]
    resp = callClaude(body)
  }
  if (resp.stop_reason === "refusal") return { k: "ai_refusal" }

  const text = (resp.content || []).filter((b) => b.type === "text").map((b) => b.text).join("\n")
  const parsed = extractJson(text)
  const programsByName = {}
  for (const p of $app.findRecordsByFilter("programs", "id != ''", "", 0, 0)) programsByName[p.getString("name").toLowerCase()] = p.id

  let added = 0, dup = 0, bad = 0
  for (const s of (parsed.videos || []).slice(0, count + 5)) {
    const p = U.parseYouTube(s.url)
    if (!p || p.kind !== "video") { bad++; continue }
    if (C.findVideo(p.id)) { dup++; continue }
    const oe = YT.oembed(p.id)
    if (!oe.ok || oe.portrait) { bad++; continue }
    const lang = ["sv", "pl", "en", "none", "other"].indexOf(s.language) >= 0 ? s.language : "other"
    C.createVideo({
      yt_id: p.id, title: oe.title || s.title, channel: oe.author,
      program: programsByName[String(s.program || "").toLowerCase()] || "",
      status: "pending", origin: "ai", language: lang, ai_reason: s.reason || "",
    })
    added++
  }
  return { k: "ai_done", added: added, dup: dup, bad: bad }
}

module.exports = { run }
