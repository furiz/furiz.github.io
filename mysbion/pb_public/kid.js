import { request, store, h, clear, thumb } from "./api.js"

const DEV_KEY = "mysbion.device"
const app = document.getElementById("app")

let dev = store.get(DEV_KEY)          // { email, password, token, name }
let state = null                      // svar från /api/bion/state
let child = null                      // valt barn (från state.children)
let current = ""                      // "" = allt, "fav" = favoriter, annars program-id
let feed = null                       // { status, videos }
let player = null                     // aktiv spelare (objekt nedan)
let refreshTimer = null

// ------------------------------------------------------------------ API ---

async function deviceLogin() {
  const r = await request("POST", "/api/collections/devices/auth-with-password", {
    body: { identity: dev.email, password: dev.password },
  })
  dev.token = r.token
  store.set(DEV_KEY, dev)
}

async function api(method, path, body, extra = {}) {
  if (!dev || !dev.email) throw Object.assign(new Error("unpaired"), { unpaired: true })
  if (!dev.token) {
    try { await deviceLogin() } catch (e) { if (e.status === 400 || e.status === 404) unpair(); throw e }
  }
  try {
    return await request(method, path, { token: dev.token, body, ...extra })
  } catch (e) {
    if (e.status !== 401) throw e
    try { await deviceLogin() } catch (e2) { if (e2.status === 400 || e2.status === 404) unpair(); throw e2 }
    return request(method, path, { token: dev.token, body, ...extra })
  }
}

function unpair() {
  store.del(DEV_KEY)
  dev = null
}

function rememberChild(id) {
  try { id ? sessionStorage.setItem("mysbion.child", id) : sessionStorage.removeItem("mysbion.child") } catch {}
}
function rememberedChild() {
  try { return sessionStorage.getItem("mysbion.child") } catch { return null }
}

// ----------------------------------------------------------- uppstart ---

async function boot() {
  clearInterval(refreshTimer)
  if (!dev) return renderPair()
  clear(app).append(h("div.loading", h("span", "🍿")))
  try {
    state = await api("GET", "/api/bion/state")
  } catch (e) {
    if (!dev) return renderPair()
    return renderError("Kan inte nå bion just nu", e.message)
  }
  document.title = state.title || "Mysbion"
  if (!state.children.length) return renderError("Inga barn finns ännu", "Lägg till barn i föräldravyn.")
  const remembered = rememberedChild()
  const pick = state.children.length === 1 ? state.children[0] : state.children.find((c) => c.id === remembered)
  if (!pick) return renderWho()
  selectChild(pick)
}

function selectChild(c) {
  child = c
  rememberChild(c.id)
  current = ""
  renderHome()
  loadFeed()
  clearInterval(refreshTimer)
  refreshTimer = setInterval(() => { if (!player && document.visibilityState === "visible") loadFeed(true) }, 60000)
}

// ------------------------------------------------------------ vyer -------

function renderError(title, text) {
  clear(app).append(
    h("div.closed",
      h("div.big", "🎪"),
      h("h2", title),
      h("p", text || ""),
      h("button.btn-big", { onclick: () => boot() }, "Försök igen"),
      lockButton({ position: "fixed", right: "18px", top: "calc(18px + env(safe-area-inset-top))" }),
    ),
  )
}

function renderWho() {
  clear(app).append(
    h("div.curtain"),
    h("div.who",
      h("h1", "Vem ska titta? 🍿"),
      h("div.kids", state.children.map((c) =>
        h("button.kid", { style: { "--kc": c.color || pastel(c.name) }, onclick: () => selectChild(c) },
          h("div.face", c.emoji || "🙂"),
          h("div.kname", c.name),
        ),
      )),
    ),
    lockButton({ position: "fixed", right: "18px", top: "calc(30px + env(safe-area-inset-top))" }),
  )
}

let el = {}

function renderHome() {
  el = {}
  el.status = h("div.statusbox")
  el.programs = h("div.programs")
  el.grid = h("div.grid")
  el.closed = h("div")
  clear(app).append(
    h("div.curtain"),
    h("header.top",
      h("div.marquee", state.title || "Mysbion"),
      h("div.moon", { hidden: new Date().getHours() < 17 }, "🌙"),
      h("div.spacer"),
      el.status,
      h("div.who-btn", { title: child.name, style: { background: child.color || pastel(child.name) } }, child.emoji || "🙂"),
      lockButton(),
    ),
    el.programs,
    el.grid,
    el.closed,
  )
  renderPrograms()
}

function renderPrograms() {
  const items = [
    { id: "", name: "Allt", emoji: "🎬", color: "#6c4fd8" },
    { id: "fav", name: "Favoriter", emoji: "❤️", color: "#ff4d7d" },
    ...child.programs,
  ]
  clear(el.programs).append(...items.map((p) =>
    h("button.prog" + (current === p.id ? ".on" : ""), {
      onclick: () => { current = p.id; renderPrograms(); loadFeed() },
      "aria-pressed": current === p.id ? "true" : "false",
    },
      h("div.pimg", { style: { "--pc": p.color || pastel(p.name) } },
        p.image ? h("img", { src: p.image, alt: "", loading: "lazy" }) : (p.emoji || "📺")),
      h("div.pname", p.name),
    ),
  ))
}

function renderStatus(st) {
  const box = el.status
  if (!box) return
  clear(box)
  if (st.minutes_total) {
    const mins = Math.ceil((st.seconds_left || 0) / 60)
    box.append(h("div.timeleft", "⏰ " + mins + " min"))
  }
  if (st.tickets_total) {
    const t = h("div.tickets", { "aria-label": st.tickets_left + " biljetter kvar" })
    for (let i = 0; i < st.tickets_total; i++) t.append(h("div.ticket" + (i < st.tickets_left ? "" : ".used")))
    box.append(t)
  }
  clear(el.closed)
  if (!st.open) el.closed.append(closedScreen(st))
}

function closedScreen(st) {
  const msg = {
    bedtime: ["🌙", "Sov gott!", st.bedtime_to ? "Bion öppnar igen kl " + st.bedtime_to : "Bion har stängt för natten"],
    tickets: ["🎟️", "Biljetterna är slut", "Imorgon får du nya biljetter!"],
    minutes: ["⏰", "Bion har stängt för idag", "Imorgon öppnar den igen!"],
  }[st.reason] || ["🎪", "Bion är stängd", ""]
  return h("div.closed",
    h("div.big", msg[0]),
    h("h2", msg[1]),
    h("p", msg[2]),
    lockButton({ position: "fixed", right: "18px", top: "calc(18px + env(safe-area-inset-top))" }),
  )
}

async function loadFeed(silent) {
  if (!child) return
  const q = new URLSearchParams({ child: child.id })
  if (current === "fav") q.set("fav", "1")
  else if (current) q.set("program", current)
  try {
    feed = await api("GET", "/api/bion/feed?" + q)
  } catch (e) {
    if (!dev) return renderPair()
    if (!silent) toast("Hoppsan, försök igen")
    return
  }
  renderStatus(feed.status)
  renderGrid()
}

function renderGrid() {
  clear(el.grid)
  if (!feed.videos.length) {
    el.grid.append(h("div.empty", { style: { gridColumn: "1 / -1" } },
      h("span.big", current === "fav" ? "💛" : "🍿"),
      current === "fav" ? "Tryck på hjärtat på en film för att spara den här" : "Inga filmer här just nu",
    ))
    return
  }
  feed.videos.forEach((v, i) => {
    const heart = h("button.heart" + (v.fav ? ".on" : ""), {
      "aria-label": v.fav ? "Ta bort favorit" : "Spara som favorit",
      onclick: (ev) => { ev.stopPropagation(); toggleFav(v, heart) },
    }, v.fav ? "♥" : "♡")
    const card = h("button.card" + (v.locked ? ".locked" : ""), {
      style: { animationDelay: Math.min(i, 12) * 30 + "ms" },
      onclick: () => onCard(v),
    },
      h("img.thumb", { src: thumb(v.yt), alt: "", loading: i < 9 ? "eager" : "lazy" }),
      v.locked ? h("div.badge", v.locked === "seen" ? "💤 Sett idag" : "⏳ Imorgon") : null,
      heart,
      h("div.play"),
      h("div.title", v.title),
    )
    el.grid.append(card)
  })
}

async function toggleFav(v, btn) {
  const on = !v.fav
  v.fav = on
  btn.classList.toggle("on", on)
  btn.textContent = on ? "♥" : "♡"
  try { await api("POST", "/api/bion/favorite", { child: child.id, video: v.id, on }) } catch { toast("Det gick inte") }
}

function onCard(v) {
  if (v.locked === "seen") return toast("Den har du redan sett idag 💤")
  if (v.locked === "fast") return toast("Den filmen kan du se imorgon ⏳")
  if (feed && !feed.status.open) return
  openPlayer(v)
}

// ------------------------------------------------------------ spelaren --

let ytReady = null
function loadYT() {
  if (window.YT && window.YT.Player) return Promise.resolve()
  if (ytReady) return ytReady
  ytReady = new Promise((resolve, reject) => {
    window.onYouTubeIframeAPIReady = resolve
    const s = document.createElement("script")
    s.src = "https://www.youtube.com/iframe_api"
    s.onerror = () => { ytReady = null; reject(new Error("YouTube kunde inte laddas")) }
    document.head.append(s)
  })
  return ytReady
}

function openPlayer(v) {
  const P = {
    video: v, session: null, yt: null, started: false, playing: false, ended: false,
    watched: 0, reported: 0, duration: 0, finishCurrent: true, stopAfter: false, timer: null, fadeTimer: null,
  }
  player = P

  const holder = h("div")
  const shield = h("div.shield",
    h("div.bar.b-top"), h("div.bar.b-bottom"), h("div.bar.b-left"), h("div.bar.b-right"))
  const cover = h("div.cover.hidden", { style: { backgroundImage: `url(${thumb(v.yt, "hq")})` } },
    h("button.bigplay", { "aria-label": "Spela", onclick: (ev) => { ev.stopPropagation(); resume() } }))
  const bar = h("i")
  const pauseBtn = h("button.ctl.pause", { "aria-label": "Pausa", onclick: (ev) => { ev.stopPropagation(); P.playing ? pause() : resume() } })
  const controls = h("div.controls",
    h("button.ctl.home", { "aria-label": "Tillbaka", onclick: (ev) => { ev.stopPropagation(); closePlayer() } }, "🏠"),
    pauseBtn,
    h("div.progress", bar),
  )
  const frame = h("div.frame", holder, shield, cover, controls)
  const root = h("div.player", frame)
  document.body.append(root)
  P.root = root; P.pauseBtn = pauseBtn; P.cover = cover; P.shield = shield; P.controls = controls; P.bar = bar; P.frame = frame

  shield.addEventListener("click", () => showControls())

  const create = () => {
    P.yt = new YT.Player(holder, {
      videoId: v.yt,
      host: "https://www.youtube-nocookie.com",
      playerVars: {
        autoplay: 1, controls: 0, disablekb: 1, fs: 0, rel: 0, modestbranding: 1,
        playsinline: 1, iv_load_policy: 3, cc_load_policy: 0, hl: "sv", origin: location.origin,
      },
      events: {
        onReady: () => { try { P.yt.playVideo() } catch {} },
        onStateChange: (ev) => onState(P, ev.data),
        onError: (ev) => { console.warn("YouTube-fel", ev && ev.data); showEnd(P, "broken") },
      },
    })
  }
  if (window.YT && window.YT.Player) create()
  else loadYT().then(create, () => showEnd(P, "broken"))

  api("POST", "/api/bion/start", { child: child.id, video: v.id }).then((r) => {
    if (player !== P) return
    P.session = r.session
    P.finishCurrent = r.finish_current !== false
    P.status = r.status
  }).catch((e) => {
    if (player !== P) return
    destroyPlayer()
    const msg = { seen: "Den har du redan sett idag 💤", fast: "Den filmen kan du se imorgon ⏳" }[e.code]
    toast(msg || "Bion är stängd just nu")
    loadFeed(true)
  })

  P.timer = setInterval(() => tick(P), 1000)
  showControls()
}

function onState(P, s) {
  if (player !== P) return
  const YS = window.YT.PlayerState
  if (s === YS.PLAYING) {
    P.playing = true
    if (!P.started) { P.started = true; P.shield.classList.add("full") }
    P.cover.classList.add("hidden")
    P.pauseBtn.className = "ctl pause"
    try { P.duration = Math.round(P.yt.getDuration() || 0) } catch {}
    showControls()
  } else if (s === YS.PAUSED) {
    P.playing = false
    P.cover.classList.remove("hidden")
    P.pauseBtn.className = "ctl playic"
    showControls()
    report(P)
  } else if (s === YS.ENDED) {
    P.playing = false
    P.ended = true
    report(P, true)
    showEnd(P, "done")
  }
}

function tick(P) {
  if (player !== P) return
  if (P.playing) {
    P.watched++
    try {
      const d = P.yt.getDuration(), t = P.yt.getCurrentTime()
      if (d > 0) P.bar.style.width = Math.min(100, (t / d) * 100) + "%"
    } catch {}
    if (P.watched - P.reported >= 15) report(P)
    // Tiden tog slut mitt i en film?
    const st = P.status
    if (st && st.seconds_left !== null && st.seconds_left !== undefined) {
      const left = st.seconds_left - (P.watched - (P.statusAt || 0))
      if (left <= 0 && !P.finishCurrent && !P.stopAfter) {
        P.stopAfter = true
        try { P.yt.pauseVideo() } catch {}
        report(P)
        showEnd(P, "time")
      }
    }
  }
}

async function report(P, completed, keepalive) {
  if (!P.session) return
  P.reported = P.watched
  try {
    const r = await api("POST", "/api/bion/progress", {
      session: P.session, seconds: P.watched, completed: !!completed, duration: P.duration || undefined,
    }, { keepalive: !!keepalive })
    P.status = r.status
    P.statusAt = P.watched
  } catch {}
}

function pause() { try { player && player.yt && player.yt.pauseVideo() } catch {} }
function resume() { try { player && player.yt && player.yt.playVideo() } catch {} }

function showControls() {
  const P = player
  if (!P) return
  P.controls.classList.remove("faded")
  clearTimeout(P.fadeTimer)
  P.fadeTimer = setTimeout(() => { if (player === P && P.playing) P.controls.classList.add("faded") }, 3500)
}

function showEnd(P, kind) {
  if (player !== P) return
  clearInterval(P.timer)
  try { P.yt && P.yt.stopVideo && P.yt.stopVideo() } catch {}
  const st = P.status || (feed && feed.status) || {}
  const tickets = h("div.tickets")
  if (st.tickets_total) {
    const left = Math.max(0, (st.tickets_left ?? 0))
    for (let i = 0; i < st.tickets_total; i++) tickets.append(h("div.ticket" + (i < left ? "" : ".used")))
  }
  const msg = {
    done: ["🎉", "Slut!"],
    time: ["⏰", "Nu är tiden slut för idag"],
    broken: ["🙈", "Den filmen fungerar inte just nu"],
  }[kind]
  const card = h("div.endcard",
    h("div.big", msg[0]),
    h("h2", msg[1]),
    st.tickets_total ? tickets : null,
    h("button.btn-big", { onclick: () => closePlayer() }, "Tillbaka till bion"),
  )
  P.frame.append(card)
  P.autoClose = setTimeout(() => closePlayer(), kind === "done" ? 12000 : 20000)
}

function destroyPlayer() {
  const P = player
  if (!P) return
  player = null
  clearInterval(P.timer)
  clearTimeout(P.fadeTimer)
  clearTimeout(P.autoClose)
  try { P.yt && P.yt.destroy && P.yt.destroy() } catch {}
  P.root.remove()
}

function closePlayer() {
  const P = player
  if (!P) return
  if (!P.ended) report(P, false)
  destroyPlayer()
  loadFeed(true)
}

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden" && player) {
    pause()
    report(player, false, true)
  } else if (document.visibilityState === "visible" && !player && child) {
    loadFeed(true)
  }
})

// --------------------------------------------------------- vuxen-spärr --

function lockButton(style) {
  const btn = h("button.lock-btn", { "aria-label": "För vuxna (håll inne)", style: style || null }, h("span.ring"), "🔒")
  let t = null
  const start = (ev) => {
    ev.preventDefault()
    btn.classList.add("holding")
    t = setTimeout(() => { btn.classList.remove("holding"); showGate() }, 1400)
  }
  const stop = () => { clearTimeout(t); btn.classList.remove("holding") }
  btn.addEventListener("pointerdown", start)
  btn.addEventListener("pointerup", stop)
  btn.addEventListener("pointerleave", stop)
  btn.addEventListener("pointercancel", stop)
  btn.addEventListener("contextmenu", (e) => e.preventDefault())
  return btn
}

function modal(...content) {
  const bg = h("div.modal-bg", { onclick: (e) => { if (e.target === bg) bg.remove() } }, h("div.modal", ...content))
  document.body.append(bg)
  return bg
}

function showGate() {
  const a = 3 + Math.floor(Math.random() * 7), b = 3 + Math.floor(Math.random() * 7)
  const right = a + b
  const opts = new Set([right])
  while (opts.size < 3) opts.add(right + (Math.floor(Math.random() * 9) - 4) || right + 5)
  const answers = [...opts].sort(() => Math.random() - 0.5)
  const m = modal(
    h("h2", "Bara för vuxna"),
    h("p", `Vad är ${a} + ${b}?`),
    h("div.row", answers.map((n) => h("button.answer", {
      onclick: () => { m.remove(); if (n === right) showGrownMenu() },
    }, n))),
  )
}

function showGrownMenu() {
  const m = modal(
    h("h2", "Vuxenmeny"),
    h("div.menu",
      state && state.children.length > 1 ? h("button", { onclick: () => { m.remove(); rememberChild(null); child = null; renderWho() } }, "👧 Byt barn") : null,
      h("button", { onclick: () => { location.href = "parent.html" } }, "⚙️ Föräldravy"),
      h("button", { onclick: () => { m.remove(); boot() } }, "🔄 Ladda om"),
      h("button", { onclick: () => {
        if (confirm("Koppla bort den här skärmen? Du behöver logga in igen för att använda den.")) { unpair(); m.remove(); boot() }
      } }, "🔌 Koppla bort skärmen"),
      h("button.secondary", { onclick: () => m.remove() }, "Stäng"),
    ),
  )
}

// ---------------------------------------------------------- koppling ----

async function renderPair() {
  let setup = null
  try { setup = await request("GET", "/api/bion/setup") } catch {}
  const err = h("div.err")
  const email = h("input", { type: "email", autocomplete: "username", placeholder: "forälder@exempel.se" })
  const pass = h("input", { type: "password", autocomplete: "current-password" })
  const step1 = h("div",
    h("h2", "Koppla den här skärmen 📺"),
    h("p", "En förälder loggar in en gång. Sedan blir skärmen en låst barnbio som bara visar era godkända filmer."),
    setup && setup.needed ? h("p", h("b", "Inget föräldrakonto finns ännu. "), h("a", { href: "parent.html" }, "Skapa det i föräldravyn först.")) : null,
    h("label", "E-post"), email,
    h("label", "Lösenord"), pass,
    err,
    h("button.primary", { style: { width: "100%", marginTop: "12px" }, onclick: () => login() }, "Logga in"),
    h("div.hint", "Tips: lägg sidan på hemskärmen först (Dela → Lägg till på hemskärmen) och koppla sedan inifrån appen."),
  )
  const box = h("div.modal", step1)
  clear(app).append(h("div.curtain"), h("div.modal-bg", { style: { position: "relative", minHeight: "90vh", background: "none" } }, box))

  async function login() {
    err.textContent = ""
    let auth
    try {
      auth = await request("POST", "/api/collections/users/auth-with-password", { body: { identity: email.value.trim(), password: pass.value } })
    } catch (e) {
      err.textContent = "Fel e-post eller lösenord"
      return
    }
    let kids = []
    try { kids = (await request("GET", "/api/collections/children/records?perPage=200&sort=sort,name", { token: auth.token })).items } catch {}
    const name = h("input", { value: guessDeviceName() })
    const sel = h("select", h("option", { value: "" }, "Alla barn (välj vid start)"), kids.map((k) => h("option", { value: k.id }, (k.emoji || "") + " " + k.name)))
    const err2 = h("div.err")
    clear(box).append(
      h("h2", "Namnge skärmen"),
      h("label", "Namn"), name,
      h("label", "Lås till barn"), sel,
      err2,
      h("button.primary", { style: { width: "100%", marginTop: "12px" }, onclick: async () => {
        try {
          const creds = await request("POST", "/api/bion/pair", { token: auth.token, body: { name: name.value, child: sel.value } })
          dev = { email: creds.email, password: creds.password, name: name.value }
          store.set(DEV_KEY, dev)
          await deviceLogin()
          boot()
        } catch (e) { err2.textContent = e.message }
      } }, "Klart – starta bion"),
    )
  }
}

function guessDeviceName() {
  const ua = navigator.userAgent
  if (/iPad|Macintosh/.test(ua) && "ontouchend" in document) return "iPad"
  if (/iPhone/.test(ua)) return "iPhone"
  if (/Android/.test(ua)) return "Android"
  if (/CrKey|SMART-TV|Tizen|Web0S/.test(ua)) return "TV"
  return "Barnskärm"
}

// ---------------------------------------------------------------- övrigt --

function toast(text) {
  document.querySelectorAll(".toast").forEach((t) => t.remove())
  const t = h("div.toast", text)
  document.body.append(t)
  setTimeout(() => t.remove(), 2600)
}

function pastel(s) {
  let n = 0
  for (const ch of String(s || "")) n = (n * 31 + ch.charCodeAt(0)) >>> 0
  return `hsl(${n % 360} 70% 62%)`
}

loadYT().catch(() => {})
boot()
