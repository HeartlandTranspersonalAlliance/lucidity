"use strict"

// Installed as src/lucidity-avatars.cjs. Only the outbound relay can populate
// this cache. The listener has no download, lookup-by-MXC or file routes.
const http = require("node:http")
const {randomBytes} = require("node:crypto")
const sharp = require("sharp")
const limit = 5_000_000
const lifetime = 15 * 60_000

async function readPicture(api, mxc) {
  // OOYE authenticates at the pinned loopback homeserver. Never follow a
  // redirect or pass any headers from an avatar request through to Matrix.
  const res = await api.getMedia(mxc, {redirect: "error", signal: AbortSignal.timeout(4000)})
  if (Number(res.headers.get("content-length")) > limit) {
    await res.body.cancel()
    return
  }
  const chunks = []
  let size = 0
  for await (const chunk of res.body) {
    size += chunk.length
    if (size > limit) return
    chunks.push(chunk)
  }
  return Buffer.concat(chunks, size)
}

async function thumbnail(bytes) {
  if (!Buffer.isBuffer(bytes) || bytes.length > limit || bytes.length < 12) return
  // Keep vector formats and the disabled decoders out of the image pipeline.
  const header = bytes.subarray(0, 12).toString("hex")
  if (!/^(89504e470d0a1a0a|ffd8ff|52494646.{8}57454250)/.test(header)) return
  return sharp(bytes, {limitInputPixels: 16_000_000, pages: 1})
    .timeout({seconds: 3}).rotate().resize(128, 128).png().toBuffer()
}

function createAvatars({origin, readMedia, now = Date.now}) {
  if (!/^https:\/\/[a-z0-9.-]+$/.test(origin) || new URL(origin).origin !== origin) {
    throw Error("Invalid public avatar origin")
  }
  const members = new Map()
  const pictures = new Map()
  let busy = 0

  function remove(entry) {
    if (members.get(entry.key) !== entry) return
    members.delete(entry.key)
    pictures.delete(entry.path)
    clearTimeout(entry.timer)
  }

  async function url(room, user, mxc) {
    if (!room || !user) return
    const key = JSON.stringify([room, user])
    let entry = members.get(key)
    if (entry && (entry.mxc !== mxc || entry.expires <= now())) {
      remove(entry)
      entry = undefined
    }
    if (typeof mxc !== "string" || mxc.length > 512 ||
        !/^mxc:\/\/(?:[a-z0-9_-]+(?:\.[a-z0-9_-]+)*|\[[a-f0-9:.]+\])(?::\d{1,5})?\/[a-z0-9_-]+$/i.test(mxc)) return
    if (!entry) {
      if (busy >= 2) return
      // Bound both decode memory and resident PNGs on the 512 MiB bridge.
      if (members.size >= 192) remove(members.values().next().value)
      entry = {key, mxc, path: "/avatars/" + randomBytes(32).toString("hex")}
      members.set(key, entry)
      busy++
      entry.ready = Promise.resolve().then(() => readMedia(mxc)).then(thumbnail)
        .catch(() => undefined).finally(() => { busy-- })
    }
    const png = await entry.ready
    // A profile change during an in-flight read invalidates its old result.
    if (!png || members.get(key) !== entry) {
      remove(entry)
      return
    }
    entry.png = png
    entry.expires = now() + lifetime
    pictures.set(entry.path, entry)
    clearTimeout(entry.timer)
    entry.timer = setTimeout(() => remove(entry), lifetime).unref()
    return origin + entry.path
  }

  function handle(req, res) {
    res.setHeader("Cache-Control", "private, no-store")
    res.setHeader("X-Content-Type-Options", "nosniff")
    const entry = pictures.get(req.url)
    if (entry && entry.expires <= now()) remove(entry)
    if (!["GET", "HEAD"].includes(req.method) || !entry || !pictures.has(req.url)) {
      res.writeHead(404).end()
      return
    }
    res.writeHead(200, {"Content-Type": "image/png", "Content-Length": entry.png.length})
    res.end(req.method === "HEAD" ? undefined : entry.png)
  }
  return {url, handle}
}

function start(api) {
  const avatars = createAvatars({
    origin: process.env.LUCIDITY_AVATAR_ORIGIN,
    readMedia: mxc => readPicture(api, mxc)
  })
  http.createServer(avatars.handle).listen(6694, "127.0.0.1")
  return avatars
}
module.exports = {createAvatars, readPicture, start}
