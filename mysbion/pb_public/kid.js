import { request, store, h, clear, thumb } from "./api.js"
import { t, getLang, setLang, UI_LANGS, FLAGS } from "./i18n.js"

const DEV_KEY = "mysbion.device"
const app = document.getElementById("app")

// Skärmens inloggning sparas på två ställen: localStorage och en långlivad cookie.
// iPad-hemskärmsappar har ibland tömt localStorage mellan starter – då återställs
// uppgifterna från cookien så att skärmen inte behöver kopplas om.
const devStore = {
  get() {
    const v = store.get(DEV_KEY)
    if (v && v.email) return v
    try {
      const m = document.cookie.match(/(?:^|;\s*)mysbion_device=([^;]+)/)
      if (m) {
        const c = JSON.parse(decodeURIComponent(atob(m[1])))
        if (c && c.email) { store.set(DEV_KEY, c); return c }
      }
    } catch {}
    return null
  },
  set(v) {
    store.set(DEV_KEY, v)
    try {
      const keep = { email: v.email, password: v.password, name: v.name }
      const secure = location.protocol === "https:" ? "; Secure" : ""
      document.cookie = "mysbion_device=" + btoa(encodeURIComponent(JSON.stringify(keep))) +
        "; Max-Age=315360000; Path=/; SameSite=Strict" + secure
    } catch {}
    try { navigator.storage && navigator.storage.persist && navigator.storage.persist() } catch {}
  },
  del() {
    store.del(DEV_KEY)
    try { document.cookie = "mysbion_device=; Max-Age=0; Path=/; SameSite=Strict" } catch {}
  },
}

let dev = devStore.get()               // { email, password, token, name }
let state = null                      // svar från /api/bion/state
let child = null                      // valt barn (från state.children)
let current = ""                      // "" = allt, "fav" = favoriter, annars program-id
let feed = null                       // { status, videos }
let player = null                     // aktiv spelare (objekt nedan)
let refreshTimer = null
const WARN_SECONDS = 300               // nedräkning visas när 5 min återstår av dagens tid
let deviceLang = getLang()             // språk innan ett barn valts (sparas på enheten)

// ------------------------------------------------------------------ API ---

async function deviceLogin() {
  const r = await request("POST", "/api/collections/devices/auth-with-password", {
    body: { identity: dev.email, password: dev.password },
  })
  dev.token = r.token
  devStore.set(dev)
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
  devStore.del()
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
  setLang(deviceLang, false)
  if (!dev) return renderPair()
  clear(app).append(h("div.loading", h("span", "🍿")))
  try {
    state = await api("GET", "/api/bion/state?lang=" + getLang())
  } catch (e) {
    if (!dev) return renderPair()
    return renderError(t("k.unreachable"), e.message)
  }
  document.title = appTitle()
  if (!state.children.length) return renderError(t("k.nokids"), t("k.nokids_text"))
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
      h("button.btn-big", { onclick: () => boot() }, t("k.retry")),
      lockButton({ position: "fixed", right: "18px", top: "calc(18px + env(safe-area-inset-top))" }),
    ),
  )
}

// Barnets egen bild (uppladdad i föräldravyn) eller emoji.
function avatar(c) {
  return c.photo ? h("img.avatar-img", { src: c.photo, alt: "" }) : (c.emoji || "🙂")
}

// Familjen som polaroidbilder i bakgrunden. mode: "who" | "home" | "closed".
function familyLayer(mode) {
  const imgs = (state && state.family) || []
  if (!imgs.length) return null
  const rot = [-7, 5, -3, 6, -5, 4]
  return h("div.family.fam-" + mode, { "aria-hidden": "true" }, imgs.slice(0, 6).map((src, i) =>
    h("div.polaroid", { style: { "--r": rot[i % rot.length] + "deg", "--d": (i * 0.6) + "s" } }, h("img", { src, alt: "" }))))
}

function renderWho() {
  setLang(deviceLang, false)
  clear(app).append(
    familyLayer("who"),
    h("div.curtain"),
    langSwitch(),
    h("div.who",
      h("h1", t("k.who")),
      h("div.kids", state.children.map((c) =>
        h("button.kid", { style: { "--kc": c.color || pastel(c.name) }, onclick: () => selectChild(c) },
          h("div.face" + (c.photo ? ".photo" : ""), avatar(c)),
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
    familyLayer("home"),
    h("div.curtain"),
    h("header.top",
      h("div.marquee", appTitle()),
      h("div.moon", { hidden: new Date().getHours() < 17 }, "🌙"),
      h("div.spacer"),
      el.status,
      langSwitch(true),
      h("div.who-btn" + (child.photo ? ".photo" : ""), { title: child.name, style: { background: child.color || pastel(child.name) } }, avatar(child)),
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
    { id: "", name: t("k.all"), emoji: "🎬", color: "#6c4fd8" },
    { id: "fav", name: t("k.favorites"), emoji: "❤️", color: "#ff4d7d" },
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
    box.append(h("div.timeleft", "⏰ " + t("min", { n: mins })))
  }
  if (st.tickets_total) {
    const tk = h("div.tickets", { "aria-label": t("k.tickets_left", { n: st.tickets_left }) })
    for (let i = 0; i < st.tickets_total; i++) tk.append(h("div.ticket" + (i < st.tickets_left ? "" : ".used")))
    box.append(tk)
  }
  clear(el.closed)
  if (!st.open) el.closed.append(closedScreen(st))
}

function closedScreen(st) {
  const msg = {
    bedtime: ["🌙", t("k.bedtime_title"), st.bedtime_to ? t("k.bedtime_at", { time: st.bedtime_to }) : t("k.bedtime_night")],
    tickets: ["🎟️", t("k.tickets_title"), t("k.tickets_text")],
    minutes: ["⏰", t("k.minutes_title"), t("k.minutes_text")],
  }[st.reason] || ["🎪", t("k.closed"), ""]
  return h("div.closed",
    familyLayer("closed"),
    h("div.big", msg[0]),
    h("h2", msg[1]),
    h("p", msg[2]),
    lockButton({ position: "fixed", right: "18px", top: "calc(18px + env(safe-area-inset-top))" }),
  )
}

async function loadFeed(silent) {
  if (!child) return
  const q = new URLSearchParams({ child: child.id, lang: getLang() })
  if (current === "fav") q.set("fav", "1")
  else if (current) q.set("program", current)
  try {
    feed = await api("GET", "/api/bion/feed?" + q)
  } catch (e) {
    if (!dev) return renderPair()
    if (!silent) toast(t("k.oops"))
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
      current === "fav" ? t("k.empty_fav") : t("k.empty"),
    ))
    return
  }
  feed.videos.forEach((v, i) => {
    const heart = h("button.heart" + (v.fav ? ".on" : ""), {
      "aria-label": v.fav ? t("k.fav_remove") : t("k.fav_add"),
      onclick: (ev) => { ev.stopPropagation(); toggleFav(v, heart) },
    }, v.fav ? "♥" : "♡")
    const card = h("button.card" + (v.locked ? ".locked" : ""), {
      style: { animationDelay: Math.min(i, 12) * 30 + "ms" },
      onclick: () => onCard(v),
    },
      h("img.thumb", { src: thumb(v.yt), alt: "", loading: i < 9 ? "eager" : "lazy" }),
      v.locked ? h("div.badge", v.locked === "seen" ? t("k.badge_seen") : t("k.badge_fast")) : null,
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
  try { await api("POST", "/api/bion/favorite", { child: child.id, video: v.id, on }) } catch { toast(t("k.toast_failed")) }
}

function onCard(v) {
  if (v.locked === "seen") return toast(t("k.toast_seen"))
  if (v.locked === "fast") return toast(t("k.toast_fast"))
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
    watched: 0, reported: 0, duration: 0, stopAfter: false, timer: null, fadeTimer: null,
  }
  player = P

  const holder = h("div")
  const shield = h("div.shield",
    h("div.bar.b-top"), h("div.bar.b-bottom"), h("div.bar.b-left"), h("div.bar.b-right"))
  const cover = h("div.cover.hidden", { style: { backgroundImage: `url(${thumb(v.yt, "hq")})` } },
    h("button.bigplay", { "aria-label": t("k.play"), onclick: (ev) => { ev.stopPropagation(); resume() } }))
  const bar = h("i")
  const pauseBtn = h("button.ctl.pause", { "aria-label": t("k.pause"), onclick: (ev) => { ev.stopPropagation(); P.playing ? pause() : resume() } })
  const controls = h("div.controls",
    h("button.ctl.home", { "aria-label": t("k.back"), onclick: (ev) => { ev.stopPropagation(); closePlayer() } }, "🏠"),
    pauseBtn,
    h("div.progress", bar),
  )
  const countdown = h("div.countdown.hidden", { "aria-live": "polite" })
  const frame = h("div.frame", holder, shield, cover, controls, countdown)
  const root = h("div.player", frame)
  document.body.append(root)
  P.root = root; P.pauseBtn = pauseBtn; P.cover = cover; P.shield = shield; P.controls = controls; P.bar = bar; P.frame = frame; P.countdown = countdown

  shield.addEventListener("click", () => showControls())

  const create = () => {
    P.yt = new YT.Player(holder, {
      videoId: v.yt,
      host: "https://www.youtube-nocookie.com",
      playerVars: {
        autoplay: 1, controls: 0, disablekb: 1, fs: 0, rel: 0, modestbranding: 1,
        playsinline: 1, iv_load_policy: 3, cc_load_policy: 0, hl: getLang(), origin: location.origin,
      },
      events: {
        onReady: () => {
          try { P.yt.getIframe().setAttribute("tabindex", "-1") } catch {}
          try { P.yt.playVideo() } catch {}
        },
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
    P.status = r.status
    P.statusAt = P.watched
  }).catch((e) => {
    if (player !== P) return
    destroyPlayer()
    const msg = { seen: t("k.toast_seen"), fast: t("k.toast_fast") }[e.code]
    toast(msg || t("k.toast_closed"))
    loadFeed(true)
  })

  P.timer = setInterval(() => tick(P), 1000)
  if (TV) setTimeout(() => { if (player === P) pauseBtn.focus() }, 50)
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
    if (TV) P.cover.querySelector(".bigplay").focus()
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
  }
  // Dagens tid räknas över alla filmer och skärmar (servern skickar hur mycket som är kvar).
  const st = P.status || (feed && feed.status)
  if (st && st.seconds_left !== null && st.seconds_left !== undefined) {
    const left = st.seconds_left - (P.watched - (P.statusAt || 0))
    updateCountdown(P, left)
    if (left <= 0 && !P.stopAfter) {
      P.stopAfter = true
      try { P.yt.pauseVideo() } catch {}
      report(P)
      showEnd(P, "time")
    }
  }
}

// Nedräkning ovanpå filmen de sista 5 minuterna.
function updateCountdown(P, left) {
  const el = P.countdown
  if (!el) return
  if (left > WARN_SECONDS || P.stopAfter) { el.classList.add("hidden"); return }
  const s = Math.max(0, Math.ceil(left))
  el.textContent = "⏰ " + Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0") + " " + t("k.time_left")
  el.classList.remove("hidden")
  el.classList.toggle("urgent", s <= 60)
}

async function report(P, completed, keepalive) {
  if (!P.session) return
  P.reported = P.watched
  const sent = P.watched
  try {
    const r = await api("POST", "/api/bion/progress", {
      session: P.session, seconds: sent, completed: !!completed, duration: P.duration || undefined,
    }, { keepalive: !!keepalive })
    P.status = r.status
    P.statusAt = sent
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
    done: ["🎉", t("k.end_done")],
    time: ["⏰", t("k.end_time")],
    broken: ["🙈", t("k.end_broken")],
  }[kind]
  const card = h("div.endcard",
    h("div.big", msg[0]),
    h("h2", msg[1]),
    st.tickets_total ? tickets : null,
    h("button.btn-big", { onclick: () => closePlayer() }, t("k.end_back")),
  )
  P.frame.append(card)
  if (TV) card.querySelector(".btn-big").focus()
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
  const btn = h("button.lock-btn", { "aria-label": t("k.lock"), style: style || null }, h("span.ring"), "🔒")
  let holdTimer = null
  const start = (ev) => {
    ev.preventDefault()
    btn.classList.add("holding")
    holdTimer = setTimeout(() => { btn.classList.remove("holding"); showGate() }, 1400)
  }
  const stop = () => { clearTimeout(holdTimer); btn.classList.remove("holding") }
  btn.addEventListener("pointerdown", start)
  btn.addEventListener("pointerup", stop)
  btn.addEventListener("pointerleave", stop)
  btn.addEventListener("pointercancel", stop)
  btn.addEventListener("contextmenu", (e) => e.preventDefault())
  // Fjärrkontroll/tangentbord: tryck OK tre gånger snabbt för vuxenspärren.
  let taps = []
  btn.addEventListener("click", () => {
    const now = Date.now()
    taps = taps.filter((x) => now - x < 2000).concat([now])
    if (taps.length >= 3) { taps = []; showGate() }
  })
  return btn
}

function modal(...content) {
  const bg = h("div.modal-bg", { onclick: (e) => { if (e.target === bg) bg.remove() } }, h("div.modal", ...content))
  document.body.append(bg)
  if (TV) setTimeout(() => { const f = focusables(bg)[0]; if (f) f.focus() }, 30)
  return bg
}

function showGate() {
  const a = 3 + Math.floor(Math.random() * 7), b = 3 + Math.floor(Math.random() * 7)
  const right = a + b
  const opts = new Set([right])
  while (opts.size < 3) opts.add(right + (Math.floor(Math.random() * 9) - 4) || right + 5)
  const answers = [...opts].sort(() => Math.random() - 0.5)
  const m = modal(
    h("h2", t("k.gate_title")),
    h("p", t("k.gate_q", { a, b })),
    h("div.row", answers.map((n) => h("button.answer", {
      onclick: () => { m.remove(); if (n === right) showGrownMenu() },
    }, n))),
  )
}

function showGrownMenu() {
  const m = modal(
    h("h2", t("k.menu")),
    h("div.menu",
      state && state.children.length > 1 ? h("button", { onclick: () => { m.remove(); rememberChild(null); child = null; renderWho() } }, t("k.menu_switch")) : null,
      h("button", { onclick: () => { location.href = "parent.html" } }, t("k.menu_parent")),
      h("button", { onclick: () => { m.remove(); boot() } }, t("k.menu_reload")),
      h("button", { onclick: () => {
        if (confirm(t("k.unpair_confirm"))) { unpair(); m.remove(); boot() }
      } }, t("k.menu_unpair")),
      h("button.secondary", { onclick: () => m.remove() }, t("close")),
    ),
  )
}

// ---------------------------------------------------------- koppling ----

async function renderPair() {
  setLang(deviceLang, false)
  let setup = null
  try { setup = await request("GET", "/api/bion/setup") } catch {}
  const err = h("div.err")
  const email = h("input", { type: "email", autocomplete: "username", placeholder: "forälder@exempel.se" })
  const pass = h("input", { type: "password", autocomplete: "current-password" })
  const step1 = h("div",
    h("h2", t("k.pair_title")),
    h("p", t("k.pair_text")),
    setup && setup.needed ? h("p", h("b", t("k.pair_noaccount")), h("a", { href: "parent.html" }, t("k.pair_create_first"))) : null,
    h("label", t("email")), email,
    h("label", t("password")), pass,
    err,
    h("button.primary", { style: { width: "100%", marginTop: "12px" }, onclick: () => login() }, t("login")),
    h("div.hint", t("k.pair_hint")),
  )
  const box = h("div.modal", step1)
  clear(app).append(h("div.curtain"), langSwitch(), h("div.modal-bg", { style: { position: "relative", minHeight: "90vh", background: "none" } }, box))

  async function login() {
    err.textContent = ""
    let auth
    try {
      auth = await request("POST", "/api/collections/users/auth-with-password", { body: { identity: email.value.trim(), password: pass.value } })
    } catch (e) {
      err.textContent = t("bad_login")
      return
    }
    let kids = []
    try { kids = (await request("GET", "/api/collections/children/records?perPage=200&sort=sort,name", { token: auth.token })).items } catch {}
    const name = h("input", { value: guessDeviceName() })
    const sel = h("select", h("option", { value: "" }, t("k.pair_all")), kids.map((k) => h("option", { value: k.id }, (k.emoji || "") + " " + k.name)))
    const err2 = h("div.err")
    clear(box).append(
      h("h2", t("k.pair_name_title")),
      h("label", t("k.pair_name")), name,
      h("label", t("k.pair_lock")), sel,
      err2,
      h("button.primary", { style: { width: "100%", marginTop: "12px" }, onclick: async () => {
        try {
          const creds = await request("POST", "/api/bion/pair", { token: auth.token, body: { name: name.value, child: sel.value } })
          dev = { email: creds.email, password: creds.password, name: name.value }
          devStore.set(dev)
          await deviceLogin()
          boot()
        } catch (e) { err2.textContent = e.message }
      } }, t("k.pair_done")),
    )
  }
}

function guessDeviceName() {
  const ua = navigator.userAgent
  if (/iPad|Macintosh/.test(ua) && "ontouchend" in document) return "iPad"
  if (/iPhone/.test(ua)) return "iPhone"
  if (/Android/.test(ua)) return "Android"
  if (/CrKey|SMART-TV|Tizen|Web0S/.test(ua)) return "TV"
  return t("k.device_default")
}

// ---------------------------------------------------------------- språk ---

// Flaggknappar 🇸🇪 / 🇵🇱: byter språk på gränssnittet OCH vilka filmer som visas.
// Valet sparas på enheten och gäller oavsett vilket barn som tittar.
function langSwitch(inHeader) {
  return h("div.langs" + (inHeader ? ".inline" : ""), Object.keys(UI_LANGS).map((l) =>
    h("button.langbtn" + (getLang() === l ? ".on" : ""), {
      "aria-label": UI_LANGS[l],
      "aria-pressed": getLang() === l ? "true" : "false",
      onclick: () => switchLang(l),
    }, FLAGS[l])))
}

// Bions namn i valt språk (Mysbion / Kino Przytulas – ändras under Inställningar).
function appTitle() {
  if (getLang() === "pl") return (state && state.title_pl) || "Kino Przytulas"
  return (state && state.title) || "Mysbion"
}

async function switchLang(l) {
  if (l === getLang()) return
  deviceLang = l
  setLang(l)
  if (!dev) return renderPair()
  if (!child) return boot()
  // Programmen skiljer sig mellan språken – hämta om och visa allt från början.
  try {
    state = await api("GET", "/api/bion/state?lang=" + l)
    child = state.children.find((c) => c.id === child.id) || child
  } catch {}
  current = ""
  document.title = appTitle()
  renderHome()
  loadFeed()
}

// ---------------------------------------------------------------- övrigt --

function toast(text) {
  document.querySelectorAll(".toast").forEach((x) => x.remove())
  const el = h("div.toast", text)
  document.body.append(el)
  setTimeout(() => el.remove(), 2600)
}

function pastel(s) {
  let n = 0
  for (const ch of String(s || "")) n = (n * 31 + ch.charCodeAt(0)) >>> 0
  return `hsl(${n % 360} 70% 62%)`
}

// ------------------------------------------------- TV / fjärrkontroll -----
// I TV-appen (eller med ?tv=1) styrs allt med pilknapparna, OK och Tillbaka.

function focusables(root) {
  return [...root.querySelectorAll("button, a[href], input, select, textarea")]
    .filter((el) => !el.disabled && el.offsetParent !== null && el.getClientRects().length)
    .filter((el) => !el.classList.contains("heart")) // hjärtat sätts från pekskärm, inte fjärrkontroll
}

// Det lager som är "överst" just nu: dialog > spelare > stängt-skärm > sidan.
function activeLayer() {
  const modals = document.querySelectorAll(".modal-bg")
  if (modals.length) return modals[modals.length - 1]
  const pl = document.querySelector(".player")
  if (pl) return pl
  const closed = document.querySelector(".closed")
  if (closed) return closed
  return app
}

function moveFocus(dir) {
  const layer = activeLayer()
  const items = focusables(layer)
  if (!items.length) return
  const cur = document.activeElement
  if (!cur || !layer.contains(cur) || cur === document.body) {
    const start = layer.querySelector(".prog.on") || layer.querySelector(".card") || items[0]
    start.focus()
    return
  }
  const r = cur.getBoundingClientRect()
  const cx = r.left + r.width / 2, cy = r.top + r.height / 2
  let best = null, bestScore = Infinity
  for (const el of items) {
    if (el === cur || cur.contains(el) || el.contains(cur)) continue
    const b = el.getBoundingClientRect()
    const x = b.left + b.width / 2, y = b.top + b.height / 2
    const dx = x - cx, dy = y - cy
    let main, side
    if (dir === "right") { if (dx <= 4) continue; main = dx; side = Math.abs(dy) }
    else if (dir === "left") { if (dx >= -4) continue; main = -dx; side = Math.abs(dy) }
    else if (dir === "down") { if (dy <= 4) continue; main = dy; side = Math.abs(dx) }
    else { if (dy >= -4) continue; main = -dy; side = Math.abs(dx) }
    const score = main + side * 2.5
    if (score < bestScore) { bestScore = score; best = el }
  }
  if (best) {
    best.focus()
    best.scrollIntoView({ block: "nearest", inline: "nearest", behavior: "smooth" })
  }
}

// Anropas av Android-appen när Tillbaka trycks. Avslutar aldrig appen.
window.mysbionBack = () => {
  const modals = document.querySelectorAll(".modal-bg")
  if (modals.length) { modals[modals.length - 1].remove(); return true }
  if (player) { closePlayer(); return true }
  if (current) { current = ""; renderPrograms(); loadFeed(); return true }
  return true
}

document.addEventListener("keydown", (e) => {
  const tag = (document.activeElement && document.activeElement.tagName) || ""
  const typing = tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT"
  const dirs = { ArrowRight: "right", ArrowLeft: "left", ArrowDown: "down", ArrowUp: "up" }
  if (player) showControls()
  if (dirs[e.key] && !typing) {
    e.preventDefault()
    moveFocus(dirs[e.key])
  } else if (e.key === "MediaPlayPause" || e.key === "MediaPlay" || e.key === "MediaPause") {
    if (player) { e.preventDefault(); player.playing ? pause() : resume() }
  } else if (e.key === "Escape" || e.key === "BrowserBack" || e.key === "GoBack") {
    if (window.mysbionBack()) e.preventDefault()
  }
})

const TV = /MysbionTV/.test(navigator.userAgent) || new URLSearchParams(location.search).has("tv")
if (TV) {
  document.documentElement.classList.add("tv")
  // Sätt fokus på något vettigt när sidan ritats om (t.ex. nytt flöde).
  new MutationObserver(() => {
    if (document.activeElement && document.activeElement !== document.body && document.contains(document.activeElement)) return
    const layer = activeLayer()
    const start = layer.querySelector(".prog.on") || layer.querySelector(".kid") || focusables(layer)[0]
    if (start) start.focus({ preventScroll: true })
  }).observe(document.body, { childList: true, subtree: true })
}

loadYT().catch(() => {})
boot()
