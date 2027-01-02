"use strict"

// Exercise the installed handler over loopback. No Matrix client or Discord
// client is involved, and the HTTPS origin in the returned URL is never used.
const assert = require("node:assert/strict")
const http = require("node:http")
const {once} = require("node:events")
const sharp = require("sharp")
const {createAvatars, readPicture} = require(process.argv[2])
const origin = "https://apps.example.org"
const room = "!room:example.org", user = "@tester:example.org"
const first = "mxc://example.org/portrait", second = "mxc://example.org/newPortrait"
const minute = 60_000

function request(port, path, method = "GET") {
  return new Promise((resolve, reject) => {
    const req = http.request({host: "127.0.0.1", port, path, method, agent: false}, res => {
      const chunks = []
      res.on("data", chunk => chunks.push(chunk))
      res.on("error", reject)
      res.on("end", () => resolve({status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks)}))
    })
    req.setTimeout(5000, () => req.destroy(Error("Avatar response timed out")))
    req.on("error", reject)
    req.end()
  })
}

async function checkMediaLimit() {
  const chunk = Buffer.alloc(2_500_000, 42)
  async function download(advertised, extraByte) {
    let pulls = 0, cancelled = false
    const body = new ReadableStream({
      pull(controller) {
        if (++pulls <= 2) controller.enqueue(chunk)
        else if (pulls === 3 && extraByte) controller.enqueue(Uint8Array.of(1))
        else controller.close()
      },
      cancel() { cancelled = true }
    }, {highWaterMark: 0})
    const result = await readPicture({async getMedia(mxc, options) {
      assert.equal(mxc, first)
      assert.equal(options.redirect, "error")
      return new Response(body, {headers: advertised ? {"content-length": advertised} : {}})
    }}, first)
    return {result, pulls, cancelled}
  }
  const exact = await download("5000000", false)
  assert.equal(exact.result.length, 5_000_000)
  assert.equal(exact.result[4_999_999], 42)
  // Reject an advertised oversize before reading. Enforce the same limit
  // while streaming without a length or with a falsely small one.
  assert.deepEqual(await download("5000001", true), {result: undefined, pulls: 0, cancelled: true})
  for (const length of [undefined, "1"]) {
    assert.deepEqual(await download(length, true), {result: undefined, pulls: 3, cancelled: true})
  }
}

async function check() {
  await checkMediaLimit()
  const portrait = background => sharp({create: {width: 240, height: 160, channels: 3, background}})
  const original = await portrait("red").withExif({IFD0: {Artist: "Synthetic Artist"}}).png().toBuffer()
  assert.ok((await sharp(original).metadata()).exif)
  const padded = Buffer.alloc(5_000_001)
  original.copy(padded)
  const large = await sharp({create: {width: 4097, height: 4097, channels: 3, background: "red"}})
    .png({compressionLevel: 1}).toBuffer()
  assert.ok(large.length < 5_000_000)
  const webp = "mxc://example.org/anotherPortrait"
  const media = new Map([
    [first, original], [second, await portrait("blue").jpeg().toBuffer()],
    [webp, await portrait("green").webp().toBuffer()],
    ["mxc://example.org/tooManyBytes", padded], ["mxc://example.org/tooManyPixels", large],
    ["mxc://example.org/broken", Buffer.from("not a picture")],
    ["mxc://example.org/vector", Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"/>')]
  ])
  let time = Date.UTC(2027, 0, 1)
  const reads = []
  const avatars = createAvatars({origin, now: () => time, readMedia: async mxc => {
    reads.push(mxc)
    if (!media.has(mxc)) throw Error("Synthetic media failure")
    return media.get(mxc)
  }})
  for (const invalid of [
    undefined, null, "", 123, {}, "https://example.org/portrait", "file:///portrait",
    "mxc:///portrait", "mxc://example.org/", first + "/extra", first + "?x=1", first + "#fragment"
  ]) assert.equal(await avatars.url(room, user, invalid), undefined)
  assert.equal(await avatars.url("", user, first), undefined)
  assert.equal(await avatars.url(room, "", first), undefined)
  assert.deepEqual(reads, [])
  for (const key of ["broken", "vector", "tooManyBytes", "tooManyPixels", "unavailable"]) {
    assert.equal(await avatars.url(room, user, "mxc://example.org/" + key), undefined)
  }

  const server = http.createServer(avatars.handle)
  server.listen(0, "127.0.0.1")
  await once(server, "listening")
  try {
    const port = server.address().port
    const pathFor = async (...args) => {
      const url = await avatars.url(...args)
      assert.match(url, /^https:\/\/apps\.example\.org\/avatars\/[0-9a-f]{64}$/)
      return new URL(url).pathname
    }
    const path = await pathFor(room, user, first)
    const anotherUser = await pathFor(room, "@other:example.org", first)
    const anotherRoom = await pathFor("!opaqueRoom", user, first)
    assert.equal(new Set([path, anotherUser, anotherRoom]).size, 3)
    for (const method of ["GET", "HEAD"]) {
      const {status, headers, body} = await request(port, path, method)
      assert.equal(status, 200)
      assert.equal(headers["content-type"], "image/png")
      assert.match(headers["cache-control"], /(?:^|,\s*)no-store(?:,|$)/i)
      if (method === "HEAD") {
        assert.equal(body.length, 0)
        continue
      }
      const meta = await sharp(body).metadata()
      assert.deepEqual([meta.format, meta.width, meta.height], ["png", 128, 128])
      for (const key of ["exif", "icc", "iptc", "xmp"]) assert.equal(meta[key], undefined)
      assert.equal(body.includes("Synthetic Artist"), false)
    }
    for (const bad of ["/", "/avatars/", path.slice(0, -1), path + "0", path + "/", path + "?x=1",
      "/avatars/%" + path.charCodeAt(9).toString(16) + path.slice(10),
      "/avatars/" + "z".repeat(64), "/avatars/" + "0".repeat(64)]) {
      assert.equal((await request(port, bad)).status, 404)
    }
    assert.ok((await request(port, path, "POST")).status >= 400)

    // Only a new send in the same room by the same user renews the URL.
    time += 14 * minute
    assert.equal(await pathFor(room, user, first), path)
    assert.equal((await request(port, anotherUser)).status, 200)
    time += 2 * minute
    assert.equal((await request(port, anotherUser)).status, 404)
    assert.equal((await request(port, anotherRoom, "HEAD")).status, 404)
    time += 13 * minute - 1
    assert.equal((await request(port, path)).status, 200)
    time += 2
    assert.equal((await request(port, path)).status, 404)

    const renewed = await pathFor(room, user, first)
    const changed = await pathFor(room, user, second)
    assert.notEqual(changed, renewed)
    assert.equal((await request(port, renewed)).status, 404)
    const blue = await request(port, changed)
    assert.equal(blue.status, 200)
    assert.equal((await sharp(blue.body).metadata()).format, "png")
    assert.ok((await sharp(blue.body).stats()).channels[2].mean > 240)
    const last = await pathFor(room, user, webp)
    assert.notEqual(last, changed)
    assert.equal((await request(port, last)).status, 200)
    assert.equal(await avatars.url(room, user, "mxc://example.org/unavailable"), undefined)
    assert.equal((await request(port, last)).status, 404)
    assert.equal(await avatars.url(room, user, null), undefined)
  } finally {
    server.close()
  }
  console.log("OOYE avatar privacy, conversion and expiry checks passed")
}

check().catch(error => {
  console.error(error)
  process.exitCode = 1
})
