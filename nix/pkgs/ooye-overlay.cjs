"use strict"

// Build-time edits for OOYE 3.8.3 only. Check every anchor so changes in the
// upstream dispatchers, routes or templates fail the package build.
const fs = require("node:fs")
function patch(file, edit) {
  const name = "src/" + file
  let source = fs.readFileSync(name, "utf8").replaceAll("\r\n", "\n")
  const replace = (before, after, count = 1) => {
    const pieces = source.split(before)
    if (pieces.length !== count + 1) throw Error(file + ": unexpected occurrences of " + before)
    source = pieces.join(after)
  }
  const until = (start, end, text = "") => {
    const i = source.indexOf(start)
    const j = end ? source.indexOf(end, i + start.length) : source.length
    if (i < 0 || j < 0 || source.lastIndexOf(start) !== i) throw Error(file + ": missing region " + start)
    source = source.slice(0, i) + text + source.slice(j)
  }
  edit(replace, until)
  if (/\bpolicy\.[a-z]+\(/.test(source) || source.includes(".filter(policy.guild)")) {
    const path = "../".repeat(file.split("/").length - 1) + "lucidity.cjs"
    source = 'const policy = require("' + path + '")\n' + source
  }
  if (file.endsWith(".js")) new Function(source) // syntax check without running the bridge
  fs.writeFileSync(name, source)
}

// Keep the OAuth handshake and Matrix login. Only a Discord Manage Server
// session combined with the local owner's Matrix login may change links.
patch("web/routes/oauth.js", r => {
  // Do not request server-wide message management or webhook privileges.
  // The operator grants only the permissions needed in each channel.
  r("permissions=${permissions}", '${scope.includes("bot") ? policy.installQuery() : "permissions=0"}')
  r("selfService: false", "selfService: true")
  r("guilds.filter(g => BigInt(g.permissions)", "guilds.filter(g => policy.guild(g.id) && BigInt(g.permissions)")
  r("const autocreateInteger = +!session.data.selfService", "const autocreateInteger = 0")
})
patch("web/web-utils.js", (_, cut) => {
  cut("const managed = new Set(session.data.managedGuilds", "\n}", "return new Set((session.data.managedGuilds || []).filter(policy.guild))")
})
patch("web/routes/log-in-with-matrix.js", (r, cut) => {
  const form = "const {mxid, next} = await readValidatedBody(event, schema.form.parse)"
  r(form, form + '\n\tif (!policy.owner(mxid)) throw createError({status: 403, message: "Owner login required"})')
  r("new LRUCache({max: 200})", "new LRUCache({max: 200, ttl: 600000})")
  cut("console.log(", "const paramsObject", 'if (!await policy.loginRoom(api, roomID)) throw createError({status: 403, message: "Private owner chat required"})\n\t')
  r("await api.sendEvent(roomID,", "try { await api.sendEvent(roomID,")
  r("validToken.set(token, mxid)", '} catch { throw createError({status: 502, message: "Login delivery failed"}) }\n\tvalidToken.set(token, mxid)')
})
patch("matrix/api.js", (r, cut) => {
  const join = "async function joinRoom(roomIDOrAlias, mxid, via) {"
  r(join, join + '\n\tif (!policy.target(roomIDOrAlias)) throw Error("Room outside pairing policy")')
  const invite = "async function inviteToRoom(roomID, mxidToInvite, mxid) {"
  r(invite, invite + '\n\tif (!policy.target(roomID) || policy.space(roomID) || !mxUtils.eventSenderIsFromDiscord(mxidToInvite)) throw Error("Unexpected relay invitation")')
  r("function getHierarchy(roomID, pagination) {", "function getHierarchy(roomID, pagination) {\n\tpagination.max_depth ??= 2")
  cut("async function usePrivateChat(mxid) {", "// No existing DM", [
    "async function usePrivateChat(mxid) {",
    'if (!policy.owner(mxid)) throw Error("Owner only")',
    'let roomID = select("direct", "room_id", {mxid}).pluck().get()',
    "if (roomID) return roomID",
    ""
  ].join("\n\t"))
  r('preset: "trusted_private_chat"', [
    'preset: "private_chat", initial_state: [',
    '{type: "m.room.guest_access", state_key: "", content: {guest_access: "forbidden"}},',
    '{type: "m.room.history_visibility", state_key: "", content: {history_visibility: "invited"}}',
    "]"
  ].join("\n\t\t"))
  r(/console\.log\(.\[api\] [^\n]+/, "", 6)
})
patch("web/server.js", r => {
  r('sync.require("./routes/guild-settings")', "")
  r('sync.require("./routes/info")', "") // /api/message returns raw private events
})
patch("web/routes/guild.js", (r, cut) => {
  r("c => c && [0, 5].includes(c.type)", "c => c && !!policy.mode(discord, c.id)")
  r("if (!row.space_id && row.autocreate === 0)", "if (!policy.owner(session.data.mxid) || !policy.space(row.space_id))")
  r("return spaces.filter(s => seen.delete(s.room_id))", "return spaces.filter(s => policy.space(s.room_id) && policy.owner(s.mxid) && seen.delete(s.room_id))")
  r("linkedChannels.map(c => ({", "linkedChannels.filter(c => policy.pair(c.channel_id, c.room_id)).map(c => ({")
  r("let unlinkedRooms = [...rooms]", [
    'const invites = db.prepare("SELECT mxid FROM invite WHERE room_id = ?").pluck()',
    "let unlinkedRooms = rooms.filter(r => unlinkedChannels.some(c => policy.pair(c.id, r.room_id)) && policy.owner(invites.get(r.room_id)))"
  ].join("\n\t"))
  cut('as.router.get("/qr"', "module.exports._getPosition") // also removes POST /api/invite
})
patch("web/routes/link.js", (r, cut) => {
  const guard = "const managed = await webUtils.getManagedGuilds(event)"
  r(guard, guard + '\n\tif (!policy.owner((await webUtils.useSession(event)).data.mxid)) throw createError({status: 403, message: "Owner login required"})', 4)
  r("if (!inviteRow)", "if (!policy.space(spaceID) || !inviteRow || inviteRow.mxid !== session.data.mxid)")
  r("// Insert database entry\n", "await policy.protect(api, spaceID, null, null, true)\n")
  r("// Check channel is part of the guild", [
    "const direction = policy.mode(discord, parsedBody.discord)",
    'const invite = db.prepare("SELECT 1 FROM invite WHERE room_id = ? AND mxid = ?").get(parsedBody.matrix, (await webUtils.useSession(event)).data.mxid)',
    'if (!direction || !invite || !policy.pair(channel.id, parsedBody.matrix, spaceID)) throw createError({status: 403, message: "Approved pairing and personal room invite required"})'
  ].join("\n\t"))
  r("of room.children_state)", "of room.children_state || [])")
  r("// Insert database entry, but keep", [
    'if (!await policy.protect(api, spaceID)) throw createError({status: 403, message: "Verify space permissions"})',
    "await policy.protect(api, parsedBody.matrix, spaceID, direction, true)",
    "// Insert database entry, but keep"
  ].join("\n\t"))
  cut("// Sync room data and space child", 'setResponseHeader(event, "HX-Refresh"')
  r('select("channel_room", "channel_id", {channel_id: channel_id})', 'select("channel_room", "room_id", {channel_id, guild_id})')
  r("if (!row) throw", "if (!row || !policy.pair(channel_id, row.room_id)) throw")
  r("if (spaceID) {", 'if (spaceID && !policy.space(spaceID)) throw createError({status: 403})\n\tif (spaceID) {')
})
patch("web/pug/home.pug", (_, cut) => {
  const card = "      .s-card.bs-md.d-flex.fd-column\n        h2 "
  cut(card + "Easy mode", card + "Self-service")
})
patch("web/pug/guild-not-linked.pug", (_, cut) => cut("  h3.mt48.fs-category Other choices", ""))
patch("web/pug/guild.pug", (_, cut) => {
  cut('  .d-flex.g16(class="sm:fw-wrap")', "  if space_id\n    h2.mt48.fs-headline1 Channel setup")
  cut("  if space_id && linkedChannelsWithDetails.length", "  if space_id\n    h3.mt32.fs-category Manually link channels")
  cut("  if space_id\n    details.mt48", "")
})

// Resolve existing links only. Never derive room state from a Discord rename,
// permission change, thread, server update, Matrix upgrade or child event.
patch("d2m/actions/create-room.js", (_, cut) => {
  cut("async function createRoom(channel, guild, spaceID, kstate, privacyLevel) {", "\n}", 'async function createRoom() { throw Error("Manual linking required")')
  cut("function existsOrAutocreatable(channel, guildID) {", "\n}", [
    "function existsOrAutocreatable(channel, guildID) {",
    "if (!policy.guild(guildID) || !policy.mode(discord, channel.id)) return 0",
    'const row = select("channel_room", ["room_id", "thread_parent"], {channel_id: channel.id, guild_id: guildID}).get()',
    "return row && policy.pair(channel.id, row.room_id) && row.thread_parent === null ? row : 0"
  ].join("\n\t"))
  cut("const existing = assertExistsOrAutocreatable(channel, guild.id)", "\n}", "return assertExistsOrAutocreatable(channel, guild.id).room_id")
  cut('if (botInRoom && "topic" in channel)', "// delete webhook on discord")
  cut("// send a notification in the room", "// if it is an easy mode room")
})
patch("d2m/actions/create-space.js", (_, cut) => {
  cut("async function createSpace(guild, kstate) {", "\n}", 'async function createSpace() { throw Error("Manual linking required")')
  cut("async function _syncSpace(guild, shouldActuallySync) {", "\n}", [
    "async function _syncSpace(guild) {",
    'const id = policy.guild(guild.id) && select("guild_space", "space_id", {guild_id: guild.id}).pluck().get()',
    'if (!policy.space(id)) throw Error("Manual linking required")',
    "return id"
  ].join("\n\t"))
  cut("async function syncSpaceFully(guildID) {", "\n}", "async function syncSpaceFully(guildID) { return _syncSpace({id: guildID})")
})

// Keep gateway cache updates and the homeserver ping. Suppress history
// recovery, interactive commands, automatic invitations and payload dumps.
patch("d2m/discord-packets.js", (r, cut) => {
  r("interactions.registerInteractions()", "")
  cut("await eventDispatcher.checkMissedExpressions(message.d)", "} catch (e)")
  r('if (listen === "full" && message.t) {', [
    'if (listen === "full" && message.t?.startsWith("MESSAGE_") && policy.guild(message.d.guild_id)) {',
    'if (!policy.mode(client, message.d.channel_id)) return',
    'if (message.t === "MESSAGE_CREATE" && ![0, 19].includes(message.d.type)) return'
  ].join("\n\t\t"))
  r("assert(message.t) // checked above\n\n\ttry {", [
    "try {",
    'if (!message.t?.startsWith("MESSAGE_") || !policy.guild(message.d.guild_id)) return',
    'const api = sync.require("../matrix/api")',
    "if (!await policy.relay({db: passthrough.db, discord: client, api}, message.d.channel_id, false)) return",
    "if (!policy.packet(passthrough.db, message)) return"
  ].join("\n\t\t"))
  r("await eventDispatcher.onError(client, e, message)", 'console.warn("OOYE Discord event blocked")')
})
patch("m2d/event-dispatcher.js", (r, cut) => {
  r("return await fn(event, ...args)", [
    "if (!event.sender || utils.eventSenderIsFromDiscord(event.sender)) return",
    "if (await policy.matrix(event, utils.bot, {db, discord, api})) return await fn(event, ...args)"
  ].join("\n\t\t\t"))
  r('await sendError(event.room_id, "Matrix", type, e, event)', 'console.warn("OOYE Matrix event blocked")')
  r("await matrixCommandHandler.execute(event)", "")
  // An individual reaction or typing event must not rename the bot server-wide.
  r("await nickname.setNicknameFromRoomID(event.room_id)", "")
  r("await nickname.setNicknameFromGuildID(row.guild_id)", "")
  cut("const upgraded = await roomUpgrade.onBotMembership", "\n\t}")
  cut("console.error(e)\n\t\t\treturn await api.leaveRoomWithReason", "\n\t\t}", 'throw Error("Cannot verify room invitation")')
})
patch("d2m/actions/register-user.js", r => {
  // Keep inbound announcements working in rooms with moderator-only posting.
  r("const powerLevel = memberToPowerLevel(user, member, guild, channel)",
    'const powerLevel = ["read_only", "announcement"].includes(policy.mode(discord, channel.id)) ? 50 : 0')
})
patch("m2d/actions/channel-webhook.js", r => {
  const call = "const result = await withWebhook(channelID, async webhook => {"
  r(call, [
    'if (threadID || !policy.writable(discord, channelID)) throw Error("Discord writes disabled")',
    call
  ].join("\n\t"), 3)
  const send = "async webhook => {\n\t\treturn discord.snow.webhook."
  for (const method of ["executeWebhook", "editWebhookMessage"]) {
    r(send + method, 'async webhook => {\n\t\tdata = {...data, allowed_mentions: {parse: [], replied_user: false}}\n\t\treturn discord.snow.webhook.' + method)
  }
})
patch("d2m/converters/message-to-event.js", (r, cut) => {
  r('if (message.mention_everyone) return "@room"', "", 2)
  // Use native replies only. Discard cached text, webhook-emulated quotes,
  // snapshot forwards and timestamp guesses, including during edit conversion.
  cut("let repliedToEventRow = null", "/** @type {Map<string, Promise<string>>}", [
    "const ref = message.message_reference",
    "const repliedToEventRow = message.type === DiscordTypes.MessageType.Reply && ref?.channel_id === message.channel_id",
    "  ? localMessage(ref.message_id) : null",
    "delete message.referenced_message",
    "function localMessage(id) {",
    "  const row = policy.mapped(db, id)",
    "  return row?.channel_id === message.channel_id ? row : null",
    "}", ""
  ].join("\n\t"))
  cut("/**\n\t * @param {string} messageID", "async function transformContentMessageLinks")
  cut("const row = await getHistoricalEventRow(messageID, channelID)", "const via = await getViaServersMemo(row.room_id)", [
    "const row = channelID === message.channel_id && localMessage(messageID)",
    'if (!row) return "[unavailable message]"', ""
  ].join("\n\t\t\t\t"))
  cut("// Fallback body/formatted_body for replies", "if (isInteraction && !isThinkingInteraction")
  r("repliedToEventRow && !repliedToEventInDifferentRoom", "repliedToEventRow")
  cut("// Forwarded content appears first", "if (isInteraction && isThinkingInteraction")
  cut("// Then scheduled events", "// Then attachments")
  // A pasted CDN URL has no verifiable message mapping. Do not grant it
  // durable proxy access. Actual attachments still use attachmentToEvent.
  cut("function transformAttachmentLinks(content) {", "\n\t}", [
    "function transformAttachmentLinks(content) {",
    'return content.replace(/https:\\/\\/(?:cdn|media)\\.discordapp\\.(?:com|net)\\/attachments\\/[^\\s<>]+/g, "[unavailable attachment]")'
  ].join("\n\t\t"))
  cut("// Mentions scenario 3: scan", "for (const maybeChildNodesArray", "}\n\t\t\t\t")
  r('node.row = select("channel_room"', 'node.row = node.id === message.channel_id && select("channel_room"')
  cut("if (!node.row) { // fallback for when this channel is not bridged", "else if (useHTML)", 'if (!node.row) return "#other-channel"\n\t\t\t')
})
patch("m2d/converters/event-to-message.js", (r, cut) => {
  // Use the current member from the validated room, keeping only the
  // room-scoped name cache for replies. No private bridge URLs in webhooks.
  cut('/** @type {import("../../web/routes/letter-avatar")}', '/** @type {import("../../d2m/actions/retrigger")}')
  cut("/**\n * @param {string} roomID\n * @param {string} mxid\n * @returns {Promise<{displayname?", "/**\n * Splits a display name")
  cut("// Try to extract an accurate display name", "const perMessageProfile =", [
    "const member = policy.member(event)",
    "if (member.displayname) displayName = member.displayname",
    'if ("displayname" in member) db.prepare("INSERT INTO member_cache (room_id, mxid, displayname) VALUES (?, ?, ?) " +',
    '  "ON CONFLICT DO UPDATE SET displayname = excluded.displayname, missing_profile = NULL WHERE displayname IS NOT excluded.displayname")',
    '  .run(event.room_id, event.sender, member.displayname)', ""
  ].join("\n\t"))
  cut('if (perMessageProfile && "avatar_url" in perMessageProfile)', "// If the display name is too long")
  cut("// Avatar post-processing.", "let content = event.content")
  r("let avatarURL = undefined", "")
  r(/\n\t+avatar_url: avatarURL,?/, "", 3)
  // Do not resolve aliases or guess Discord IDs from old Matrix events.
  r("handleRoomOrMessageLinks(input, di)", "handleRoomOrMessageLinks(input, channel)", 2)
  r("handleRoomOrMessageLinks(content, di)", "handleRoomOrMessageLinks(content, channel)")
  cut("// Resolve room alias to room ID", "input = input.slice(0, match.index + offset)", [
    "roomID = decodeURIComponent(roomID)",
    "const row = eventID && policy.mapped(db, decodeURIComponent(eventID))",
    "if (!policy.pair(channel.id, roomID) || (eventID && row?.channel_id !== channel.id)) {",
    "  result = resultType === 'html' ? '\"#\">' : '[unavailable link]' + endMarker",
    "} else if (eventID) {",
    "  result = MAKE_RESULT.MESSAGE_LINK[resultType](channel.guild_id, channel.id, row.message_id)",
    "} else result = MAKE_RESULT.ROOM_LINK[resultType](channel.id)", ""
  ].join("\n\t\t"))
  cut("async function checkWrittenMentions(", "\n}", "async function checkWrittenMentions() { return null")
  // A concurrent deletion must not turn an edit into a fresh message.
  r("if (!await retrigger.waitForEvent(originalEventId)) return", 'if (!await retrigger.waitForEvent(originalEventId)) throw Error("Missing edit target")')
  r("if (!messageIDsToEdit.length) return", 'if (!messageIDsToEdit.length) throw Error("Missing edit target")')
  // Edits inherit the original reply, even when m.new_content omits it.
  // Re-check at point of use. Never quote a client-provided fallback.
  cut("let repliedToEvent\n", "// If the event has been edited", [
    "const target = policy.mapped(db, repliedToEventId)",
    'if (target?.channel_id !== channel.id || target.room_id !== event.room_id) throw Error("Unmapped reply")',
    "let repliedToEvent = await di.api.getEvent(event.room_id, repliedToEventId)",
    'if (repliedToEvent.room_id !== event.room_id || repliedToEvent.event_id !== repliedToEventId) throw Error("Wrong reply target")',
    'if (shouldProcessTextEvent) event.content.body = event.content.body.replace(/^(?:> [^\\n]*\\n)+\\n/, "")', ""
  ].join("\n\t\t\t"))
  cut("replyLine = await getL1L2ReplyLine()", "const sender = repliedToEvent.sender", [
    'replyLine = "https://discord.com/channels/" + guild.id + "/" + channel.id + "/" + target.message_id + " "', ""
  ].join("\n\t\t\t"))
  r('select("member_cache", "displayname", {mxid: sender})', 'select("member_cache", "displayname", {mxid: sender, room_id: event.room_id})')
})
patch("m2d/actions/send-event.js", r => {
  // Only new webhook messages get overrides. A message may opt out of its
  // member picture but can never publish a different MXC as an avatar.
  r("for (const message of messagesToSend) {", [
    "if (messagesToSend.length && policy.pair(channelID, event.room_id) && policy.writable(discord, channelID) &&",
    '    event.content["com.beeper.per_message_profile"]?.avatar_url !== "") {',
    "  const url = await passthrough.avatars.url(event.room_id, event.sender, policy.member(event).avatar_url)",
    "  if (url) for (const message of messagesToSend) message.avatar_url = url",
    "}",
    "for (const message of messagesToSend) {"
  ].join("\n\t"))
})
