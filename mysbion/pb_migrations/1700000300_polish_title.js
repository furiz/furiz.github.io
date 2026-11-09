/// <reference path="../pb_data/types.d.ts" />
// Eget namn på bion i polskt läge: "Kino Przytulas".

migrate((app) => {
  const c = app.findCollectionByNameOrId("settings")
  c.fields.add(new TextField({ name: "app_title_pl", max: 40 }))
  app.save(c)
  for (const s of app.findRecordsByFilter("settings", "id != ''", "", 0, 0)) {
    s.set("app_title_pl", "Kino Przytulas")
    app.save(s)
  }
}, (app) => {
  const c = app.findCollectionByNameOrId("settings")
  c.fields.removeByName("app_title_pl")
  app.save(c)
})
