/// <reference path="../pb_data/types.d.ts" />
// Mysbion – API-rutter och schemalagda jobb.
// OBS: varje handler körs isolerat, därför require() inuti varje funktion.

// Webbsidans filer (html/js/css) ska alltid kontrolleras mot servern, annars visar
// Cloudflare och webbläsare/TV-appen gamla versioner i flera timmar efter en uppdatering.
// "no-cache" = får sparas men måste valideras (billigt: 304 om inget ändrats).
routerUse((e) => {
  const path = e.request.url.path
  if (!path.startsWith("/api/") && !path.startsWith("/_/")) {
    e.response.header().set("Cache-Control", "no-cache")
  }
  return e.next()
})

// ======================================================= barnskärmen ======

// Allt barnvyn behöver vid start: titel, barn (med dagens status) och program.
routerAdd("GET", "/api/bion/state", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const settings = U.settings()
    let device = null
    if (e.auth.collection().name === "devices") {
      e.auth.set("last_seen", U.nowIso())
      $app.unsafeWithoutHooks().save(e.auth)
      device = { id: e.auth.id, name: e.auth.getString("name"), child: e.auth.getString("child") }
    }
    let children = $app.findRecordsByFilter("children", "id != ''", "sort,name", 0, 0)
    if (device && device.child) children = children.filter((c) => c.id === device.child)
    const programs = C.programMap()
    const lang = e.request.url.query().get("lang") === "pl" ? "pl" : "sv"
    const withContent = C.programsWithContent(lang)
    return {
      title: settings ? settings.getString("app_title") : "Mysbion",
      title_pl: (settings && settings.getString("app_title_pl")) || "Kino Przytulas",
      // Familjebilder i bakgrunden (laddas upp i föräldravyn, lagras bara här).
      family: settings ? (settings.getStringSlice("family_images") || []).map((f) =>
        "/api/files/settings/" + settings.id + "/" + f + "?thumb=400x0") : [],
      device: device,
      children: children.map((c) => ({
        id: c.id,
        name: c.getString("name"),
        emoji: c.getString("emoji"),
        color: c.getString("color"),
        photo: c.getString("photo") ? "/api/files/children/" + c.id + "/" + c.getString("photo") + "?thumb=600x0" : "",
        status: C.publicStatus(C.childStatus(c, settings)),
        programs: Object.keys(programs)
          .filter((pid) => withContent[pid] && C.programAllowed(c, pid, programs))
          .map((pid) => C.programJson(programs[pid])),
      })),
    }
  })
}, $apis.requireAuth("devices", "users"))

routerAdd("GET", "/api/bion/feed", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const q = e.request.url.query()
    const childId = q.get("child")
    if (e.auth.collection().name === "devices") {
      const locked = e.auth.getString("child")
      if (locked && locked !== childId) throw C.httpError(403, "wrong_child", "Fel barn")
    }
    const child = $app.findRecordById("children", childId)
    return C.feed(child, U.settings(), {
      program: q.get("program") || "",
      favorites: q.get("fav") === "1",
      lang: q.get("lang") === "pl" ? "pl" : "sv",
    })
  })
}, $apis.requireAuth("devices", "users"))

routerAdd("POST", "/api/bion/start", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const b = U.body(e)
    return C.startSession(e.auth, U.str(b.child), U.str(b.video))
  })
}, $apis.requireAuth("devices", "users"))

routerAdd("POST", "/api/bion/progress", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const b = U.body(e)
    return C.progress(e.auth, U.str(b.session), b.seconds, !!b.completed, b.duration)
  })
}, $apis.requireAuth("devices", "users"))

routerAdd("POST", "/api/bion/favorite", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const b = U.body(e)
    return C.toggleFavorite(e.auth, U.str(b.child), U.str(b.video), !!b.on)
  })
}, $apis.requireAuth("devices", "users"))

// ========================================================= föräldrar ======

// Kopplar en ny barnskärm. Föräldern loggar in en gång på enheten; enheten får
// egna slumpade inloggningsuppgifter som bara kan läsa godkända videor.
routerAdd("POST", "/api/bion/pair", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  return U.handle(e, () => {
    const b = U.body(e)
    const col = $app.findCollectionByNameOrId("devices")
    const d = new Record(col)
    const email = "skarm-" + $security.randomStringWithAlphabet(12, "abcdefghijklmnopqrstuvwxyz0123456789") + "@mysbion.local"
    const password = $security.randomString(40)
    d.setEmail(email)
    d.setPassword(password)
    d.setVerified(true)
    d.set("name", U.clip(b.name || "Barnskärm", 60))
    if (b.child) {
      $app.findRecordById("children", U.str(b.child))
      d.set("child", U.str(b.child))
    }
    $app.save(d)
    return { id: d.id, email: email, password: password }
  })
}, $apis.requireAuth("users"))

routerAdd("POST", "/api/bion/add", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const b = U.body(e)
    return {
      results: C.addLinks(U.str(b.text), {
        program: U.str(b.program),
        language: U.str(b.language) || "sv",
        auto_approve: b.auto_approve !== false,
      }),
    }
  })
}, $apis.requireAuth("users"))

// Nollställ dagens biljetter/minuter/"sett idag" för ett barn (statistiken behålls).
routerAdd("POST", "/api/bion/reset", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const child = $app.findRecordById("children", U.str(U.body(e).child))
    child.set("reset_at", U.nowIso())
    $app.save(child)
    return { status: C.publicStatus(C.childStatus(child, U.settings())) }
  })
}, $apis.requireAuth("users"))

routerAdd("GET", "/api/bion/stats", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => C.stats(parseInt(e.request.url.query().get("days") || "14", 10)))
}, $apis.requireAuth("users"))

routerAdd("POST", "/api/bion/jobs/{name}", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  return U.handle(e, () => {
    const name = e.request.pathValue("name")
    if (name === "ai") return { status: U.runJob("ai", () => require(`${__hooks}/lib/ai.js`).run(true)) }
    if (name === "check") return { status: U.runJob("check", () => require(`${__hooks}/lib/core.js`).checkAll()) }
    if (name === "sync") return { status: U.runJob("sync", () => require(`${__hooks}/lib/core.js`).syncAll()) }
    throw { __http: true, status: 404, code: "unknown_job", message: "Okänt jobb" }
  })
}, $apis.requireAuth("users"))

routerAdd("POST", "/api/bion/sources/{id}/sync", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  const C = require(`${__hooks}/lib/core.js`)
  return U.handle(e, () => {
    const src = $app.findRecordById("sources", e.request.pathValue("id"))
    return C.syncSource(src, true)
  })
}, $apis.requireAuth("users"))

// Första föräldrakontot. Kräver BION_SETUP_CODE från .env och fungerar bara
// så länge inga föräldrar finns.
routerAdd("GET", "/api/bion/setup", (e) => {
  const n = $app.countRecords("users")
  return e.json(200, { needed: n === 0, enabled: !!$os.getenv("BION_SETUP_CODE") })
})

routerAdd("POST", "/api/bion/setup", (e) => {
  const U = require(`${__hooks}/lib/util.js`)
  return U.handle(e, () => {
    const code = $os.getenv("BION_SETUP_CODE")
    const b = U.body(e)
    if (!code || U.str(b.code) !== code) throw { __http: true, status: 403, code: "bad_code", message: "Fel installationskod" }
    if ($app.countRecords("users") > 0) throw { __http: true, status: 409, code: "exists", message: "Det finns redan ett föräldrakonto" }
    const pw = U.str(b.password)
    if (pw.length < 10) throw { __http: true, status: 400, code: "weak", message: "Lösenordet måste vara minst 10 tecken" }
    const u = new Record($app.findCollectionByNameOrId("users"))
    u.setEmail(U.str(b.email))
    u.setPassword(pw)
    u.setVerified(true)
    u.set("name", U.clip(b.name || "Förälder", 255))
    $app.save(u)
    return { ok: true }
  })
})

// Sätt godkänd-tid när en förälder godkänner en video i föräldravyn.
onRecordUpdateRequest((e) => {
  const prev = e.record.original().getString("status")
  if (prev !== "approved" && e.record.getString("status") === "approved") {
    e.record.set("approved_at", new Date().toISOString().replace("T", " "))
  }
  return e.next()
}, "videos")

// Ändras program eller språk på en kanal/spellista följer redan hämtade klipp med.
onRecordUpdateRequest((e) => {
  const before = e.record.original()
  const progChanged = before.getString("program") !== e.record.getString("program")
  const langChanged = before.getString("language") !== e.record.getString("language")
  e.next()
  if (!progChanged && !langChanged) return
  const vids = $app.findRecordsByFilter("videos", "source = {:s}", "", 0, 0, { s: e.record.id })
  for (const v of vids) {
    if (progChanged) v.set("program", e.record.getString("program"))
    if (langChanged) v.set("language", e.record.getString("language"))
    $app.save(v)
  }
}, "sources")

// ======================================================= schemalagt =======

// Nya klipp från godkända kanaler/spellistor – var sjätte timme.
cronAdd("mysbion_sync", "15 */6 * * *", () => {
  const U = require(`${__hooks}/lib/util.js`)
  U.runJob("sync", () => require(`${__hooks}/lib/core.js`).syncAll())
})

// Ta bort klipp som försvunnit från YouTube – varje natt.
cronAdd("mysbion_check", "30 2 * * *", () => {
  const U = require(`${__hooks}/lib/util.js`)
  U.runJob("check", () => require(`${__hooks}/lib/core.js`).checkAll())
})

// AI-förslag att granska – varje morgon.
cronAdd("mysbion_ai", "0 4 * * *", () => {
  const U = require(`${__hooks}/lib/util.js`)
  U.runJob("ai", () => require(`${__hooks}/lib/ai.js`).run(false))
})
