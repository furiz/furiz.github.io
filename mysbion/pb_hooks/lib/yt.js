// YouTube-hjälpare utan API-nyckel: oEmbed (titel/finns kvar), RSS (kanaler/spellistor)
// och enkel uppslagning av kanal-id från @handtag. Valfritt: YOUTUBE_API_KEY för
// att importera hela spellistor (RSS ger bara de 15 senaste).

const UA = "Mozilla/5.0 (Mysbion; +https://github.com/furiz/furiz.github.io)"

function decodeXml(s) {
  return String(s || "")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&apos;/g, "'")
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(parseInt(n, 10)))
    .replace(/&amp;/g, "&")
}

function get(url, extraHeaders) {
  const headers = { "User-Agent": UA, "Accept-Language": "sv-SE,sv;q=0.9,en;q=0.8", "Cookie": "SOCS=CAI; CONSENT=YES+1" }
  for (const k in (extraHeaders || {})) headers[k] = extraHeaders[k]
  try {
    const res = $http.send({ url: url, method: "GET", headers: headers, timeout: 20 })
    return { status: res.statusCode, text: toString(res.body), json: res.json }
  } catch (err) {
    return { status: 0, text: "", json: null, error: String(err) }
  }
}

// Kontrollerar att en video finns och får bäddas in.
// ok=true: finns. gone=true: borttagen/privat/inbäddning avstängd (säkert att ta bort).
function oembed(id) {
  const r = get("https://www.youtube.com/oembed?format=json&url=" + encodeURIComponent("https://www.youtube.com/watch?v=" + id))
  if (r.status === 200 && r.json) {
    const w = Number(r.json.width || 0), h = Number(r.json.height || 0)
    return {
      ok: true, gone: false, status: 200,
      title: r.json.title || "", author: r.json.author_name || "",
      portrait: w > 0 && h > w,
    }
  }
  if (r.status === 401 || r.status === 403) return { ok: false, gone: true, status: r.status, code: "embed_off", reason: "Inbäddning är avstängd av YouTube-kanalen" }
  if (r.status === 400 || r.status === 404) return { ok: false, gone: true, status: r.status, code: "not_found", reason: "Videon finns inte längre på YouTube" }
  return { ok: false, gone: false, status: r.status, code: "unreachable", reason: "Kunde inte nå YouTube (" + (r.error || r.status) + ")" }
}

// Senaste ~15 videorna från en kanal eller spellista via RSS.
function rss(kind, id) {
  const url = "https://www.youtube.com/feeds/videos.xml?" + (kind === "channel" ? "channel_id=" : "playlist_id=") + encodeURIComponent(id)
  // YouTubes RSS svarar ibland tillfälligt 404/500 – försök några gånger.
  let r = get(url)
  for (let i = 0; i < 1 && r.status !== 200; i++) {
    sleep(1500 * (i + 1))
    r = get(url)
  }
  if (r.status !== 200) throw new Error("RSS svarade " + (r.error || r.status))
  const xml = r.text
  const feedTitle = (xml.match(/<title>([^<]*)<\/title>/) || [])[1] || ""
  const items = []
  const entries = xml.split("<entry>").slice(1)
  for (const e of entries) {
    const vid = (e.match(/<yt:videoId>([^<]+)<\/yt:videoId>/) || [])[1]
    if (!vid) continue
    const link = (e.match(/<link[^>]*href="([^"]+)"/) || [])[1] || ""
    items.push({
      id: vid,
      title: decodeXml((e.match(/<title>([^<]*)<\/title>/) || [])[1] || ""),
      author: decodeXml((e.match(/<author>\s*<name>([^<]*)<\/name>/) || [])[1] || ""),
      short: link.indexOf("/shorts/") >= 0,
    })
  }
  return { title: decodeXml(feedTitle), items: items }
}

// Hela spellistan via YouTube Data API (bara om YOUTUBE_API_KEY är satt).
// Läser kanalens videoflik eller spellistans sida direkt (ingen nyckel behövs).
// Används i första hand eftersom YouTubes RSS ofta svarar 404. Ger ~30 klipp.
function scrape(kind, id) {
  const url = kind === "channel"
    ? "https://www.youtube.com/channel/" + encodeURIComponent(id) + "/videos"
    : "https://www.youtube.com/playlist?list=" + encodeURIComponent(id)
  const r = get(url)
  if (r.status !== 200) throw new Error("YouTube-sidan svarade " + (r.error || r.status))
  const html = r.text
  const title = decodeXml((html.match(/<meta property="og:title" content="([^"]*)"/) || [])[1] || "")
  const esc = id.replace(/[-_]/g, "\\$&")
  const re = kind === "channel"
    ? /"videoId":"([A-Za-z0-9_-]{11})"/g
    : new RegExp('"videoId":"([A-Za-z0-9_-]{11})","playlistId":"' + esc + '"', "g")
  const seen = {}
  const items = []
  let m
  while ((m = re.exec(html)) && items.length < 60) {
    if (seen[m[1]]) continue
    seen[m[1]] = true
    items.push({ id: m[1], title: "", author: "", short: false })
  }
  if (!items.length) throw new Error("Hittade inga videor på YouTube-sidan")
  return { title: title, items: items }
}

// Senaste klippen: läs sidan först, RSS som reserv.
function latest(kind, id) {
  try {
    return scrape(kind, id)
  } catch (err) {
    try { return rss(kind, id) } catch (_) { throw err }
  }
}

function playlistAll(listId, max) {
  const key = $os.getenv("YOUTUBE_API_KEY")
  if (!key) return null
  const out = []
  let token = ""
  max = max || 300
  while (out.length < max) {
    const r = get("https://www.googleapis.com/youtube/v3/playlistItems?part=snippet&maxResults=50&playlistId=" +
      encodeURIComponent(listId) + "&key=" + encodeURIComponent(key) + (token ? "&pageToken=" + token : ""))
    if (r.status !== 200 || !r.json) throw new Error("YouTube API svarade " + r.status)
    for (const it of (r.json.items || [])) {
      const sn = it.snippet || {}
      const vid = sn.resourceId && sn.resourceId.videoId
      if (!vid || sn.title === "Private video" || sn.title === "Deleted video") continue
      out.push({ id: vid, title: sn.title || "", author: sn.videoOwnerChannelTitle || sn.channelTitle || "", short: false })
    }
    token = r.json.nextPageToken
    if (!token) break
  }
  return out
}

// Slår upp kanal-id (UC…) från t.ex. /@Babblarna genom att läsa kanalsidan.
function resolveChannel(path) {
  const r = get("https://www.youtube.com" + path)
  if (r.status !== 200) throw new Error("Kanalsidan svarade " + (r.error || r.status))
  const html = r.text
  const id =
    (html.match(/<meta itemprop="identifier" content="(UC[A-Za-z0-9_-]{22})"/) || [])[1] ||
    (html.match(/"externalId":"(UC[A-Za-z0-9_-]{22})"/) || [])[1] ||
    (html.match(/<link rel="canonical" href="https:\/\/www\.youtube\.com\/channel\/(UC[A-Za-z0-9_-]{22})"/) || [])[1] ||
    (html.match(/"channelId":"(UC[A-Za-z0-9_-]{22})"/) || [])[1]
  if (!id) throw new Error("Hittade inget kanal-id på sidan (" + path + ")")
  const title = decodeXml((html.match(/<meta property="og:title" content="([^"]*)"/) || [])[1] || "")
  return { id: id, title: title }
}

// ISO 8601-längd (PT1H2M3S) -> sekunder.
function isoSeconds(s) {
  const m = String(s || "").match(/^P(?:(\d+)D)?T?(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$/)
  if (!m) return 0
  return (+m[1] || 0) * 86400 + (+m[2] || 0) * 3600 + (+m[3] || 0) * 60 + (+m[4] || 0)
}

// Längd (sekunder) och om klippet är en direktsändning, för upp till 50 id:n per anrop.
// Kräver YOUTUBE_API_KEY (1 kvotenhet per anrop). Returnerar null utan nyckel.
function details(ids) {
  const key = $os.getenv("YOUTUBE_API_KEY")
  if (!key || !ids.length) return null
  const r = get("https://www.googleapis.com/youtube/v3/videos?part=contentDetails,snippet&id=" +
    ids.slice(0, 50).map(encodeURIComponent).join(",") + "&key=" + encodeURIComponent(key))
  if (r.status !== 200 || !r.json) throw new Error("YouTube API svarade " + r.status)
  const out = {}
  for (const it of (r.json.items || [])) {
    out[it.id] = {
      seconds: isoSeconds(it.contentDetails && it.contentDetails.duration),
      live: !!(it.snippet && it.snippet.liveBroadcastContent && it.snippet.liveBroadcastContent !== "none"),
    }
  }
  return out
}

module.exports = { oembed, rss, scrape, latest, playlistAll, resolveChannel, decodeXml, details, isoSeconds }
