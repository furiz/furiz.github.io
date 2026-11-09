/// <reference path="../pb_data/types.d.ts" />
// Polska som språk: språkprofil per barn och "pl" som videospråk.

migrate((app) => {
  const children = app.findCollectionByNameOrId("children")
  children.fields.add(new SelectField({ name: "language", maxSelect: 1, values: ["sv", "pl"] }))
  app.save(children)

  for (const name of ["videos", "sources"]) {
    const c = app.findCollectionByNameOrId(name)
    c.fields.getByName("language").values = ["sv", "pl", "en", "none", "other"]
    app.save(c)
  }
}, (app) => {
  const children = app.findCollectionByNameOrId("children")
  children.fields.removeByName("language")
  app.save(children)
  for (const name of ["videos", "sources"]) {
    const c = app.findCollectionByNameOrId(name)
    c.fields.getByName("language").values = ["sv", "en", "none", "other"]
    app.save(c)
  }
})
