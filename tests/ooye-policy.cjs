"use strict"

// Offline exercise of the installed routes, SQLite migrations and relay policy.
// All external clients and identities are synthetic.
const assert = require("node:assert/strict")
const {ServerResponse} = require("node:http")
const app = require("node:module").createRequire(process.env.OOYE_ROOT + "/start.js")
const db = new (app("better-sqlite3"))(":memory:")
const guild_id = "100000000000000001", id = "100000000000000002", other = "100000000000000003"
const space = "!test_space", room = "!test_room", privateRoom = "!private:test.heartlandta.org"
const unrelated = "!unrelated", dm = "!owner_dm"
const owner = "@dale:test.heartlandta.org", bot = "@_ooye_bot:test.heartlandta.org"
const guild = {id: guild_id, owner_id: "100000000000000004", roles: [{id: guild_id, permissions: "3072"}]}
const channel = {id, guild_id, name: "chat", type: 0, permission_overwrites: []}
const discord = {channels: new Map([[id, channel]]), guilds: new Map([[guild_id, guild]])}
const routes = {}, listeners = {}, joined = []
const router = {get: (path, f) => routes[path] = f, post: (path, f) => routes[path] = f}
const mock = (name, exports) => require.cache[app.resolve(name)] = {exports, loaded: true}
mock("./src/matrix/read-registration", {reg: {as_token: "x".repeat(48), sender_localpart: "_ooye_bot",
  namespaces: {users: [{regex: "^@_ooye_.*:test[.]heartlandta[.]org$"}]}, ooye: {
  server_name: "test.heartlandta.org", bridge_origin: "https://bridge.test.heartlandta.org"
}}})
mock("./addbot", {id: other, permissions: 0})
const deps = {}
const sync = {
  remember: f => f(),
  addTemporaryListener: (_, name, fn) => listeners[name] = fn,
  require: path => deps[path.replace(/^(\.\.?\/)+/, "")] || {}
}
const pass = app("./src/passthrough")
Object.assign(pass, {db, sync, discord, as: {router}})
Object.assign(pass, app("./src/db/orm"))
deps["discord/utils"] = app("./src/discord/utils")
deps.utils = deps["matrix/utils"] = app("./src/matrix/utils")

const state = {}
for (const target of [space, room]) state[target] = {
  "m.room.create": {room_version: "12", type: target === space ? "m.space" : undefined},
  "m.room.name": {name: "Local name"}, "m.room.topic": {topic: "Local topic"},
  "m.room.history_visibility": {history_visibility: "world_readable"},
  "m.room.join_rules": {join_rule: "public"},
  "m.room.power_levels": {events: {"m.room.message": 0}, users: {[bot]: 100}}
}
const dmMembers = [bot, owner]
const categories = ["!topicA", "!topicB"]
const child = state_key => ({type: "m.space.child", state_key, content: {via: ["test.heartlandta.org"]}})
const hierarchy = [{room_id: space, room_type: "m.space", children_state: categories.map(child)}]
for (const category of categories) {
  const leaves = Array.from({length: 6}, (_, i) => category + i)
  if (category === categories[1]) leaves[5] = room
  hierarchy.push({room_id: category, room_type: "m.space", children_state: leaves.map(child)})
  for (const room_id of leaves) hierarchy.push({room_id, name: "Room", children_state: []})
}
deps.mreq = {
  async mreq(method, path, body) {
    if (method === "GET" && path.includes("/hierarchy?")) {
      assert.match(path, /max_depth=2/)
      return path.includes("from=next") ? {rooms: hierarchy.slice(8)} : {rooms: hierarchy.slice(0, 8), next_batch: "next"}
    }
    assert.equal(method, "POST")
    assert.equal(path, "/client/v3/createRoom")
    assert.deepEqual(body.invite, [owner])
    assert.equal(body.preset, "private_chat")
    state[dm] = {"m.room.join_rules": {join_rule: "invite"}}
    for (const event of body.initial_state) state[dm][event.type] = event.content
    return {room_id: dm}
  }
}
let loginURL
const api = {
  async getEvent(roomID, eventID) {
    if (eventID === "$missing") throw Error("Not found")
    return {room_id: eventID === "$here" ? roomID : unrelated, event_id: eventID}
  },
  async joinRoom(target) { joined.push(target) },
  async getInviteState(target) { return {name: "Named", type: target === space ? "m.space" : null} },
  async sendEvent(target, type, content) {
    assert.equal(target, dm)
    assert.equal(type, "m.room.message")
    assert.equal(loginURL, undefined)
    loginURL = new URL(content.body.match(/https:\/\/[^\s]+/)[0])
  },
  async getStateEvent(target, type) { return state[target][type] || null },
  async getStateEventOuter(target, type) { return {sender: owner, content: state[target][type]} },
  async getAllState(target) {
    const events = Object.entries(state[target]).map(([type, content]) => ({type, sender: owner, state_key: "", content}))
    if (target === dm) for (const state_key of dmMembers) {
      events.push({type: "m.room.member", state_key, content: {membership: state_key === owner ? "invite" : "join"}})
    }
    return events
  },
  async sendState(target, type, key, content) {
    assert.ok(["m.room.history_visibility", "m.room.power_levels", "m.room.guest_access", "m.room.join_rules"].includes(type))
    assert.equal(key, "")
    state[target][type] = content
  }
}
const context = {api, db, discord}
const session = {id: "h3", createdAt: Date.now(), data: {state: "test", selfService: false}}
async function visit(path, body) {
  const method = body ? "POST" : "GET"
  const req = {method, url: new URL(path, "https://bridge.test.heartlandta.org"), headers: {"content-type": "application/json"}}
  const res = new ServerResponse(req)
  const event = {
    __is_event__: true, method, path, node: {req, res}, _requestBody: JSON.stringify(body),
    context: {
      sessions: {h3: session}, api,
      getOauth2Token: () => ({token_type: "Bearer", access_token: "x", expires_in: 60, refresh_token: "y", scope: "guilds"}),
      getClient: () => ({user: {getSelf: () => ({id: other}), getGuilds: () => [
        {id: guild_id, permissions: "32"}, {id: other, permissions: "32"}
      ]}})
    }
  }
  await routes[req.url.pathname](event)
  return res
}

;(async () => {
  await app("./src/db/migrate").migrate(db)
  for (const page of ["home", "guild", "guild-not-linked"]) {
    app("@cloudrac3r/pug").compileFile(process.env.OOYE_ROOT + "/src/web/pug/" + page + ".pug")
  }
  delete process.env.LUCIDITY_OOYE_POLICY
  const empty = app("./src/lucidity.cjs")
  assert.equal(empty.guild(guild_id), false)
  assert.throws(() => empty.installQuery(), /configured server/)
  assert.equal(empty.mode(discord, id), undefined)
  delete require.cache[app.resolve("./src/lucidity.cjs")]
  const rehearsal = "100000000000000005"
  const channels = {[id]: "chat", [other]: "read_only", [rehearsal]: "private_test"}
  for (const incomplete of [{guild_id, channels}, {guild_id, channels, space_id: space, rooms: {[id]: room, [other]: room}}]) {
    process.env.LUCIDITY_OOYE_POLICY = JSON.stringify(incomplete)
    assert.equal(app("./src/lucidity.cjs").target(room), false)
    delete require.cache[app.resolve("./src/lucidity.cjs")]
  }
  process.env.LUCIDITY_OOYE_POLICY = JSON.stringify({guild_id, channels, space_id: space, rooms: {[id]: room, [other]: "!topicA1", [rehearsal]: privateRoom}})
  const policy = app("./src/lucidity.cjs")
  const original = app("./src/matrix/api")
  Object.assign(api, {getFullHierarchy: original.getFullHierarchy, generateFullHierarchy: original.generateFullHierarchy, usePrivateChat: original.usePrivateChat})
  await assert.rejects(original.joinRoom(unrelated), /outside pairing policy/)
  await assert.rejects(original.joinRoom(categories[0]), /outside pairing policy/)
  await assert.rejects(original.inviteToRoom(room, owner), /Unexpected relay invitation/)
  await assert.rejects(original.inviteToRoom(unrelated, bot), /Unexpected relay invitation/)
  assert.equal((await api.getFullHierarchy(space)).length, 15)
  assert.ok(policy.owner(owner) && !policy.owner("@dale:elsewhere.test"))
  assert.equal(policy.mode(discord, id), "chat")
  discord.channels.set(other, {...channel, id: other})
  assert.equal(policy.mode(discord, other), "read_only")
  discord.user = {id: other}
  const hidden = {...channel, id: rehearsal, permission_overwrites: []}
  discord.channels.set(rehearsal, hidden)
  assert.equal(policy.mode(discord, rehearsal), undefined)
  hidden.permission_overwrites.push({id: guild_id, type: 0, deny: "1024", allow: "0"})
  assert.equal(policy.mode(discord, rehearsal), undefined)
  hidden.permission_overwrites.push({id: other, type: 1, deny: "0", allow: "1024"})
  assert.equal(policy.mode(discord, rehearsal), "private_test")
  hidden.permission_overwrites.push({id: guild.owner_id, type: 1, deny: "0", allow: "1024"})
  assert.equal(policy.mode(discord, rehearsal), "private_test")
  hidden.permission_overwrites.push({id, type: 0, deny: "0", allow: "1024"})
  assert.equal(policy.mode(discord, rehearsal), undefined)
  guild.roles.push({id, managed: true, tags: {bot_id: other}, permissions: "0"})
  assert.ok(policy.writable(discord, rehearsal))
  hidden.permission_overwrites.push({id, type: 1, deny: "0", allow: "1024"})
  assert.equal(policy.mode(discord, rehearsal), undefined)
  hidden.permission_overwrites.pop()
  for (const type of [2, 10, 11, 12, 13, 15]) {
    channel.type = type
    assert.equal(policy.mode(discord, id), undefined)
  }
  channel.type = 5
  assert.equal(policy.mode(discord, id), "read_only")
  channel.type = 0
  guild.rules_channel_id = id
  assert.equal(policy.mode(discord, id), "read_only")
  delete guild.rules_channel_id
  channel.permission_overwrites = [{id: guild_id, deny: "1024", allow: "0"}]
  assert.equal(policy.mode(discord, id), undefined)
  channel.permission_overwrites = []
  channel.guild_id = other
  assert.equal(policy.mode(discord, id), undefined)
  channel.guild_id = guild_id

  deps["web-utils"] = app("./src/web/web-utils")
  deps["matrix/api"] = api
  app("./src/m2d/event-dispatcher")
  deps["d2m/actions/create-space"] = app("./src/d2m/actions/create-space")
  const rooms = app("./src/d2m/actions/create-room")
  deps.guild = app("./src/web/routes/guild")
  app("./src/web/routes/link")
  app("./src/web/routes/oauth")
  app("./src/web/routes/log-in-with-matrix")
  assert.equal(routes["/api/invite"], undefined)
  assert.equal(routes["/qr"], undefined)
  const auth = new URL((await visit("/oauth?action=add-self-service")).getHeader("Location"))
  assert.equal(auth.searchParams.get("guild_id"), guild_id)
  assert.equal(auth.searchParams.get("disable_guild_select"), "true")
  assert.equal(auth.searchParams.get("permissions"), "0")
  session.data.state = "test"
  const response = await visit("/oauth?state=test&code=test&guild_id=" + guild_id)
  assert.equal(response.statusCode, 302)
  assert.deepEqual(session.data.managedGuilds, [guild_id])
  assert.equal(db.prepare("SELECT autocreate FROM guild_active").pluck().get(), 0)
  await assert.rejects(deps["d2m/actions/create-space"].ensureSpace(guild))
  await assert.rejects(rooms.createRoom(channel, guild), /Manual linking required/)
  await assert.rejects(rooms.ensureRoom(id))
  const linkSpace = () => visit("/api/link-space", {guild_id, space_id: space})
  const linkRoom = () => visit("/api/link", {guild_id, discord: id, matrix: room})
  await assert.rejects(linkSpace, {statusCode: 403})
  const login = mxid => visit("/api/log-in-with-matrix", {mxid})
  await assert.rejects(login("@other:test.heartlandta.org"), {statusCode: 403})
  await login(owner)
  assert.equal(loginURL.pathname, "/log-in-with-matrix")
  await visit(loginURL.pathname + loginURL.search)
  assert.equal(session.data.mxid, owner)
  dmMembers.push("@other:test.heartlandta.org")
  await assert.rejects(login(owner), {statusCode: 403})
  dmMembers.pop()
  session.data.managedGuilds = []
  await assert.rejects(linkSpace, {statusCode: 403})
  session.data.managedGuilds = [guild_id]
  await assert.rejects(linkSpace, {statusCode: 403})
  const invite = room_id => listeners["type:m.room.member"]({
    room_id, sender: owner, type: "m.room.member", state_key: bot, content: {membership: "invite"}
  })
  await invite(unrelated)
  await invite(categories[0])
  assert.deepEqual(joined, [])
  await assert.rejects(visit("/api/link-space", {guild_id, space_id: unrelated}), {statusCode: 403})
  await invite(space)
  await linkSpace()
  assert.equal(state[space]["m.room.join_rules"].join_rule, "invite")
  await assert.rejects(linkRoom, {statusCode: 403})
  await invite(room)
  await assert.rejects(visit("/api/link", {guild_id, discord: other, matrix: room}), {statusCode: 403})
  await linkRoom()
  assert.deepEqual(joined, [space, space, room, room])
  assert.equal(state[room]["m.room.power_levels"].users[owner], undefined)
  assert.equal(await rooms.syncRoom(id), room)
  assert.equal(state[room]["m.room.name"].name, "Local name")
  assert.equal(state[room]["m.room.topic"].topic, "Local topic")
  assert.deepEqual(state[room]["m.room.join_rules"], {join_rule: "restricted", allow: [{type: "m.room_membership", room_id: space}]})
  assert.equal(state[room]["m.room.history_visibility"].history_visibility, "joined")
  const msg = {room_id: room, type: "m.room.message", sender: owner, content: {}}
  const outgoing = () => policy.matrix(msg, bot, context)
  const incoming = () => policy.relay(context, id, false)
  assert.ok(await outgoing() && await incoming())
  for (const event_id of ["$here", "$other", "$missing", "invalid"]) {
    const related = [
      {type: "m.reaction", content: {"m.relates_to": {rel_type: "m.annotation", key: "✅", event_id}}},
      {type: "m.room.redaction", redacts: event_id},
      {type: "m.room.redaction", content: {redacts: event_id}},
      {content: {"m.relates_to": {rel_type: "m.replace", event_id}}},
      {content: {"m.relates_to": {"m.in_reply_to": {event_id}}}},
      {content: {"m.new_content": {"m.relates_to": {"m.in_reply_to": {event_id}}}}}
    ]
    for (const change of related) {
      assert.equal(await policy.matrix({...msg, ...change}, bot, context), event_id === "$here")
    }
  }
  assert.equal(await empty.relay(context, id, false), false)
  const updateSpace = db.prepare("UPDATE guild_space SET space_id = ?")
  updateSpace.run(unrelated)
  assert.equal(await incoming(), false)
  assert.equal(await outgoing(), false)
  await assert.rejects(deps["d2m/actions/create-space"].ensureSpace(guild))
  updateSpace.run(space)
  const updateRoom = db.prepare("UPDATE channel_room SET room_id = ?")
  updateRoom.run("!topicA1")
  assert.equal(await incoming(), false)
  assert.equal(await policy.matrix({...msg, room_id: "!topicA1"}, bot, context), false)
  await assert.rejects(rooms.ensureRoom(id))
  updateRoom.run(room)
  state[room]["m.room.guest_access"].guest_access = "can_join"
  assert.equal(await incoming(), false)
  assert.equal(await outgoing(), false)
  state[room]["m.room.guest_access"].guest_access = "forbidden"
  assert.equal(await policy.matrix({...msg, type: "m.space.child"}, bot, context), false)
  const invitation = {...msg, type: "m.room.member", state_key: bot, content: {membership: "invite"}}
  assert.ok(await policy.matrix(invitation, bot, context))
  assert.ok(await policy.matrix({...invitation, room_id: space}, bot, context))
  for (const room_id of [unrelated, dm, ...categories]) assert.equal(await policy.matrix({...invitation, room_id}, bot, context), false)
  assert.equal(await policy.matrix({...invitation, sender: bot}, bot, context), false)

  db.prepare("INSERT INTO webhook (channel_id, webhook_id, webhook_token) VALUES (?, ?, 'test')").run(id, other)
  const webhook = app("./src/m2d/actions/channel-webhook")
  const data = {allowed_mentions: {parse: ["everyone"]}}
  discord.snow = {webhook: {executeWebhook: async (_, __, body) => body, editWebhookMessage: async (_, __, ___, body) => body}}
  assert.deepEqual((await webhook.sendMessageWithWebhook(id, data)).allowed_mentions.parse, [])
  assert.deepEqual((await webhook.editMessageWithWebhook(id, "1", data)).allowed_mentions.parse, [])
  await assert.rejects(webhook.sendMessageWithWebhook(id, data, "thread"))
  channel.permission_overwrites = [{id: guild_id, deny: "2048", allow: "0"}]
  assert.equal(await outgoing(), false)
  assert.equal(await incoming(), false) // pause until the room is made read-only too
  await policy.protect(api, room, space, "read_only", true)
  assert.equal(state[room]["m.room.power_levels"].events["m.room.message"], 50)
  assert.equal(state[room]["m.room.power_levels"].events["m.reaction"], 0)
  assert.ok(await incoming())
  await assert.rejects(webhook.sendMessageWithWebhook(id, data))
  state[space]["m.room.history_visibility"].history_visibility = "world_readable"
  assert.equal(await incoming(), false)
  await policy.protect(api, space, null, null, true)
  const members = [owner, bot]
  const getState = api.getAllState
  api.getAllState = async target => (await getState(target)).concat(members.map(state_key => ({
    type: "m.room.member", state_key, content: {membership: "join"}
  })))
  state[privateRoom] = structuredClone(state[room])
  db.prepare("INSERT INTO channel_room (channel_id, room_id, name, guild_id) VALUES (?, ?, 'test', ?)").run(rehearsal, privateRoom, guild_id)
  const sendTest = () => policy.matrix({...msg, room_id: privateRoom}, bot, context)
  assert.equal(await sendTest(), false)
  await policy.protect(api, privateRoom, space, "private_test", true)
  assert.equal(state[privateRoom]["m.room.join_rules"].join_rule, "invite")
  assert.ok(await sendTest())
  members.push("@unexpected:test.heartlandta.org")
  await assert.rejects(sendTest, /must be private/)
  members.pop()
  hidden.permission_overwrites = []
  assert.equal(await sendTest(), false)
  db.close()
  console.log("OOYE manual linking and privacy checks passed")
})()
