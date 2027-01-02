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
const guild = {id: guild_id, owner_id: "100000000000000004", features: [], roles: [{id: guild_id, permissions: "3072"}]}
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
    return {room_id: eventID === "$other" ? unrelated : roomID, event_id: eventID,
      sender: owner, type: "m.room.message", content: {msgtype: "m.text", body: "Local quote"}}
  },
  async joinRoom(target) { joined.push(target) },
  async getInviteState(target) { return {name: "Named", type: target === space ? "m.space" : null} },
  async sendEvent(target, type, content) {
    assert.equal(target, dm)
    assert.equal(type, "m.room.message")
    assert.equal(loginURL, undefined)
    loginURL = new URL(content.body.match(/https:\/\/[^\s]+/)[0])
  },
  async getStateEvent(target, type) { return type === "m.room.member" ? {displayname: "Tester"} : state[target][type] || null },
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
  const news = "100000000000000010", newsRoom = "!topicA2"
  const channels = {[id]: "chat", [other]: "read_only", [rehearsal]: "private_test", [news]: "announcement"}
  for (const incomplete of [{guild_id, channels}, {guild_id, channels, space_id: space, rooms: {[id]: room, [other]: room}}]) {
    process.env.LUCIDITY_OOYE_POLICY = JSON.stringify(incomplete)
    assert.equal(app("./src/lucidity.cjs").target(room), false)
    delete require.cache[app.resolve("./src/lucidity.cjs")]
  }
  process.env.LUCIDITY_OOYE_POLICY = JSON.stringify({guild_id, channels, space_id: space, retain_private_test: true,
    rooms: {[id]: room, [other]: "!topicA1", [rehearsal]: privateRoom, [news]: newsRoom}})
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
  const grant = {id: discord.user.id, type: 1, allow: "536972352", deny: "0"}
  channel.permission_overwrites = [grant]
  assert.equal(policy.mode(discord, id), "read_only") // generic chat never opts into announcements
  channel.permission_overwrites = []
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

  const announcement = {...channel, id: news, type: 5, name: "news"}
  discord.channels.set(news, announcement)
  for (const overrides of [
    [], [grant, grant], [{...grant, deny: "2048"}], [{...grant, type: 0}], [{...grant, id: guild.owner_id}],
    ...[1024n, 2048n, 536870912n].map(bit => [{...grant, allow: String(BigInt(grant.allow) & ~bit)}])
  ]) {
    announcement.permission_overwrites = overrides
    assert.equal(policy.mode(discord, news), "read_only")
    assert.equal(policy.writable(discord, news), false)
  }
  announcement.permission_overwrites = [grant]
  guild.rules_channel_id = news
  assert.equal(policy.mode(discord, news), "read_only")
  delete guild.rules_channel_id
  announcement.type = 0
  assert.equal(policy.writable(discord, news), false)
  announcement.type = 5
  announcement.permission_overwrites.push({id: guild_id, type: 0, deny: "1024", allow: "0"})
  assert.equal(policy.mode(discord, news), undefined)
  announcement.permission_overwrites.pop()
  assert.equal(policy.mode(discord, news), "announcement")
  assert.ok(policy.writable(discord, news))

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
  const mappedID = "100000000000000006", foreignID = "100000000000000007"
  function record(message, event, target) {
    db.prepare("INSERT INTO message_room SELECT ?, historical_room_index FROM historical_channel_room WHERE room_id = ?").run(message, target)
    db.prepare("INSERT INTO event_message (event_id, message_id, event_type, event_subtype, part, reaction_part, source) VALUES (?, ?, 'm.room.message', 'm.text', 0, 0, 0)").run(event, message)
  }
  record(mappedID, "$here", room)
  record("100000000000000008", "$other", room)
  record("100000000000000009", "$missing", room)
  db.prepare("INSERT INTO channel_room (channel_id, room_id, name, guild_id) VALUES (?, ?, 'test', ?)").run(rehearsal, privateRoom, guild_id)
  db.prepare("INSERT INTO historical_channel_room (reference_channel_id, room_id, upgraded_timestamp) VALUES (?, ?, 0)").run(rehearsal, privateRoom)
  record(foreignID, "$private", privateRoom)
  for (const event_id of ["$here", "$other", "$missing", "$private", "$old", "invalid"]) {
    const related = [
      {type: "m.reaction", content: {"m.relates_to": {rel_type: "m.annotation", key: "✅", event_id}}},
      {type: "m.room.redaction", redacts: event_id},
      {type: "m.room.redaction", content: {redacts: event_id}},
      {content: {"m.relates_to": {rel_type: "m.replace", event_id}, "m.new_content": {body: "Edit"}}},
      {content: {"m.relates_to": {"m.in_reply_to": {event_id}}}},
      {content: {"m.new_content": {"m.relates_to": {"m.in_reply_to": {event_id}}}}}
    ]
    for (const change of related) {
      assert.equal(await policy.matrix({...msg, ...change}, bot, context), event_id === "$here")
    }
  }
  const reactionHash = deps.utils.getEventIDHash("$react")
  db.prepare("INSERT INTO reaction (hashed_event_id, message_id, encoded_emoji) VALUES (?, ?, 'X')").run(reactionHash, mappedID)
  assert.ok(await policy.matrix({...msg, type: "m.room.redaction", redacts: "$react"}, bot, context))
  const packet = (t, fields) => policy.packet(db, {t, d: {guild_id, channel_id: id, ...fields}})
  assert.ok(packet("MESSAGE_CREATE", {type: 0, attachments: [{}]}))
  assert.ok(!packet("MESSAGE_CREATE", {type: 0, backfill: true}))
  assert.ok(!packet("MESSAGE_CREATE", {type: 0, message_reference: {type: 1}}))
  assert.ok(!packet("MESSAGE_CREATE", {type: 0, message_snapshots: [{message: {content: "Private"}}]}))
  assert.ok(!packet("MESSAGE_CREATE", {type: 0, flags: 2}))
  for (const target of [id, mappedID, foreignID]) {
    assert.equal(packet("MESSAGE_UPDATE", {id: target, content: "Edit"}), target === mappedID)
    assert.equal(packet("MESSAGE_REACTION_ADD", {message_id: target}), target === mappedID)
  }
  deps["matrix/file"] = {uploadDiscordFileToMxc: async () => "mxc://example.org/file"}
  deps["d2m/actions/retrigger"] = {waitForEvent: async () => true}
  const {messageToEvent} = app("./src/d2m/converters/message-to-event")
  const {eventToMessage} = app("./src/m2d/converters/event-to-message")
  const cdn = "https://cdn.discordapp.com/attachments/" + rehearsal + "/" + foreignID + "/private.txt"
  const [links] = await messageToEvent({type: 0, guild_id, channel_id: id, embeds: [],
    content: "<#" + rehearsal + "> https://discord.com/channels/" + guild_id + "/" + rehearsal + "/" + foreignID + " " + cdn}, guild, {}, {api})
  assert.equal(links.body, "#other-channel [unavailable message] [unavailable attachment]")
  const [file] = await messageToEvent({type: 0, guild_id, channel_id: id, embeds: [],
    attachments: [{content_type: "text/plain", filename: "test.txt", size: 71, url: "https://example.org/file"}]}, guild, {}, {api})
  assert.equal(file.url, "mxc://example.org/file")
  for (const message_id of [id, mappedID, foreignID]) {
    const [reply] = await messageToEvent({type: 19, channel_id: id, guild_id, content: "New only", embeds: [],
      mention_everyone: true, referenced_message: {content: "Private"},
      message_reference: {channel_id: id, message_id}}, guild, {}, {api})
    assert.equal(reply.body, "New only")
    assert.deepEqual(reply["m.mentions"], {})
    assert.equal(reply["m.relates_to"]?.["m.in_reply_to"].event_id, message_id === mappedID ? "$here" : undefined)
  }
  const toDiscord = content => eventToMessage({...msg, content}, guild, channel, {api})
  const replyTo = event_id => ({"m.in_reply_to": {event_id}})
  const text = {msgtype: "m.text", body: "New only"}
  const cross = await toDiscord({...text, body: "https://matrix.to/#/" + privateRoom + "/$private"})
  assert.doesNotMatch(cross.messagesToSend[0].content, /private|discord\.com/)
  const quote = await toDiscord({...text, body: "> Private\n\nNew only", "m.relates_to": replyTo("$here")})
  assert.match(quote.messagesToSend[0].content, /Local quote\nNew only/)
  const edit = {...text, "m.relates_to": {rel_type: "m.replace", event_id: "$here"}, "m.new_content": text}
  assert.equal((await toDiscord(edit)).messagesToEdit[0].id, mappedID)
  const read = api.getEvent
  api.getEvent = async (...args) => ({...await read(...args), content: {"m.relates_to": replyTo("$private")}})
  await assert.rejects(toDiscord(structuredClone(edit)), /Unmapped reply/)
  api.getEvent = read
  const attachment = await toDiscord({msgtype: "m.file", body: "test.txt", info: {size: 71}, url: "mxc://example.org/file"})
  assert.equal(attachment.messagesToSend[0].pendingFiles[0].name, "test.txt")
  assert.equal(await empty.relay(context, id, false), false)
  const updateSpace = db.prepare("UPDATE guild_space SET space_id = ?")
  updateSpace.run(unrelated)
  assert.equal(await incoming(), false)
  assert.equal(await outgoing(), false)
  await assert.rejects(deps["d2m/actions/create-space"].ensureSpace(guild))
  updateSpace.run(space)
  const updateRoom = db.prepare("UPDATE channel_room SET room_id = ? WHERE channel_id = ?")
  updateRoom.run("!topicA1", id)
  assert.equal(await incoming(), false)
  assert.equal(await policy.matrix({...msg, room_id: "!topicA1"}, bot, context), false)
  await assert.rejects(rooms.ensureRoom(id))
  updateRoom.run(room, id)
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

  // Link a pre-existing moderator-only room. The exception permits relay
  // without changing who can write, read history, or join the room.
  state[newsRoom] = structuredClone(state[room])
  state[newsRoom]["m.room.power_levels"].users[owner] = 50
  const before = structuredClone(state[newsRoom])
  await invite(newsRoom)
  await visit("/api/link", {guild_id, discord: news, matrix: newsRoom})
  assert.deepEqual(state[newsRoom], before)
  const current = {membership: "join", displayname: "Current name", avatar_url: "mxc://example.org/current"}
  const readState = api.getAllState
  api.getAllState = async target => (await readState(target)).concat([
    {type: "m.room.member", state_key: "@another:example.org", content: {...current, avatar_url: "mxc://example.org/other"}},
    {type: "m.room.member", state_key: owner, content: target === newsRoom ? {...current} : {...current, avatar_url: "mxc://example.org/elsewhere"}}
  ])
  db.prepare("INSERT OR REPLACE INTO member_cache (room_id, mxid, displayname, avatar_url) VALUES (?, ?, 'Old name', 'mxc://example.org/stale')").run(newsRoom, owner)
  const picture = "https://apps.example.org/avatars/" + "a".repeat(64)
  const requests = []
  pass.avatars = {url: async (...args) => { requests.push(args); return args[2] ? picture : undefined }}
  const post = {...msg, room_id: newsRoom, event_id: "$news", content: text}
  assert.ok(await policy.matrix(post, bot, context))
  deps["channel-webhook"] = webhook
  deps["converters/event-to-message"] = {eventToMessage}
  db.prepare("INSERT INTO webhook (channel_id, webhook_id, webhook_token) VALUES (?, ?, 'test')").run(news, news)
  discord.snow.webhook.executeWebhook = async (_, __, body) => ({...body, id: "100000000000000011", embeds: []})
  const [delivered] = await app("./src/m2d/actions/send-event").sendEvent(post)
  assert.equal(delivered.content, text.body)
  assert.equal(delivered.username, current.displayname)
  assert.equal(delivered.avatar_url, picture)
  assert.deepEqual(requests, [[newsRoom, owner, current.avatar_url]])
  assert.deepEqual(policy.member({...post}), {})
  for (const avatar_url of ["", "mxc://example.org/untrusted"]) {
    const alternate = {...text, "com.beeper.per_message_profile": {avatar_url}}
    for (const content of [alternate, {...edit, "m.relates_to": {rel_type: "m.replace", event_id: "$news"}, "m.new_content": alternate}]) {
      const event = {...post, content}
      assert.ok(await policy.matrix(event, bot, context))
      assert.equal(policy.member(event).avatar_url, null)
    }
  }
  current.avatar_url = "mxc://example.org/changed"
  assert.ok(await policy.matrix(post, bot, context))
  assert.equal(policy.member(post).avatar_url, current.avatar_url)
  delete current.avatar_url
  assert.ok(await policy.matrix(post, bot, context))
  assert.equal(policy.member(post).avatar_url, null)
  current.membership = "leave"
  assert.ok(await policy.matrix(post, bot, context))
  assert.deepEqual(policy.member(post), {})
  api.getAllState = readState
  assert.deepEqual(delivered.allowed_mentions, {parse: [], replied_user: false})
  assert.equal(policy.mapped(db, post.event_id).message_id, delivered.id)

  discord.application = discord.user
  const discordPost = {guild_id, channel_id: news, id: "100000000000000012", type: 0,
    author: discord.user, content: "Local announcement", embeds: []}
  assert.ok(await policy.relay(context, news, false))
  assert.ok(policy.packet(db, {t: "MESSAGE_CREATE", d: discordPost}))
  deps["actions/create-room"] = rooms
  deps["converters/message-to-event"] = {messageToEvent}
  deps["matrix/api"] = {...api, async sendEvent(target, type, content) {
    assert.equal(target, newsRoom)
    assert.equal(type, "m.room.message")
    assert.equal(content.body, discordPost.content)
    return "$fromDiscord"
  }}
  await app("./src/d2m/actions/send-message").sendMessage(discordPost, announcement, guild)
  deps["matrix/api"] = api
  assert.equal(policy.mapped(db, discordPost.id).event_id, "$fromDiscord")
  const editNews = event_id => ({...post, content: {...edit, "m.relates_to": {rel_type: "m.replace", event_id}}})
  assert.ok(await policy.matrix(editNews(post.event_id), bot, context))
  assert.equal(await policy.matrix(editNews("$old"), bot, context), false)
  assert.ok(packet("MESSAGE_UPDATE", {channel_id: news, id: discordPost.id, content: "Edit"}))
  assert.equal(packet("MESSAGE_UPDATE", {channel_id: news, id: news, content: "Old edit"}), false)
  announcement.permission_overwrites.push({id: guild_id, type: 0, deny: "2048", allow: "0"})
  assert.equal(policy.mode(discord, news), "read_only")
  assert.equal(await policy.matrix(post, bot, context), false)
  assert.ok(await policy.relay(context, news, false))
  await assert.rejects(webhook.sendMessageWithWebhook(news, data))
  announcement.permission_overwrites = []
  assert.equal(await policy.matrix(post, bot, context), false)
  await assert.rejects(webhook.sendMessageWithWebhook(news, data))
  assert.deepEqual(state[newsRoom], before)

  state[space]["m.room.history_visibility"].history_visibility = "world_readable"
  assert.equal(await incoming(), false)
  await policy.protect(api, space, null, null, true)
  const members = [owner, bot]
  const getState = api.getAllState
  api.getAllState = async target => (await getState(target)).concat(members.map(state_key => ({
    type: "m.room.member", state_key, content: {membership: "join"}
  })))
  state[privateRoom] = structuredClone(state[room])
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
