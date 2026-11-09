/// <reference path="../pb_data/types.d.ts" />
// Språket väljs nu i barnvyn (svenska/polska), inte per barn. Ta bort barnens språkfält.

migrate((app) => {
  const children = app.findCollectionByNameOrId("children")
  if (children.fields.getByName("language")) {
    children.fields.removeByName("language")
    app.save(children)
  }
}, (app) => {
  const children = app.findCollectionByNameOrId("children")
  children.fields.add(new SelectField({ name: "language", maxSelect: 1, values: ["sv", "pl"] }))
  app.save(children)
})
