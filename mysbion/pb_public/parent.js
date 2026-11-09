import { request, store, h, clear, thumb } from "./api.js"
import { t, getLang, setLang, UI_LANGS, FLAGS, jobText } from "./i18n.js"

const KEY = "mysbion.parent"
const app = document.getElementById("app")
let session = store.get(KEY) // { token, email }
let tab = (location.hash || "#oversikt").slice(1)
let programs = []
let children = []
let pendingCount = 0

const VLANGS = ["sv", "pl", "none", "en", "other"]
const TABS = ["oversikt", "granska", "lagg-till", "videor", "kallor", "program", "barn", "skarmar", "installningar"]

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

function errText(e) {
  if (e && e.code) {
    const k = "err." + e.code
    const s = t(k)
    if (s !== k) return s
  }
  return (e && e.message) || String(e)
}

function logout() {
  store.del(KEY)
  session = null
  renderLogin()
}

// Språkväljare (🇸🇪 / 🇵🇱) – sparas i webbläsaren.
function langSwitch() {
  return h("select.langsel", {
    "aria-label": t("language"),
    onchange: (e) => {
      setLang(e.target.value)
      document.title = t("p.title")
      session ? renderShell() : renderLogin()
    },
  }, Object.keys(UI_LANGS).map((l) => h("option", { value: l, selected: l === getLang() }, UI_LANGS[l])))
}

// ------------------------------------------------------------- start -----

async function boot() {
  document.title = t("p.title")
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
  const top = h("div.flex", { style: { justifyContent: "flex-end", paddingTop: "16px" } }, langSwitch())
  if (setup && setup.needed) {
    const code = h("input", { placeholder: t("p.setup_code_ph") })
    const name = h("input", { placeholder: t("p.your_name_ph") })
    const email = h("input", { type: "email", autocomplete: "username" })
    const pass = h("input", { type: "password", autocomplete: "new-password", placeholder: t("p.pass_ph") })
    clear(app).append(h("div.shell", top, h("div.panel.login.stack",
      h("h1", t("p.welcome")),
      h("p.muted", t("p.welcome_text")),
      !setup.enabled ? h("p.err", t("p.setup_disabled")) : null,
      h("label.field", t("p.setup_code"), code),
      h("label.field", t("p.your_name"), name),
      h("label.field", t("email"), email),
      h("label.field", t("password"), pass),
      err,
      h("button.btn.primary", { onclick: async () => {
        err.textContent = ""
        try {
          await request("POST", "/api/bion/setup", { body: { code: code.value.trim(), name: name.value, email: email.value.trim(), password: pass.value } })
          await doLogin(email.value.trim(), pass.value)
        } catch (e) { err.textContent = errText(e) }
      } }, t("p.create_account")),
    )))
    return
  }
  const email = h("input", { type: "email", autocomplete: "username" })
  const pass = h("input", { type: "password", autocomplete: "current-password" })
  const go = async () => {
    err.textContent = ""
    try { await doLogin(email.value.trim(), pass.value) } catch { err.textContent = t("bad_login") }
  }
  pass.addEventListener("keydown", (e) => { if (e.key === "Enter") go() })
  clear(app).append(h("div.shell", top, h("div.panel.login.stack",
    h("h1", t("p.login_title")),
    h("label.field", t("email"), email),
    h("label.field", t("password"), pass),
    err,
    h("button.btn.primary", { onclick: go }, t("login")),
    h("a.small", { href: "index.html" }, t("p.to_kidview")),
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
        getLang() === "pl" ? h("div.logo", "🍿 Kino ", h("span", "Przytulas")) : h("div.logo", "🍿 Mys", h("span", "bion")),
        h("div.grow"),
        langSwitch(),
        h("a.btn", { href: "index.html" }, t("p.kidview")),
        h("button.btn", { onclick: logout }, t("logout")),
      ),
      h("nav.tabs", TABS.map((id) =>
        h("button.tab" + (tab === id ? ".on" : ""), { onclick: () => go(id) },
          t("tab." + id), id === "granska" && pendingCount ? h("span.count", pendingCount) : null),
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

function updateBadge() {
  const badge = document.querySelector(".tab .count")
  if (badge) { badge.textContent = pendingCount; badge.hidden = !pendingCount }
}

async function refreshPending() {
  try {
    pendingCount = (await pb.list("videos", { filter: "status='pending'", perPage: 1, fields: "id" })).totalItems
    updateBadge()
  } catch {}
}

function renderTab() {
  const views = {
    oversikt: viewOverview, granska: viewReview, "lagg-till": viewAdd, videor: viewVideos,
    kallor: viewSources, program: viewPrograms, barn: viewChildren, skarmar: viewDevices, installningar: viewSettings,
  }
  ;(views[tab] || viewOverview)().catch((e) => {
    clear(main).append(h("div.panel", h("p.err", t("p.error", { msg: errText(e) }))))
  })
}

// ------------------------------------------------------------ hjälp ------

function toast(text) {
  document.querySelectorAll(".toast").forEach((x) => x.remove())
  const el = h("div.toast", text)
  document.body.append(el)
  setTimeout(() => el.remove(), 2400)
}

function programSelect(value, onchange, emptyLabel = t("p.no_program")) {
  return h("select", { onchange: (e) => onchange(e.target.value) },
    h("option", { value: "" }, emptyLabel),
    programs.map((p) => h("option", { value: p.id, selected: p.id === value }, (p.emoji ? p.emoji + " " : "") + p.name)))
}

function langSelect(value, onchange) {
  return h("select", { onchange: (e) => onchange(e.target.value) },
    VLANGS.map((v) => h("option", { value: v, selected: v === (value || "sv") }, t("vlang." + v))))
}

function fmtMin(secs) {
  const m = Math.round(secs / 60)
  if (m < 60) return t("min", { n: m })
  return t("hmin", { h: Math.floor(m / 60), m: m % 60 })
}

function locale() { return getLang() === "pl" ? "pl-PL" : "sv-SE" }

function fmtDate(s) {
  if (!s) return t("p.never")
  const d = new Date(s.replace(" ", "T"))
  return d.toLocaleString(locale(), { dateStyle: "short", timeStyle: "short" })
}

function color(c, i) {
  const palette = ["#5b4bd6", "#ff7a59", "#1f9d61", "#e0a100", "#d6409f", "#2b8ae2"]
  return c.color || palette[i % palette.length]
}

function preview(wrap, ytId) {
  const existing = wrap.parentElement.querySelector("iframe")
  if (existing) { existing.remove(); return }
  wrap.parentElement.append(h("iframe", {
    src: `https://www.youtube-nocookie.com/embed/${ytId}?autoplay=1&rel=0&playsinline=1&hl=${getLang()}`,
    allow: "autoplay; encrypted-media; picture-in-picture", allowfullscreen: true,
  }))
}

function ymd(d) {
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`
}

// ---------------------------------------------------------- översikt -----

async function viewOverview() {
  const days = 14
  const s = await api("GET", "/api/bion/stats?days=" + days)
  const kidColor = {}
  s.children.forEach((c, i) => { kidColor[c.id] = color(c, i) })

  const dayList = []
  for (let i = days - 1; i >= 0; i--) {
    const d = new Date(); d.setHours(12); d.setDate(d.getDate() - i)
    dayList.push(ymd(d))
  }
  const byDay = {}
  for (const r of s.per_day) (byDay[r.day] = byDay[r.day] || []).push(r)
  const maxSecs = Math.max(600, ...dayList.map((d) => (byDay[d] || []).reduce((a, r) => a + r.secs, 0)))
  const chart = h("div.chart", { role: "img", "aria-label": t("o.chart_aria") }, dayList.map((d) => {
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
  const why = { bedtime: t("o.why_bedtime"), tickets: t("o.why_tickets"), minutes: t("o.why_minutes") }

  clear(main).append(
    h("div.kpis", s.children.map((c, i) => {
      const td = c.today
      return h("div.kpi",
        h("div.face", { style: { background: color(c, i) } }, c.emoji || "🙂"),
        h("div",
          h("div", h("b", c.name), t("o.today")),
          h("div.big", t("min", { n: td.minutes_used })),
          h("div.small.muted",
            td.tickets_total ? t("o.tickets_of", { used: td.tickets_used, total: td.tickets_total }) : t("o.films", { n: td.tickets_used }),
            td.minutes_total ? t("o.max", { n: td.minutes_total }) : "",
            td.open ? "" : t("o.closed", { why: why[td.reason] || td.reason })),
          h("button.btn.small.reset", { onclick: async (ev) => {
            if (!confirm(t("o.reset_confirm", { name: c.name }))) return
            ev.target.disabled = true
            try { await api("POST", "/api/bion/reset", { child: c.id }); toast(t("o.reset_done", { name: c.name })); renderTab() }
            catch (e) { toast(errText(e)); ev.target.disabled = false }
          } }, t("o.reset")),
        ),
      )
    }), h("div.kpi", h("div.face", { style: { background: "var(--gold)" } }, "📅"), h("div", h("div", t("o.week")), h("div.big", fmtMin(totalWeek)), h("div.small.muted", t("o.all_kids"))))),
    h("div.panel",
      h("div.flex", h("h2", t("o.per_day")), h("span.muted.small.right", t("o.per_day_hint", { n: days }))),
      chart,
      h("div.legend", s.children.map((c) => h("span", h("i", { style: { background: kidColor[c.id] } }), c.name))),
    ),
    h("div.cols",
      h("div.panel", h("h3", t("o.per_program")),
        s.per_program.length ? h("div.stack", s.per_program.map((p) => h("div.hbar",
          h("span.name", p.program ? p.name : t("nochild")), h("span.track", h("i", { style: { width: (p.secs / progMax * 100) + "%" } })), h("span.small.muted", fmtMin(p.secs))))) : h("p.muted", t("o.nothing"))),
      h("div.panel", h("h3", t("o.top")),
        s.top.length ? s.top.map((x) => h("div.row-compact", h("img", { src: thumb(x.yt_id), alt: "" }), h("div.t", h("div", x.title), h("div.small.muted", `${t("o.times", { n: x.cnt })} · ${fmtMin(x.secs)}`)))) : h("p.muted", t("o.nothing"))),
    ),
    h("div.cols",
      h("div.panel", h("h3", t("o.recent")),
        s.recent.length ? s.recent.slice(0, 15).map((r) => h("div.row-compact",
          h("img", { src: thumb(r.yt_id), alt: "" }),
          h("div.t", h("div", r.title), h("div.small.muted", `${r.child} · ${fmtDate(r.created)} · ${fmtMin(r.secs)}${r.completed ? t("o.whole") : ""}${r.device ? " · " + r.device : ""}`)))) : h("p.muted", t("o.nothing"))),
      h("div.panel.stack", h("h3", t("o.auto")),
        h("div.small", t("o.counts", { a: s.counts.approved, p: s.counts.pending, r: s.counts.rejected, x: s.counts.removed })),
        jobRow("ai", t("o.job_ai"), j.ai_last_run, j.ai_last_status, !j.ai_configured ? t("o.ai_nokey") : (!j.ai_enabled ? t("o.ai_off_note") : "")),
        jobRow("sync", t("o.job_sync"), j.sync_last_run, j.sync_last_status),
        jobRow("check", t("o.job_check"), j.check_last_run, j.check_last_status),
      ),
    ),
  )
}

function jobRow(name, label, last, status, note) {
  const btn = h("button.btn", { onclick: async () => {
    btn.disabled = true
    btn.textContent = t("o.running")
    try {
      const r = await api("POST", "/api/bion/jobs/" + name)
      toast(jobText(r.status))
      await refreshPending()
      renderTab()
    } catch (e) { toast(errText(e)); btn.disabled = false; btn.textContent = t("o.run") }
  } }, t("o.run"))
  const st = jobText(status)
  return h("div.row-compact",
    h("div.t", h("div", h("b", label)), h("div.small.muted.wrap", t("o.last", { when: fmtDate(last) }) + (st ? " – " + st : "")), note ? h("div.small.muted.wrap", note) : null),
    btn,
  )
}

// ------------------------------------------------------------ granska ----

async function viewReview() {
  const res = await pb.list("videos", { filter: "status='pending'", sort: "-created", expand: "source" })
  const list = h("div.list")
  const head = h("div.panel.flex",
    h("div", h("h2", t("r.title")), h("div.muted.small", t("r.text") + " " + t("a.lang_hint"))),
    res.items.length ? h("button.btn.good.right", { onclick: async () => {
      if (!confirm(t("r.approve_all_confirm", { n: res.items.length }))) return
      for (const v of res.items) await pb.update("videos", v.id, { status: "approved" })
      toast(t("r.all_approved"))
      await refreshPending()
      renderTab()
    } }, t("r.approve_all")) : null,
  )
  clear(main).append(head, list)
  if (!res.items.length) {
    list.append(h("div.panel.empty", t("r.empty")))
    return
  }
  for (const v of res.items) list.append(reviewItem(v))
}

function reviewItem(v) {
  const data = { program: v.program, language: v.language || "sv" }
  const wrap = h("div.thumbwrap", h("img.thumb", { src: thumb(v.yt_id), alt: "", onclick: () => preview(wrap, v.yt_id) }))
  const origin = {
    ai: h("span.badge.ai", t("r.ai")),
    source: h("span.badge", "📺 " + (v.expand && v.expand.source ? v.expand.source.title : t("r.source"))),
    manual: h("span.badge", t("r.manual")),
  }[v.origin] || null
  const item = h("div.item",
    wrap,
    h("div.stack",
      h("div", h("div.title", v.title || v.yt_id), h("div.meta", v.channel, " · ", h("span.badge", t("vlang." + (v.language || "sv"))), " ", origin)),
      v.ai_reason ? h("div.reason", v.ai_reason) : null,
      h("div.actions",
        programSelect(v.program, (val) => { data.program = val }),
        langSelect(v.language, (val) => { data.language = val }),
        h("button.btn.good", { onclick: () => decide("approved") }, t("r.approve")),
        h("button.btn.bad", { onclick: () => decide("rejected") }, t("r.reject")),
      ),
    ),
  )
  async function decide(status) {
    try {
      await pb.update("videos", v.id, { ...data, status })
      item.remove()
      pendingCount = Math.max(0, pendingCount - 1)
      updateBadge()
      toast(status === "approved" ? t("r.approved") : t("r.rejected"))
    } catch (e) { toast(errText(e)) }
  }
  return item
}

// ----------------------------------------------------------- lägg till ---

function addResultText(x) {
  if (x.code) {
    let s
    if (x.code === "source_added" || x.code === "source_exists") s = t("a." + x.code, { n: x.n }) + (x.auto ? t("a.auto_yes") : t("a.auto_no"))
    else s = t("a." + x.code)
    if (s !== "a." + x.code) return s
  }
  return x.message || ""
}

async function viewAdd() {
  const text = h("textarea", { placeholder: t("a.placeholder") })
  let program = "", language = getLang() === "pl" ? "pl" : "sv"
  const auto = h("input", { type: "checkbox", checked: true })
  const results = h("div.results")
  const btn = h("button.btn.primary", { onclick: async () => {
    if (!text.value.trim()) return
    btn.disabled = true
    btn.textContent = t("a.fetching")
    clear(results)
    try {
      const r = await api("POST", "/api/bion/add", { text: text.value, program, language, auto_approve: auto.checked })
      for (const x of r.results) results.append(h("div." + (x.ok ? "ok" : "no"), h("b", x.title || x.input), " – ", addResultText(x)))
      if (r.results.every((x) => x.ok)) text.value = ""
      await refreshPending()
    } catch (e) { results.append(h("div.no", errText(e))) }
    btn.disabled = false
    btn.textContent = t("a.add")
  } }, t("a.add"))

  clear(main).append(h("div.panel.stack",
    h("h2", t("a.title")),
    h("p.muted", t("a.text")),
    h("p.muted.small", t("a.lang_hint")),
    text,
    h("div.flex",
      h("label.field", t("tab.program"), programSelect("", (v) => { program = v })),
      h("label.field", t("language"), langSelect(language, (v) => { language = v })),
      h("label.check", auto, t("a.auto")),
    ),
    h("div", btn),
    results,
  ))
}

// -------------------------------------------------------------- videor ---

async function viewVideos() {
  let status = "approved", program = "", q = "", page = 1
  const list = h("div.stack")
  const more = h("button.btn", { onclick: () => { page++; load(false) } }, t("v.more"))
  const count = h("span.muted.small")
  const search = h("input", { type: "search", placeholder: t("v.search_ph") })
  let deb
  search.addEventListener("input", () => { clearTimeout(deb); deb = setTimeout(() => { q = search.value.trim(); page = 1; load(true) }, 300) })

  clear(main).append(
    h("div.panel.flex",
      h("label.field", t("v.status"), h("select", { onchange: (e) => { status = e.target.value; page = 1; load(true) } },
        [["approved", "v.approved"], ["pending", "v.pending"], ["rejected", "v.rejected"], ["removed", "v.removed"], ["", "v.all"]].map(([v, l]) => h("option", { value: v }, t(l))))),
      h("label.field", t("tab.program"), programSelect("", (v) => { program = v; page = 1; load(true) }, t("p.all_programs"))),
      h("label.field", t("v.search"), search),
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
    count.textContent = t("v.count", { n: r.totalItems })
    more.hidden = page >= r.totalPages
    if (!r.items.length && reset) list.append(h("div.empty", t("v.empty")))
    for (const v of r.items) list.append(videoRow(v))
  }
  await load(true)
}

function videoRow(v) {
  const save = async (data) => { try { await pb.update("videos", v.id, data); toast(t("saved")) } catch (e) { toast(errText(e)) } }
  const reason = v.removed_reason ? (t("a." + v.removed_reason) !== "a." + v.removed_reason ? t("a." + v.removed_reason) : v.removed_reason) : ""
  const row = h("div.row-compact",
    h("img", { src: thumb(v.yt_id), alt: "", style: { cursor: "pointer" }, onclick: () => window.open("https://www.youtube.com/watch?v=" + v.yt_id, "_blank") }),
    h("div.t",
      h("div", h("b", v.title || v.yt_id)),
      h("div.small.muted", v.channel, v.duration ? " · " + t("min", { n: Math.round(v.duration / 60) }) : "", reason ? " · " + reason : ""),
      h("div.flex", { style: { marginTop: "6px" } },
        programSelect(v.program, (val) => save({ program: val })),
        langSelect(v.language, (val) => save({ language: val })),
        h("select", { onchange: (e) => save({ status: e.target.value }) },
          ["approved", "pending", "rejected", "removed"].map((s) => h("option", { value: s, selected: s === v.status }, t("v.s_" + s)))),
        h("button.btn.bad", { onclick: async () => { if (confirm(t("v.delete_confirm"))) { await pb.del("videos", v.id); row.remove() } } }, t("v.delete")),
      ),
    ),
  )
  return row
}

// --------------------------------------------------------------- källor --

async function viewSources() {
  const r = await pb.list("sources", { sort: "-created" })
  clear(main).append(h("div.panel.stack",
    h("h2", t("s.title")),
    h("p.muted", t("s.text")),
    r.items.length ? r.items.map(sourceRow) : h("div.empty", t("s.empty")),
  ))
}

function sourceRow(s) {
  const save = async (data) => { try { await pb.update("sources", s.id, data); toast(t("saved")) } catch (e) { toast(errText(e)) } }
  const auto = h("input", { type: "checkbox", checked: s.auto_approve, onchange: (e) => save({ auto_approve: e.target.checked }) })
  const active = h("input", { type: "checkbox", checked: s.active, onchange: (e) => save({ active: e.target.checked }) })
  const syncBtn = h("button.btn", { onclick: async () => {
    syncBtn.disabled = true
    try { const x = await api("POST", `/api/bion/sources/${s.id}/sync`); toast(t("s.fetched", { n: x.added })); refreshPending() } catch (e) { toast(errText(e)) }
    syncBtn.disabled = false
  } }, t("s.fetch"))
  const row = h("div.editor",
    h("div.wide",
      h("b", (s.kind === "channel" ? "📺 " : "📃 ") + (s.title || s.yt_id)), " ",
      h("a.small", { href: s.url, target: "_blank", rel: "noopener" }, t("s.open")),
      h("div.small.muted", t("s.last", { when: fmtDate(s.last_synced) }), s.last_error ? h("span.badge.bad", t("s.error", { msg: s.last_error })) : null),
    ),
    h("label.field", t("tab.program"), programSelect(s.program, (v) => save({ program: v }))),
    h("label.field", t("language"), langSelect(s.language, (v) => save({ language: v }))),
    h("label.check", auto, t("s.auto")),
    h("label.check", active, t("s.active")),
    h("div.flex", syncBtn, h("button.btn.bad", { onclick: async () => {
      if (!confirm(t("s.delete_confirm"))) return
      await pb.del("sources", s.id); row.remove()
    } }, t("delete"))),
  )
  return row
}

// -------------------------------------------------------------- program --

async function viewPrograms() {
  await loadRefs()
  const list = h("div.stack", programs.map((p) => programEditor(p)))
  clear(main).append(h("div.panel.stack",
    h("div.flex", h("h2", t("pr.title")), h("button.btn.primary.right", { onclick: () => list.prepend(programEditor(null)) }, t("pr.new"))),
    h("p.muted", t("pr.text")),
    list,
    programs.length ? null : h("div.empty", t("pr.empty")),
  ))
}

function programEditor(p) {
  const d = p ? { ...p } : { name: "", emoji: "📺", color: "#6c63ff", is_fast: false, hidden: false, sort: programs.length + 1 }
  const name = h("input", { value: d.name })
  const emoji = h("input", { value: d.emoji, maxLength: 8 })
  const col = h("input", { type: "color", value: d.color || "#6c63ff" })
  const fast = h("input", { type: "checkbox", checked: d.is_fast })
  const hidden = h("input", { type: "checkbox", checked: d.hidden })
  const sort = h("input", { type: "number", value: d.sort || 0 })
  const file = h("input", { type: "file", accept: "image/*" })
  const img = h("div.pimg", { style: { background: d.color || "#6c63ff" } },
    p && p.image ? h("img", { src: `/api/files/programs/${p.id}/${p.image}?thumb=320x200`, alt: "" }) : d.emoji)
  const box = h("div.editor",
    img,
    h("label.field", t("pr.name"), name),
    h("label.field", t("pr.emoji"), emoji),
    h("label.field", t("pr.color"), col),
    h("label.field", t("pr.sort"), sort),
    h("label.field", t("pr.image"), file),
    h("label.check", fast, t("pr.fast")),
    h("label.check", hidden, t("pr.hidden")),
    h("div.flex",
      h("button.btn.primary", { onclick: save }, p ? t("save") : t("create")),
      p ? h("button.btn.bad", { onclick: del }, t("delete")) : null,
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
      toast(t("saved"))
      viewPrograms()
    } catch (e) { toast(errText(e)) }
  }
  async function del() {
    if (!confirm(t("pr.delete_confirm", { name: p.name }))) return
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
    h("div.flex", h("h2", t("c.title")), h("button.btn.primary.right", { onclick: () => list.prepend(childEditor(null)) }, t("c.new"))),
    h("p.muted", t("c.text")),
    list,
    children.length ? null : h("div.empty", t("c.empty")),
  ))
}

function childEditor(c) {
  const d = c ? { ...c } : {
    name: "", emoji: "🦄", color: "#ff9fce", daily_tickets: 5, daily_minutes: 45, bedtime_from: "19:00", bedtime_to: "06:30",
    allowed_programs: [], sort: children.length + 1,
  }
  const name = h("input", { value: d.name })
  const emoji = h("input", { value: d.emoji, maxLength: 8 })
  const col = h("input", { type: "color", value: d.color || "#ff9fce" })
  const tickets = h("input", { type: "number", min: 0, value: d.daily_tickets || 0 })
  const minutes = h("input", { type: "number", min: 0, value: d.daily_minutes || 0 })
  const from = h("input", { type: "time", value: d.bedtime_from || "" })
  const to = h("input", { type: "time", value: d.bedtime_to || "" })
  const photoFile = h("input", { type: "file", accept: "image/*" })
  const photoRemove = h("input", { type: "checkbox" })
  const photoPrev = h("div.avatar-prev", { style: { background: d.color || "#ff9fce" } },
    c && c.photo ? h("img", { src: `/api/files/children/${c.id}/${c.photo}?thumb=600x0`, alt: "" }) : (d.emoji || "🙂"))
  photoFile.addEventListener("change", () => {
    const f = photoFile.files[0]
    if (f) clear(photoPrev).append(h("img", { src: URL.createObjectURL(f), alt: "" }))
  })
  const allowed = new Set(d.allowed_programs || [])
  const checks = h("div.checks", programs.map((p) => h("label.check",
    h("input", { type: "checkbox", checked: allowed.has(p.id), onchange: (e) => e.target.checked ? allowed.add(p.id) : allowed.delete(p.id) }),
    (p.emoji || "") + " " + p.name)))
  return h("div.editor",
    photoPrev,
    h("label.field", t("c.name"), name),
    h("label.field", t("c.photo"), photoFile),
    c && c.photo ? h("label.check", photoRemove, t("c.photo_remove")) : null,
    h("label.field", t("pr.emoji"), emoji),
    h("label.field", t("pr.color"), col),
    h("label.field", t("c.tickets"), tickets),
    h("label.field", t("c.minutes"), minutes),
    h("label.field", t("c.bed_from"), from),
    h("label.field", t("c.bed_to"), to),
    h("div.wide", h("div.small.muted", t("c.allowed")), checks),
    h("div.flex.wide",
      h("button.btn.primary", { onclick: async () => {
        const data = {
          name: name.value.trim(), emoji: emoji.value.trim(), color: col.value,
          daily_tickets: +tickets.value || 0, daily_minutes: +minutes.value || 0,
          bedtime_from: from.value, bedtime_to: to.value, allowed_programs: [...allowed],
        }
        try {
          if (photoRemove.checked) data.photo = null
          const rec = c ? await pb.update("children", c.id, data) : await pb.create("children", { ...data, sort: d.sort })
          if (photoFile.files[0]) {
            const fd = new FormData()
            fd.append("photo", photoFile.files[0])
            await pb.update("children", rec.id, null, fd)
          }
          toast(t("saved"))
          viewChildren()
        } catch (e) { toast(errText(e)) }
      } }, c ? t("save") : t("create")),
      c ? h("button.btn.bad", { onclick: async () => {
        if (!confirm(t("c.delete_confirm", { name: c.name }))) return
        await pb.del("children", c.id)
        viewChildren()
      } }, t("delete")) : null,
    ),
  )
}

// -------------------------------------------------------------- skärmar --

async function viewDevices() {
  await loadRefs()
  const r = await pb.list("devices", { sort: "-last_seen" })
  clear(main).append(h("div.panel.stack",
    h("h2", t("d.title")),
    h("p.muted", t("d.text")),
    h("div", h("a.btn", { href: "index.html" }, t("d.open"))),
    r.items.length ? r.items.map((d) => {
      const name = h("input", { value: d.name })
      let childId = d.child
      const sel = h("select", { onchange: (e) => { childId = e.target.value } },
        h("option", { value: "" }, t("d.all")), children.map((c) => h("option", { value: c.id, selected: c.id === d.child }, (c.emoji || "") + " " + c.name)))
      const row = h("div.editor",
        h("label.field", t("d.name"), name),
        h("label.field", t("d.locked"), sel),
        h("div.small.muted", t("d.seen", { when: fmtDate(d.last_seen) })),
        h("div.flex",
          h("button.btn.primary", { onclick: async () => { await pb.update("devices", d.id, { name: name.value, child: childId }); toast(t("saved")) } }, t("save")),
          h("button.btn.bad", { onclick: async () => { if (confirm(t("d.unpair_confirm"))) { await pb.del("devices", d.id); row.remove() } } }, t("d.unpair")),
        ),
      )
      return row
    }) : h("div.empty", t("d.empty")),
  ))
}

// ---------------------------------------------------- familjen i bakgrunden

function familyPanel(s) {
  const list = h("div.family-list")
  const render = (names) => {
    clear(list)
    if (!names.length) list.append(h("p.muted.small", t("st.family_empty")))
    for (const n of names) {
      list.append(h("div.family-item",
        h("img", { src: `/api/files/settings/${s.id}/${n}?thumb=400x0`, alt: "" }),
        h("button.btn.bad", { onclick: async () => {
          try { const r = await pb.update("settings", s.id, { "family_images-": [n] }); render(r.family_images || []) } catch (e) { toast(errText(e)) }
        } }, "✕"),
      ))
    }
  }
  const input = h("input", { type: "file", accept: "image/*", multiple: true })
  const add = h("button.btn.primary", { onclick: async () => {
    if (!input.files.length) return
    const fd = new FormData()
    for (const f of input.files) fd.append("family_images+", f)
    add.disabled = true
    try { const r = await pb.update("settings", s.id, null, fd); input.value = ""; render(r.family_images || []); toast(t("saved")) }
    catch (e) { toast(errText(e)) }
    add.disabled = false
  } }, t("st.family_add"))
  render(s.family_images || [])
  return h("div.panel.stack",
    h("h2", t("st.family")),
    h("p.muted", t("st.family_text")),
    list,
    h("div.flex", input, add),
  )
}

// ------------------------------------------------------------ inställningar

async function viewSettings() {
  const s = (await pb.list("settings", { perPage: 1 })).items[0]
  const f = {
    app_title: h("input", { value: s.app_title, maxLength: 40 }),
    app_title_pl: h("input", { value: s.app_title_pl || "Kino Przytulas", maxLength: 40 }),
    no_repeat: h("input", { type: "checkbox", checked: s.no_repeat }),
    fast_per_day: h("input", { type: "number", min: 0, value: s.fast_per_day, style: { width: "90px" } }),
    ticket_seconds: h("input", { type: "number", min: 5, value: s.ticket_seconds, style: { width: "90px" } }),
    ai_enabled: h("input", { type: "checkbox", checked: s.ai_enabled }),
    ai_daily_count: h("input", { type: "number", min: 1, max: 30, value: s.ai_daily_count, style: { width: "90px" } }),
    ai_guidance: h("textarea"),
  }
  f.ai_guidance.value = s.ai_guidance || ""
  clear(main).append(
    h("div.panel.stack",
      h("h2", t("st.rules")),
      h("label.field", t("st.app_title"), f.app_title),
      h("label.field", t("st.app_title_pl"), f.app_title_pl),
      h("label.check", f.no_repeat, t("st.no_repeat")),
      h("label.field", t("st.fast"), f.fast_per_day),
      h("label.field", t("st.ticket_seconds"), f.ticket_seconds),
    ),
    familyPanel(s),
    h("div.panel.stack",
      h("h2", t("st.ai")),
      h("p.muted", t("st.ai_text")),
      h("label.check", f.ai_enabled, t("st.ai_enabled")),
      h("label.field", t("st.ai_count"), f.ai_daily_count),
      h("label.field", t("st.ai_guidance"), f.ai_guidance),
    ),
    h("div", h("button.btn.primary", { onclick: async () => {
      try {
        await pb.update("settings", s.id, {
          app_title: f.app_title.value.trim() || "Mysbion",
          app_title_pl: f.app_title_pl.value.trim() || "Kino Przytulas",
          no_repeat: f.no_repeat.checked,
          fast_per_day: +f.fast_per_day.value || 0,
          ticket_seconds: Math.max(5, +f.ticket_seconds.value || 20),
          ai_enabled: f.ai_enabled.checked,
          ai_daily_count: Math.max(1, Math.min(30, +f.ai_daily_count.value || 10)),
          ai_guidance: f.ai_guidance.value,
        })
        toast(t("saved"))
      } catch (e) { toast(errText(e)) }
    } }, t("st.save"))),
  )
}

window.addEventListener("hashchange", () => { tab = (location.hash || "#oversikt").slice(1); if (session) renderShell() })
boot()
