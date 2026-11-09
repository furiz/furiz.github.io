/// <reference path="../pb_data/types.d.ts" />
// Familjen i designen: egen bild per barn (avatar) och familjebilder i bakgrunden.
// Bilderna laddas upp i föräldravyn och lagras bara på den egna servern.

const IMAGES = ["image/jpeg", "image/png", "image/webp", "image/gif"]

migrate((app) => {
  const children = app.findCollectionByNameOrId("children")
  children.fields.add(new FileField({ name: "photo", maxSelect: 1, maxSize: 10485760, mimeTypes: IMAGES, thumbs: ["600x0"] }))
  app.save(children)

  const settings = app.findCollectionByNameOrId("settings")
  settings.fields.add(new FileField({ name: "family_images", maxSelect: 12, maxSize: 10485760, mimeTypes: IMAGES, thumbs: ["400x0"] }))
  app.save(settings)
}, (app) => {
  const children = app.findCollectionByNameOrId("children")
  children.fields.removeByName("photo")
  app.save(children)
  const settings = app.findCollectionByNameOrId("settings")
  settings.fields.removeByName("family_images")
  app.save(settings)
})
