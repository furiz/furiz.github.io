import { request, store, h, clear, thumb } from "./api.js"

const KEY = "mysbion.parent"
const app = document.getElementById("app")
let session = store.get(KEY) // { token, email }
let tab = (location.hash || "#oversikt").slice(1)
let programs = []
let children = []
let pendingCount = 0

const LANGS = [["sv", "Svenska"], ["none", "Utan tal"], ["en", "Engelska"], ["other", "Annat språk"]]
const TABS = [
  ["oversikt", "Översikt"], ["granska", "Granska"], ["lagg-till", "Lägg till"], ["videor", "Videor"],
  ["kallor", "Kanaler & listor"], ["program", "Program"], ["barn", "Barn"], ["skarmar", "Skärmar"], ["installningar", "Inställningar"],
]

// ------------------------------------------------------------------ API ---

async function api(method, path, body, form) {
  try {
    return await request(method, path, { token: session && session.token, body, form })
  } catch (e) {
    if (e.status === 401) { logout(); throw e }
    throw e
  }
}

const pb = {
  list: (col, params = {}) => api("GET", `/api/collections/${col}/records?` + new URLSearchParams({ perPage: 200, ...params })),
  create: (col, data) => api("POST", `/api/collections/${col}/records`, data),
  update: (col, id, data, form) => form ? api("PATCH", `/api/collections/${col}/records/${id}`, undefined, form) : api("PATCH", `/api/collections/${col}/records/${id}`, data),
  del: (col, id) => api("DELETE", `/api/collections/${col}/records/${id}`),
}

function logout() {
  store.del(KEY)
  session = null
  renderLogin()
}

// ------------------------------------------------------------- start -----

async function boot() {
  if (!session) return renderLogin()
  try {
    const r = await request("POST", "/api/collections/users/auth-refresh", { token: session.token })
    session.token = r.token
    store.set(KEY, session)
  } catch {
    return logout()
  }
  await loadRefs()
  renderShell()
}

async function loadRefs() {
  const [p, c, pend] = await Promise.all([
    pb.list("programs", { sort: "sort,name" }),
    pb.list("children", { sort: "sort,name" }),
    pb.list("videos", { filter: "status='pending'", perPage: 1, fields: "id" }),
  ])
  programs = p.items
  children = c.items
  pendingCount = pend.totalItems
}

async function renderLogin() {
  let setup = null
  try { setup = await request("GET", "/api/bion/setup") } catch {}
  const err = h("div.err")
  if (setup && setup.needed) {
    const code = h("input", { placeholder: "BION_SETUP_CODE från .env" })
    const name = h("input", { placeholder: "Ditt namn" })
    const email = h("input", { type: "email", autocomplete: "username" })
    const pass = h("input", { type: "password", autocomplete: "new-password", placeholder: "minst 10 tecken" })
    clear(app).append(h("div.shell", h("div.panel.login.stack",
      h("h1", "🍿 Välkommen till Mysbion"),
      h("p.muted", "Skapa det första föräldrakontot. Fler föräldrar kan läggas till senare i PocketBase-admin (/_/)."),
      !setup.enabled ? h("p.err", "BION_SETUP_CODE är inte satt i .env – sätt den och starta om containern.") : null,
      h("label.field", "Installationskod", code),
      h("label.field", "Namn", name),
      h("label.field", "E-post", email),
      h("label.field", "Lösenord", pass),
      err,
      h("button.btn.primary", { onclick: async () => {
        err.textContent = ""
        try {
          await request("POST", "/api/bion/setup", { body: { code: code.value.trim(), name: name.value, email: email.value.trim(), password: pass.value } })
          await doLogin(email.value.trim(), pass.value)
        } catch (e) { err.textContent = e.message }
      } }, "Skapa konto"),
    )))
    return
  }
  const email = h("input", { type: "email", autocomplete: "username" })
  const pass = h("input", { type: "password", autocomplete: "current-password" })
  const go = async () => {
    err.textContent = ""
    try { await doLogin(email.value.trim(), pass.value) } catch { err.textContent = "Fel e-post eller lösenord" }
  }
  pass.addEventListener("keydown", (e) => { if (e.key === "Enter") go() })
  clear(app).append(h("div.shell", h("div.panel.login.stack",
    h("h1", "🍿 Mysbion – föräldrar"),
    h("label.field", "E-post", email),
    h("label.field", "Lösenord", pass),
    err,
    h("button.btn.primary", { onclick: go }, "Logga in"),
    h("a.small", { href: "index.html" }, "← Till barnvyn"),
  )))
}

async function doLogin(email, password) {
  const r = await request("POST", "/api/collections/users/auth-with-password", { body: { identity: email, password } })
  session = { token: r.token, email }
  store.set(KEY, session)
  await loadRefs()
  renderShell()
}

// ------------------------------------------------------------- skal ------

let main = null

function renderShell() {
  main = h("main")
  clear(app).append(h("div.shell",
    h("div.head",
      h("div.row1",
        h("div.logo", "🍿 Mys", h("span", "bion")),
        h("div.grow"),
        h("a.btn", { href: "index.html" }, "Barnvyn"),
        h("button.btn", { onclick: logout }, "Logga ut"),
      ),
      h("nav.tabs", TABS.map(([id, label]) =>
        h("button.tab" + (tab === id ? ".on" : ""), { onclick: () => go(id) },
          label, id === "granska" && pendingCount ? h("span.count", pendingCount) : null),
      )),
    ),
    main,
  ))
  renderTab()
}

function go(id) {
  tab = id
  history.replaceState(null, "", "#" + id)
  renderShell()
}

async function refreshPending() {
  try {
    pendingCount = (await pb.list("videos", { filter: "status='pending'", perPage: 1, fields: "id" })).totalItems
    const badge = document.querySelector(".tab .count")
    if (badge) { badge.textContent = pendingCount; badge.hidden = !pendingCount }
  } catch {}
}

function renderTab() {
  const views = {
    oversikt: viewOverview, granska: viewReview, "lagg-till": viewAdd, videor: viewVideos,
    kallor: viewSources, program: viewPrograms, barn: viewChildren, skarmar: viewDevices, installningar: viewSettings,
  }
  ;(views[tab] || viewOverview)().catch((e) => {
    clear(main).append(h("div.panel", h("p.err", "Något gick fel: " + e.message)))
  })
}

// ------------------------------------------------------------ hjälp ------

function toast(text) {
  document.querySelectorAll(".toast").forEach((t) => t.remove())
  const t = h("div.toast", text)
  document.body.append(t)
  setTimeout(() => t.remove(), 2400)
}

function programSelect(value, onchange, emptyLabel = "– inget program –") {
  return h("select", { onchange: (e) => onchange(e.target.value) },
    h("option", { value: "" }, emptyLabel),
    programs.map((p) => h("option", { value: p.id, selected: p.id === value }, (p.emoji ? p.emoji + " " : "") + p.name)))
}

function langSelect(value, onchange) {
  return h("select", { onchange: (e) => onchange(e.target.value) },
    LANGS.map(([v, l]) => h("option", { value: v, selected: v === (value || "sv") }, l)))
}

function fmtMin(secs) {
  const m = Math.round(secs / 60)
  if (m < 60) return m + " min"
  return Math.floor(m / 60) + " h " + (m % 60) + " min"
}

function fmtDate(s) {
  if (!s) return "aldrig"
  const d = new Date(s.replace(" ", "T"))
  return d.toLocaleString("sv-SE", { dateStyle: "short", timeStyle: "short" })
}

function color(c, i) {
  const palette = ["#5b4bd6", "#ff7a59", "#1f9d61", "#e0a100", "#d6409f", "#2b8ae2"]
  return c.color || palette[i % palette.length]
}

function preview(wrap, ytId) {
  const existing = wrap.parentElement.querySelector("iframe")
  if (existing) { existing.remove(); return }
  wrap.parentElement.append(h("iframe", {
    src: `https://www.youtube-nocookie.com/embed/${ytId}?autoplay=1&rel=0&playsinline=1`,
    allow: "autoplay; encrypted-media; picture-in-picture", allowfullscreen: true,
  }))
}

// ---------------------------------------------------------- översikt -----

async function viewOverview() {
  const days = 14
  const s = await api("GET", "/api/bion/stats?days=" + days)
  const kidColor = {}
  s.children.forEach((c, i) => { kidColor[c.id] = color(c, i) })

  // Staplar per dag
  const dayList = []
  for (let i = days - 1; i >= 0; i--) {
    const d = new Date(); d.setHours(12); d.setDate(d.getDate() - i)
    dayList.push(`${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`)
  }
  const byDay = {}
  for (const r of s.per_day) (byDay[r.day] = byDay[r.day] || []).push(r)
  const maxSecs = Math.max(600, ...dayList.map((d) => (byDay[d] || []).reduce((a, r) => a + r.secs, 0)))
  const chart = h("div.chart", { role: "img", "aria-label": "Tittade minuter per dag" }, dayList.map((d) => {
    const rows = byDay[d] || []
    const tot = rows.reduce((a, r) => a + r.secs, 0)
    return h("div.col", { title: d + ": " + fmtMin(tot) },
      h("div.val", tot ? Math.round(tot / 60) : ""),
      h("div.stackbar", rows.map((r) => h("div.seg", { style: { height: (r.secs / maxSecs * 100) + "%", background: kidColor[r.child] || "#999" } }))),
      h("div.lbl", d.slice(8) + "/" + String(+d.slice(5, 7))),
    )
  }))

  const totalWeek = s.per_day.filter((r) => r.day >= dayList[days - 7]).reduce((a, r) => a + r.secs, 0)
  const progMax = Math.max(1, ...s.per_program.map((p) => p.secs))
  const j = s.jobs || {}

  clear(main).append(
    h("div.kpis", s.children.map((c, i) => {
      const t = c.today
      return h("div.kpi",
        h("div.face", { style: { background: color(c, i) } }, c.emoji || "🙂"),
        h("div",
          h("div", h("b", c.name), " idag"),
          h("div.big", t.minutes_used + " min"),
          h("div.small.muted",
            t.tickets_total ? `${t.tickets_used}/${t.tickets_total} biljetter` : `${t.tickets_used} filmer`,
            t.minutes_total ? ` · max ${t.minutes_total} min` : "",
            t.open ? "" : " · stängt (" + ({ bedtime: "läggdags", tickets: "biljetter slut", minutes: "tiden slut" }[t.reason] || t.reason) + ")"),
        ),
      )
    }), h("div.kpi", h("div.face", { style: { background: "var(--gold)" } }, "📅"), h("div", h("div", "Senaste 7 dagarna"), h("div.big", fmtMin(totalWeek)), h("div.small.muted", "alla barn")))),
    h("div.panel",
      h("div.flex", h("h2", "Tittat per dag"), h("span.muted.small.right", "minuter, senaste " + days + " dagarna")),
      chart,
      h("div.legend", s.children.map((c) => h("span", h("i", { style: { background: kidColor[c.id] } }), c.name))),
    ),
    h("div.cols",
      h("div.panel", h("h3", "Per program"),
        s.per_program.length ? h("div.stack", s.per_program.map((p) => h("div.hbar",
          h("span.name", p.name), h("span.track", h("i", { style: { width: (p.secs / progMax * 100) + "%" } })), h("span.small.muted", fmtMin(p.secs))))) : h("p.muted", "Inget tittat ännu.")),
      h("div.panel", h("h3", "Mest sedda"),
        s.top.length ? s.top.map((t) => h("div.row-compact", h("img", { src: thumb(t.yt_id), alt: "" }), h("div.t", h("div", t.title), h("div.small.muted", `${t.cnt} gånger · ${fmtMin(t.secs)}`)))) : h("p.muted", "Inget tittat ännu.")),
    ),
    h("div.cols",
      h("div.panel", h("h3", "Senast"),
        s.recent.length ? s.recent.slice(0, 15).map((r) => h("div.row-compact",
          h("img", { src: thumb(r.yt_id), alt: "" }),
          h("div.t", h("div", r.title), h("div.small.muted", `${r.child} · ${fmtDate(r.created)} · ${fmtMin(r.secs)}${r.completed ? " · hela" : ""}${r.device ? " · " + r.device : ""}`)))) : h("p.muted", "Inget tittat ännu.")),
      h("div.panel.stack", h("h3", "Automatik"),
        h("div.small",
          h("div", h("b", `${s.counts.approved}`), " godkända · ", h("b", `${s.counts.pending}`), " väntar · ", `${s.counts.rejected} nekade · ${s.counts.removed} borttagna från YouTube`)),
        jobRow("ai", "🤖 AI-förslag", j.ai_last_run, j.ai_last_status, !j.ai_configured ? "ANTHROPIC_API_KEY saknas" : (!j.ai_enabled ? "avstängt i inställningar (körs ändå manuellt)" : "")),
        jobRow("sync", "📺 Nya klipp från kanaler/listor", j.sync_last_run, j.sync_last_status),
        jobRow("check", "🧹 Ta bort försvunna klipp", j.check_last_run, j.check_last_status),
      ),
    ),
  )
}

function jobRow(name, label, last, status, note) {
  const btn = h("button.btn", { onclick: async () => {
    btn.disabled = true
    btn.textContent = "Kör…"
    try {
      const r = await api("POST", "/api/bion/jobs/" + name)
      toast(r.status)
      await refreshPending()
      renderTab()
    } catch (e) { toast(e.message); btn.disabled = false; btn.textContent = "Kör nu" }
  } }, "Kör nu")
  return h("div.row-compact",
    h("div.t", h("div", h("b", label)), h("div.small.muted.wrap", "Senast: " + fmtDate(last) + (status ? " – " + status : "")), note ? h("div.small.muted.wrap", note) : null),
    btn,
  )
}

// ------------------------------------------------------------ granska ----

async function viewReview() {
  const res = await pb.list("videos", { filter: "status='pending'", sort: "-created", expand: "source" })
  const list = h("div.list")
  const head = h("div.panel.flex",
    h("div", h("h2", "Att granska"), h("div.muted.small", "Inget visas för barnen förrän du godkänt det. Tryck på bilden för att förhandsgranska.")),
    res.items.length ? h("button.btn.good.right", { onclick: async () => {
      if (!confirm(`Godkänna alla ${res.items.length}?`)) return
      for (const v of res.items) await pb.update("videos", v.id, { status: "approved" })
      toast("Alla godkända")
      await refreshPending()
      renderTab()
    } }, "Godkänn alla") : null,
  )
  clear(main).append(head, list)
  if (!res.items.length) {
    list.append(h("div.panel.empty", "🎉 Inget väntar på granskning."))
    return
  }
  for (const v of res.items) list.append(reviewItem(v))
}

function reviewItem(v) {
  const data = { program: v.program, language: v.language || "sv" }
  const wrap = h("div.thumbwrap", h("img.thumb", { src: thumb(v.yt_id), alt: "", onclick: () => preview(wrap, v.yt_id) }))
  const origin = { ai: h("span.badge.ai", "🤖 AI-förslag"), source: h("span.badge", "📺 " + (v.expand && v.expand.source ? v.expand.source.title : "Kanal/lista")), manual: h("span.badge", "Manuell") }[v.origin] || null
  const item = h("div.item",
    wrap,
    h("div.stack",
      h("div", h("div.title", v.title || v.yt_id), h("div.meta", v.channel, " · ", origin)),
      v.ai_reason ? h("div.reason", v.ai_reason) : null,
      h("div.actions",
        programSelect(v.program, (val) => { data.program = val }),
        langSelect(v.language, (val) => { data.language = val }),
        h("button.btn.good", { onclick: () => decide("approved") }, "✓ Godkänn"),
        h("button.btn.bad", { onclick: () => decide("rejected") }, "✗ Neka"),
      ),
    ),
  )
  async function decide(status) {
    try {
      await pb.update("videos", v.id, { ...data, status })
      item.remove()
      pendingCount = Math.max(0, pendingCount - 1)
      const badge = document.querySelector(".tab .count")
      if (badge) { badge.textContent = pendingCount; badge.hidden = !pendingCount }
      toast(status === "approved" ? "Godkänd ✓" : "Nekad – AI:n undviker liknande")
    } catch (e) { toast(e.message) }
  }
  return item
}

// ----------------------------------------------------------- lägg till ---

async function viewAdd() {
  const text = h("textarea", { placeholder: "Klistra in en eller flera YouTube-länkar, en per rad.\n\nEnskild video: https://youtu.be/…\nSpellista: https://www.youtube.com/playlist?list=…\nHel kanal: https://www.youtube.com/@kanalnamn" })
  let program = "", language = "sv"
  const auto = h("input", { type: "checkbox", checked: true })
  const results = h("div.results")
  const btn = h("button.btn.primary", { onclick: async () => {
    if (!text.value.trim()) return
    btn.disabled = true
    btn.textContent = "Hämtar…"
    clear(results)
    try {
      const r = await api("POST", "/api/bion/add", { text: text.value, program, language, auto_approve: auto.checked })
      for (const x of r.results) results.append(h("div." + (x.ok ? "ok" : "no"), h("b", x.title || x.input), " – ", x.message))
      if (r.results.every((x) => x.ok)) text.value = ""
      await refreshPending()
    } catch (e) { results.append(h("div.no", e.message)) }
    btn.disabled = false
    btn.textContent = "Lägg till"
  } }, "Lägg till")

  clear(main).append(h("div.panel.stack",
    h("h2", "Lägg till filmer"),
    h("p.muted", "Videor du klistrar in blir godkända direkt. Kanaler och spellistor blir ”källor”: nya klipp hämtas automatiskt var 6:e timme (Shorts hoppas över)."),
    text,
    h("div.flex",
      h("label.field", "Program", programSelect("", (v) => { program = v }))
      , h("label.field", "Språk", langSelect("sv", (v) => { language = v })),
      h("label.check", auto, "Godkänn nya klipp från kanaler/listor automatiskt"),
    ),
    h("div", btn),
    results,
  ))
}

// -------------------------------------------------------------- videor ---

async function viewVideos() {
  let status = "approved", program = "", q = "", page = 1
  const list = h("div.stack")
  const more = h("button.btn", { onclick: () => { page++; load(false) } }, "Visa fler")
  const count = h("span.muted.small")
  const search = h("input", { type: "search", placeholder: "Sök titel eller kanal" })
  let deb
  search.addEventListener("input", () => { clearTimeout(deb); deb = setTimeout(() => { q = search.value.trim(); page = 1; load(true) }, 300) })

  clear(main).append(
    h("div.panel.flex",
      h("label.field", "Status", h("select", { onchange: (e) => { status = e.target.value; page = 1; load(true) } },
        [["approved", "Godkända"], ["pending", "Väntar"], ["rejected", "Nekade"], ["removed", "Borta från YouTube"], ["", "Alla"]].map(([v, l]) => h("option", { value: v }, l)))),
      h("label.field", "Program", programSelect("", (v) => { program = v; page = 1; load(true) }, "Alla program")),
      h("label.field", "Sök", search),
      count,
    ),
    h("div.panel", list, h("div", { style: { marginTop: "10px" } }, more)),
  )

  async function load(reset) {
    const f = []
    if (status) f.push(`status='${status}'`)
    if (program) f.push(`program='${program}'`)
    if (q) f.push(`(title~${JSON.stringify(q)} || channel~${JSON.stringify(q)})`)
    const r = await pb.list("videos", { filter: f.join(" && "), sort: "-created", perPage: 60, page })
    if (reset) clear(list)
    count.textContent = r.totalItems + " st"
    more.hidden = page >= r.totalPages
    if (!r.items.length && reset) list.append(h("div.empty", "Inga videor här."))
    for (const v of r.items) list.append(videoRow(v))
  }
  await load(true)
}

function videoRow(v) {
  const save = async (data) => { try { await pb.update("videos", v.id, data); toast("Sparat") } catch (e) { toast(e.message) } }
  const row = h("div.row-compact",
    h("img", { src: thumb(v.yt_id), alt: "", style: { cursor: "pointer" }, onclick: () => window.open("https://www.youtube.com/watch?v=" + v.yt_id, "_blank") }),
    h("div.t",
      h("div", h("b", v.title || v.yt_id)),
      h("div.small.muted", v.channel, v.duration ? " · " + Math.round(v.duration / 60) + " min" : "", v.removed_reason ? " · " + v.removed_reason : ""),
      h("div.flex", { style: { marginTop: "6px" } },
        programSelect(v.program, (val) => save({ program: val })),
        langSelect(v.language, (val) => save({ language: val })),
        h("select", { onchange: (e) => save({ status: e.target.value }) },
          [["approved", "Godkänd"], ["pending", "Väntar"], ["rejected", "Nekad"], ["removed", "Borttagen"]].map(([s, l]) => h("option", { value: s, selected: s === v.status }, l))),
        h("button.btn.bad", { onclick: async () => { if (confirm("Radera helt? (Tittarhistoriken för klippet försvinner också)")) { await pb.del("videos", v.id); row.remove() } } }, "Radera"),
      ),
    ),
  )
  return row
}

// --------------------------------------------------------------- källor --

async function viewSources() {
  const r = await pb.list("sources", { sort: "-created" })
  clear(main).append(h("div.panel.stack",
    h("h2", "Kanaler & spellistor"),
    h("p.muted", "Lägg till nya under ”Lägg till”. Nya klipp hämtas automatiskt var 6:e timme."),
    r.items.length ? r.items.map(sourceRow) : h("div.empty", "Inga källor ännu."),
  ))
}

function sourceRow(s) {
  const save = async (data) => { try { await pb.update("sources", s.id, data); toast("Sparat") } catch (e) { toast(e.message) } }
  const auto = h("input", { type: "checkbox", checked: s.auto_approve, onchange: (e) => save({ auto_approve: e.target.checked }) })
  const active = h("input", { type: "checkbox", checked: s.active, onchange: (e) => save({ active: e.target.checked }) })
  const syncBtn = h("button.btn", { onclick: async () => {
    syncBtn.disabled = true
    try { const x = await api("POST", `/api/bion/sources/${s.id}/sync`); toast(`${x.added} nya klipp`); refreshPending() } catch (e) { toast(e.message) }
    syncBtn.disabled = false
  } }, "Hämta nu")
  const row = h("div.editor",
    h("div.wide",
      h("b", (s.kind === "channel" ? "📺 " : "📃 ") + (s.title || s.yt_id)), " ",
      h("a.small", { href: s.url, target: "_blank", rel: "noopener" }, "öppna på YouTube"),
      h("div.small.muted", "Senast hämtad: " + fmtDate(s.last_synced), s.last_error ? h("span.badge.bad", " fel: " + s.last_error) : null),
    ),
    h("label.field", "Program", programSelect(s.program, (v) => save({ program: v }))),
    h("label.field", "Språk", langSelect(s.language, (v) => save({ language: v }))),
    h("label.check", auto, "Godkänn automatiskt"),
    h("label.check", active, "Aktiv"),
    h("div.flex", syncBtn, h("button.btn.bad", { onclick: async () => {
      if (!confirm("Ta bort källan? Redan tillagda videor ligger kvar.")) return
      await pb.del("sources", s.id); row.remove()
    } }, "Ta bort")),
  )
  return row
}

// -------------------------------------------------------------- program --

async function viewPrograms() {
  await loadRefs()
  const list = h("div.stack", programs.map((p) => programEditor(p)))
  clear(main).append(h("div.panel.stack",
    h("div.flex", h("h2", "Program"), h("button.btn.primary.right", { onclick: () => list.prepend(programEditor(null)) }, "+ Nytt program")),
    h("p.muted", "Program blir knapparna högst upp i barnvyn. Markera ”snabbt program” för t.ex. PAW Patrol – då får barnet bara se ett per dag (ändras under Inställningar)."),
    list,
    programs.length ? null : h("div.empty", "Inga program ännu – skapa t.ex. Babblarna, Bamse, Pino."),
  ))
}

function programEditor(p) {
  const d = p ? { ...p } : { name: "", emoji: "📺", color: "#6c63ff", is_fast: false, hidden: false, sort: programs.length + 1 }
  const name = h("input", { value: d.name, placeholder: "Namn" })
  const emoji = h("input", { value: d.emoji, maxLength: 8, style: { width: "70px" } })
  const col = h("input", { type: "color", value: d.color || "#6c63ff" })
  const fast = h("input", { type: "checkbox", checked: d.is_fast })
  const hidden = h("input", { type: "checkbox", checked: d.hidden })
  const sort = h("input", { type: "number", value: d.sort || 0, style: { width: "80px" } })
  const file = h("input", { type: "file", accept: "image/*" })
  const img = h("div.pimg", { style: { background: d.color || "#6c63ff" } },
    p && p.image ? h("img", { src: `/api/files/programs/${p.id}/${p.image}?thumb=320x200`, alt: "" }) : d.emoji)
  const box = h("div.editor",
    img,
    h("label.field", "Namn", name),
    h("label.field", "Emoji", emoji),
    h("label.field", "Färg", col),
    h("label.field", "Ordning", sort),
    h("label.field", "Egen bild", file),
    h("label.check", fast, "Snabbt program"),
    h("label.check", hidden, "Dölj"),
    h("div.flex",
      h("button.btn.primary", { onclick: save }, p ? "Spara" : "Skapa"),
      p ? h("button.btn.bad", { onclick: del }, "Ta bort") : null,
    ),
  )
  async function save() {
    const fd = new FormData()
    fd.append("name", name.value.trim())
    fd.append("emoji", emoji.value.trim())
    fd.append("color", col.value)
    fd.append("is_fast", fast.checked)
    fd.append("hidden", hidden.checked)
    fd.append("sort", sort.value || 0)
    if (file.files[0]) fd.append("image", file.files[0])
    try {
      if (p) await pb.update("programs", p.id, null, fd)
      else await api("POST", "/api/collections/programs/records", undefined, fd)
      toast("Sparat")
      viewPrograms()
    } catch (e) { toast(e.message) }
  }
  async function del() {
    if (!confirm(`Ta bort ${p.name}? Videorna blir kvar men utan program.`)) return
    await pb.del("programs", p.id)
    viewPrograms()
  }
  return box
}

// ----------------------------------------------------------------- barn --

async function viewChildren() {
  await loadRefs()
  const list = h("div.stack", children.map((c) => childEditor(c)))
  clear(main).append(h("div.panel.stack",
    h("div.flex", h("h2", "Barn"), h("button.btn.primary.right", { onclick: () => list.prepend(childEditor(null)) }, "+ Lägg till barn")),
    h("p.muted", "0 betyder obegränsat. En biljett dras när en film setts i minst 20 sekunder. Gränserna gäller alla skärmar tillsammans."),
    list,
    children.length ? null : h("div.empty", "Lägg till ditt första barn."),
  ))
}

function childEditor(c) {
  const d = c ? { ...c } : { name: "", emoji: "🦄", color: "#ff9fce", daily_tickets: 5, daily_minutes: 45, bedtime_from: "19:00", bedtime_to: "06:30", allowed_programs: [], sort: children.length + 1 }
  const name = h("input", { value: d.name })
  const emoji = h("input", { value: d.emoji, maxLength: 8, style: { width: "70px" } })
  const col = h("input", { type: "color", value: d.color || "#ff9fce" })
  const tickets = h("input", { type: "number", min: 0, value: d.daily_tickets || 0, style: { width: "90px" } })
  const minutes = h("input", { type: "number", min: 0, value: d.daily_minutes || 0, style: { width: "90px" } })
  const from = h("input", { type: "time", value: d.bedtime_from || "" })
  const to = h("input", { type: "time", value: d.bedtime_to || "" })
  const allowed = new Set(d.allowed_programs || [])
  const checks = h("div.checks", programs.map((p) => h("label.check",
    h("input", { type: "checkbox", checked: allowed.has(p.id), onchange: (e) => e.target.checked ? allowed.add(p.id) : allowed.delete(p.id) }),
    (p.emoji || "") + " " + p.name)))
  return h("div.editor",
    h("label.field", "Namn", name),
    h("label.field", "Emoji", emoji),
    h("label.field", "Färg", col),
    h("label.field", "Biljetter/dag", tickets),
    h("label.field", "Minuter/dag", minutes),
    h("label.field", "Läggdags från", from),
    h("label.field", "Bion öppnar", to),
    h("div.wide", h("div.small.muted", "Tillåtna program (inget ikryssat = alla):"), checks),
    h("div.flex.wide",
      h("button.btn.primary", { onclick: async () => {
        const data = {
          name: name.value.trim(), emoji: emoji.value.trim(), color: col.value,
          daily_tickets: +tickets.value || 0, daily_minutes: +minutes.value || 0,
          bedtime_from: from.value, bedtime_to: to.value, allowed_programs: [...allowed],
        }
        try {
          if (c) await pb.update("children", c.id, data)
          else await pb.create("children", { ...data, sort: d.sort })
          toast("Sparat")
          viewChildren()
        } catch (e) { toast(e.message) }
      } }, c ? "Spara" : "Skapa"),
      c ? h("button.btn.bad", { onclick: async () => {
        if (!confirm(`Ta bort ${c.name} och all tittarhistorik?`)) return
        await pb.del("children", c.id)
        viewChildren()
      } }, "Ta bort") : null,
    ),
  )
}

// -------------------------------------------------------------- skärmar --

async function viewDevices() {
  await loadRefs()
  const r = await pb.list("devices", { sort: "-last_seen" })
  clear(main).append(h("div.panel.stack",
    h("h2", "Barnskärmar"),
    h("p.muted", "Koppla en ny skärm genom att öppna barnvyn på den och logga in som förälder en gång. Tar du bort en skärm här loggas den ut direkt."),
    h("div", h("a.btn", { href: "index.html" }, "Öppna barnvyn")),
    r.items.length ? r.items.map((d) => {
      const name = h("input", { value: d.name })
      let childId = d.child
      const sel = h("select", { onchange: (e) => { childId = e.target.value } },
        h("option", { value: "" }, "Alla barn"), children.map((c) => h("option", { value: c.id, selected: c.id === d.child }, (c.emoji || "") + " " + c.name)))
      const row = h("div.editor",
        h("label.field", "Namn", name),
        h("label.field", "Låst till", sel),
        h("div.small.muted", "Senast aktiv: " + fmtDate(d.last_seen)),
        h("div.flex",
          h("button.btn.primary", { onclick: async () => { await pb.update("devices", d.id, { name: name.value, child: childId }); toast("Sparat") } }, "Spara"),
          h("button.btn.bad", { onclick: async () => { if (confirm("Koppla bort skärmen?")) { await pb.del("devices", d.id); row.remove() } } }, "Koppla bort"),
        ),
      )
      return row
    }) : h("div.empty", "Inga skärmar kopplade ännu."),
  ))
}

// ------------------------------------------------------------ inställningar

async function viewSettings() {
  const s = (await pb.list("settings", { perPage: 1 })).items[0]
  const f = {
    app_title: h("input", { value: s.app_title, maxLength: 40 }),
    no_repeat: h("input", { type: "checkbox", checked: s.no_repeat }),
    fast_per_day: h("input", { type: "number", min: 0, value: s.fast_per_day, style: { width: "90px" } }),
    finish_current: h("input", { type: "checkbox", checked: s.finish_current }),
    ticket_seconds: h("input", { type: "number", min: 5, value: s.ticket_seconds, style: { width: "90px" } }),
    ai_enabled: h("input", { type: "checkbox", checked: s.ai_enabled }),
    ai_daily_count: h("input", { type: "number", min: 1, max: 30, value: s.ai_daily_count, style: { width: "90px" } }),
    ai_guidance: h("textarea", { value: s.ai_guidance }),
  }
  f.ai_guidance.value = s.ai_guidance || ""
  clear(main).append(
    h("div.panel.stack",
      h("h2", "Regler"),
      h("label.field", "Namn på bion", f.app_title),
      h("label.check", f.no_repeat, "Ingen upprepning samma dag"),
      h("label.field", "Snabba program per dag", f.fast_per_day),
      h("label.check", f.finish_current, "Låt pågående film spelas klart när tiden tar slut"),
      h("label.field", "Sekunder innan en biljett dras", f.ticket_seconds),
    ),
    h("div.panel.stack",
      h("h2", "🤖 AI-förslag"),
      h("p.muted", "Varje morgon söker Claude efter nya klipp som liknar det ni godkänt (och undviker det ni nekat). Förslagen hamnar under ”Granska”. Kräver ANTHROPIC_API_KEY i .env."),
      h("label.check", f.ai_enabled, "Föreslå nya klipp varje dag"),
      h("label.field", "Antal förslag per dag", f.ai_daily_count),
      h("label.field", "Önskemål till AI:n", f.ai_guidance),
    ),
    h("div", h("button.btn.primary", { onclick: async () => {
      try {
        await pb.update("settings", s.id, {
          app_title: f.app_title.value.trim() || "Mysbion",
          no_repeat: f.no_repeat.checked,
          fast_per_day: +f.fast_per_day.value || 0,
          finish_current: f.finish_current.checked,
          ticket_seconds: Math.max(5, +f.ticket_seconds.value || 20),
          ai_enabled: f.ai_enabled.checked,
          ai_daily_count: Math.max(1, Math.min(30, +f.ai_daily_count.value || 10)),
          ai_guidance: f.ai_guidance.value,
        })
        toast("Sparat")
      } catch (e) { toast(e.message) }
    } }, "Spara inställningar")),
  )
}

window.addEventListener("hashchange", () => { tab = (location.hash || "#oversikt").slice(1); if (session) renderShell() })
boot()
