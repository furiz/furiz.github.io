/// <reference path="../pb_data/types.d.ts" />
// Mysbion – grundschema.
// Alla samlingar är låsta till inloggade föräldrar (users). Barnskärmar (devices)
// pratar enbart med de egna /api/bion/*-rutterna i pb_hooks, som kontrollerar allt.

const PARENT = '@request.auth.collectionName = "users"'
const ANY_AUTH = '@request.auth.id != ""'

function stamps() {
  return [
    { name: "created", type: "autodate", onCreate: true, onUpdate: false },
    { name: "updated", type: "autodate", onCreate: true, onUpdate: true },
  ]
}

function rules(c, list, view) {
  c.listRule = list
  c.viewRule = view
  c.createRule = PARENT
  c.updateRule = PARENT
  c.deleteRule = PARENT
  return c
}

migrate((app) => {
  // --- Föräldrar: ingen öppen registrering -------------------------------
  const users = app.findCollectionByNameOrId("users")
  users.createRule = null
  users.listRule = PARENT
  users.viewRule = PARENT
  users.updateRule = "id = @request.auth.id"
  users.deleteRule = null
  app.save(users)

  // --- Inställningar (en enda post) --------------------------------------
  const settings = rules(new Collection({
    type: "base",
    name: "settings",
    fields: [
      { name: "app_title", type: "text", max: 40 },
      { name: "no_repeat", type: "bool" },
      { name: "fast_per_day", type: "number", min: 0, onlyInt: true },
      { name: "finish_current", type: "bool" },
      { name: "ticket_seconds", type: "number", min: 0, onlyInt: true },
      { name: "ai_enabled", type: "bool" },
      { name: "ai_daily_count", type: "number", min: 0, max: 30, onlyInt: true },
      { name: "ai_guidance", type: "text", max: 4000 },
      { name: "ai_last_run", type: "date" },
      { name: "ai_last_status", type: "text", max: 2000 },
      { name: "check_last_run", type: "date" },
      { name: "check_last_status", type: "text", max: 2000 },
      { name: "sync_last_run", type: "date" },
      { name: "sync_last_status", type: "text", max: 2000 },
      ...stamps(),
    ],
  }), PARENT, PARENT)
  settings.createRule = null
  settings.deleteRule = null
  app.save(settings)

  const s = new Record(settings)
  s.set("app_title", "Mysbion")
  s.set("no_repeat", true)
  s.set("fast_per_day", 1)
  s.set("finish_current", true)
  s.set("ticket_seconds", 20)
  s.set("ai_enabled", false)
  s.set("ai_daily_count", 10)
  s.set("ai_guidance", "Lugnt tempo, svenskt tal i första hand. Inga unboxing-, överraskningsägg- eller clickbait-klipp. Gärna officiella kanaler (t.ex. UR, SVT, Babblarna, Bamse).")
  app.save(s)

  // --- Program / kategorier ---------------------------------------------
  const programs = rules(new Collection({
    type: "base",
    name: "programs",
    fields: [
      { name: "name", type: "text", required: true, max: 40 },
      { name: "emoji", type: "text", max: 16 },
      { name: "color", type: "text", max: 16 },
      { name: "image", type: "file", maxSelect: 1, maxSize: 5242880, mimeTypes: ["image/jpeg", "image/png", "image/webp", "image/gif"], thumbs: ["320x200"] },
      { name: "is_fast", type: "bool" },
      { name: "hidden", type: "bool" },
      { name: "sort", type: "number", onlyInt: true },
      ...stamps(),
    ],
  }), ANY_AUTH, ANY_AUTH)
  app.save(programs)

  // --- Barn --------------------------------------------------------------
  const children = rules(new Collection({
    type: "base",
    name: "children",
    fields: [
      { name: "name", type: "text", required: true, max: 40 },
      { name: "emoji", type: "text", max: 16 },
      { name: "color", type: "text", max: 16 },
      { name: "daily_tickets", type: "number", min: 0, onlyInt: true },
      { name: "daily_minutes", type: "number", min: 0, onlyInt: true },
      { name: "bedtime_from", type: "text", max: 5, pattern: "^$|^([01][0-9]|2[0-3]):[0-5][0-9]$" },
      { name: "bedtime_to", type: "text", max: 5, pattern: "^$|^([01][0-9]|2[0-3]):[0-5][0-9]$" },
      { name: "allowed_programs", type: "relation", collectionId: programs.id, maxSelect: 999, cascadeDelete: false },
      { name: "sort", type: "number", onlyInt: true },
      ...stamps(),
    ],
  }), PARENT, PARENT)
  app.save(children)

  // --- Källor: hela kanaler/spellistor ----------------------------------
  const sources = rules(new Collection({
    type: "base",
    name: "sources",
    fields: [
      { name: "kind", type: "select", required: true, maxSelect: 1, values: ["channel", "playlist"] },
      { name: "yt_id", type: "text", required: true, max: 64 },
      { name: "title", type: "text", max: 200 },
      { name: "url", type: "url" },
      { name: "program", type: "relation", collectionId: programs.id, maxSelect: 1, cascadeDelete: false },
      { name: "language", type: "select", maxSelect: 1, values: ["sv", "en", "none", "other"] },
      { name: "auto_approve", type: "bool" },
      { name: "active", type: "bool" },
      { name: "last_synced", type: "date" },
      { name: "last_error", type: "text", max: 1000 },
      ...stamps(),
    ],
    indexes: ["CREATE UNIQUE INDEX idx_sources_kind_yt ON sources (kind, yt_id)"],
  }), PARENT, PARENT)
  app.save(sources)

  // --- Videor ------------------------------------------------------------
  const videos = rules(new Collection({
    type: "base",
    name: "videos",
    fields: [
      { name: "yt_id", type: "text", required: true, min: 11, max: 11, pattern: "^[A-Za-z0-9_-]{11}$" },
      { name: "title", type: "text", max: 300 },
      { name: "channel", type: "text", max: 200 },
      { name: "program", type: "relation", collectionId: programs.id, maxSelect: 1, cascadeDelete: false },
      { name: "status", type: "select", required: true, maxSelect: 1, values: ["pending", "approved", "rejected", "removed"] },
      { name: "origin", type: "select", maxSelect: 1, values: ["manual", "source", "ai"] },
      { name: "source", type: "relation", collectionId: sources.id, maxSelect: 1, cascadeDelete: false },
      { name: "language", type: "select", maxSelect: 1, values: ["sv", "en", "none", "other"] },
      { name: "ai_reason", type: "text", max: 1000 },
      { name: "duration", type: "number", min: 0, onlyInt: true },
      { name: "removed_reason", type: "text", max: 300 },
      { name: "checked", type: "date" },
      { name: "approved_at", type: "date" },
      ...stamps(),
    ],
    indexes: [
      "CREATE UNIQUE INDEX idx_videos_yt ON videos (yt_id)",
      "CREATE INDEX idx_videos_status ON videos (status)",
    ],
  }), PARENT, PARENT)
  app.save(videos)

  // --- Barnskärmar (egen auth-samling) ----------------------------------
  const devices = new Collection({
    type: "auth",
    name: "devices",
    listRule: PARENT,
    viewRule: PARENT + " || id = @request.auth.id",
    createRule: null, // skapas via /api/bion/pair
    updateRule: PARENT,
    deleteRule: PARENT,
    passwordAuth: { enabled: true, identityFields: ["email"] },
    authToken: { duration: 2592000 }, // 30 dagar, klienten loggar in igen vid behov
    fields: [
      { name: "name", type: "text", max: 60 },
      { name: "child", type: "relation", collectionId: children.id, maxSelect: 1, cascadeDelete: false },
      { name: "last_seen", type: "date" },
      ...stamps(),
    ],
  })
  app.save(devices)

  // --- Favoriter ---------------------------------------------------------
  const favorites = rules(new Collection({
    type: "base",
    name: "favorites",
    fields: [
      { name: "child", type: "relation", required: true, collectionId: children.id, maxSelect: 1, cascadeDelete: true },
      { name: "video", type: "relation", required: true, collectionId: videos.id, maxSelect: 1, cascadeDelete: true },
      ...stamps(),
    ],
    indexes: ["CREATE UNIQUE INDEX idx_fav_child_video ON favorites (child, video)"],
  }), PARENT, PARENT)
  app.save(favorites)

  // --- Tittarlogg --------------------------------------------------------
  const sessions = rules(new Collection({
    type: "base",
    name: "sessions",
    fields: [
      { name: "child", type: "relation", required: true, collectionId: children.id, maxSelect: 1, cascadeDelete: true },
      { name: "video", type: "relation", required: true, collectionId: videos.id, maxSelect: 1, cascadeDelete: true },
      { name: "program", type: "relation", collectionId: programs.id, maxSelect: 1, cascadeDelete: false },
      { name: "device", type: "relation", collectionId: devices.id, maxSelect: 1, cascadeDelete: false },
      { name: "day", type: "text", required: true, max: 10 },
      { name: "seconds", type: "number", min: 0, onlyInt: true },
      { name: "is_fast", type: "bool" },
      { name: "completed", type: "bool" },
      ...stamps(),
    ],
    indexes: [
      "CREATE INDEX idx_sessions_child_day ON sessions (child, day)",
      "CREATE INDEX idx_sessions_day ON sessions (day)",
    ],
  }), PARENT, PARENT)
  sessions.createRule = null
  sessions.updateRule = null
  app.save(sessions)
}, (app) => {
  for (const name of ["sessions", "favorites", "devices", "videos", "sources", "children", "programs", "settings"]) {
    try { app.delete(app.findCollectionByNameOrId(name)) } catch (_) {}
  }
})
