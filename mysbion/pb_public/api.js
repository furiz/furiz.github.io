// Liten fetch-wrapper mot PocketBase + lagring som tål privat läge.

export const store = {
  get(key, fallback = null) {
    try { const v = localStorage.getItem(key); return v === null ? fallback : JSON.parse(v) } catch { return fallback }
  },
  set(key, value) {
    try { localStorage.setItem(key, JSON.stringify(value)) } catch {}
  },
  del(key) {
    try { localStorage.removeItem(key) } catch {}
  },
}

export class ApiError extends Error {
  constructor(status, body) {
    super((body && body.message) || `HTTP ${status}`)
    this.status = status
    this.code = body && body.code
    this.data = body && body.data
  }
}

export async function request(method, path, { token, body, form, keepalive } = {}) {
  const headers = {}
  if (token) headers.Authorization = token
  let payload
  if (form) payload = form
  else if (body !== undefined) { headers["Content-Type"] = "application/json"; payload = JSON.stringify(body) }
  const res = await fetch(path, { method, headers, body: payload, keepalive: !!keepalive })
  let data = null
  const text = await res.text()
  if (text) { try { data = JSON.parse(text) } catch { data = { message: text } } }
  if (!res.ok) throw new ApiError(res.status, data)
  return data
}

export function thumb(ytId, size = "mq") {
  return `https://i.ytimg.com/vi/${encodeURIComponent(ytId)}/${size}default.jpg`
}

// Minimal hyperscript: h("div.klass#id", { onclick }, ...barn)
export function h(tag, attrs, ...children) {
  const m = tag.match(/^([a-z0-9-]+)?((?:[.#][\w-]+)*)$/i)
  const el = document.createElement(m[1] || "div")
  for (const part of (m[2] || "").match(/[.#][\w-]+/g) || []) {
    if (part[0] === ".") el.classList.add(part.slice(1))
    else el.id = part.slice(1)
  }
  if (attrs && (typeof attrs !== "object" || attrs instanceof Node || Array.isArray(attrs))) {
    children.unshift(attrs)
    attrs = null
  }
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === undefined || v === null || v === false) continue
    if (k.startsWith("on")) el.addEventListener(k.slice(2), v)
    else if (k === "style" && typeof v === "object") {
      for (const [sk, sv] of Object.entries(v)) {
        if (sv === undefined || sv === null) continue
        if (sk.startsWith("--")) el.style.setProperty(sk, sv)
        else el.style[sk] = sv
      }
    }
    else if (k === "html") el.innerHTML = v
    else if (k in el && k !== "list" && typeof v !== "string") el[k] = v
    else el.setAttribute(k, v === true ? "" : v)
  }
  const add = (c) => {
    if (c === null || c === undefined || c === false) return
    if (Array.isArray(c)) c.forEach(add)
    else el.append(c instanceof Node ? c : document.createTextNode(String(c)))
  }
  children.forEach(add)
  return el
}

export function clear(el) { while (el.firstChild) el.removeChild(el.firstChild); return el }
