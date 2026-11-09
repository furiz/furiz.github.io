/// <reference path="../pb_data/types.d.ts" />
// "Nollställ idag": tidpunkt från vilken dagens biljetter/minuter räknas.

migrate((app) => {
  const c = app.findCollectionByNameOrId("children")
  c.fields.add(new DateField({ name: "reset_at" }))
  app.save(c)
}, (app) => {
  const c = app.findCollectionByNameOrId("children")
  c.fields.removeByName("reset_at")
  app.save(c)
})
