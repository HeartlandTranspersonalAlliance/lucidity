"use strict"

// Installed as src/lucidity.cjs. Do not depend on user-editable OOYE settings
// for authorization. A removed channel must stop working even if still linked.
const {isDeepStrictEqual} = require("node:util")
const {PermissionFlagsBits: perms, MessageFlags, MessageReferenceType} = require("discord-api-types/v10")
let config
try {
  config = JSON.parse(process.env.LUCIDITY_OOYE_POLICY || "{}") ?? {}
} catch {
  throw Error("Invalid OOYE pairing policy")
}
const snowflake = id => typeof id === "string" && /^\d{17,20}$/.test(id)
const guild = id => snowflake(id) && id === config.guild_id
function installQuery() {
  if (!guild(config.guild_id)) throw Error("Discord installation requires a configured server")
  return "permissions=0&guild_id=" + config.guild_id + "&disable_guild_select=true"
}
const owner = mxid => mxid === "@dale:" + require("./matrix/read-registration").reg.ooye.server_name
// V12 IDs have no server suffix. Accept only exact opaque IDs, never aliases.
const matrixID = id => typeof id === "string" && /^![^\s#?]+$/.test(id)
const space = id => guild(config.guild_id) && matrixID(id) && id === config.space_id
function pair(channel, room, root = config.space_id) {
  return space(root) && snowflake(channel) && matrixID(room) && room !== root &&
    ["chat", "read_only", "private_test", "announcement"].includes(config.channels?.[channel]) &&
    room === config.rooms?.[channel] && Object.values(config.rooms).filter(id => id === room).length === 1
}
const target = room => space(room) || Object.keys(config.rooms || {}).some(channel => pair(channel, room))

// Login links may only be sent to a separate, private owner DM. Check even a
// cached direct room, as membership or visibility might have changed.
async function loginRoom(api, room) {
  if (!matrixID(room) || target(room)) return false
  const events = await api.getAllState(room)
  const state = Object.fromEntries(events.filter(e => e.state_key === "").map(e => [e.type, e.content]))
  const members = events.filter(e => e.type === "m.room.member" && ["join", "invite"].includes(e.content.membership))
  return members.length === 2 && members.some(e => owner(e.state_key)) &&
    members.some(e => e.state_key === require("./matrix/utils").bot && e.content.membership === "join") &&
    state["m.room.join_rules"]?.join_rule === "invite" && state["m.room.guest_access"]?.guest_access === "forbidden" &&
    ["invited", "joined"].includes(state["m.room.history_visibility"]?.history_visibility) &&
    !state["m.room.encryption"] && !state["m.room.tombstone"] && !state["m.room.create"]?.type
}

// The one exception for rehearsal is a text channel with an explicit View
// Channel deny for @everyone. Never accept an ordinary role, even an empty one.
function privateTest(discord, g, c) {
  const bot = discord.user?.id
  if (c.type !== 0 || !snowflake(bot) || !snowflake(g.owner_id) || c.id === g.rules_channel_id) return false
  let hidden = false, botAllowed = false
  for (const entry of c.permission_overwrites) {
    if (entry.type === 0 && entry.id === g.id && (BigInt(entry.deny) & perms.ViewChannel)) hidden = true
    if (!(BigInt(entry.allow) & perms.ViewChannel)) continue
    if (entry.type === 1 && entry.id === g.owner_id) continue
    if ((entry.type === 1 && entry.id === bot) ||
        (entry.type === 0 && g.roles.some(r => r.id === entry.id && r.managed && r.tags?.bot_id === bot))) {
      botAllowed = true
    } else return false
  }
  return hidden && botAllowed
}

function mode(discord, id) {
  if (!pair(id, config.rooms?.[id])) return
  const approved = config.channels?.[id]
  const c = discord.channels.get(id)
  if (!c || c.id !== id || !guild(c.guild_id) || ![0, 5].includes(c.type)) return
  const g = discord.guilds.get(c.guild_id)
  if (g?.id !== c.guild_id || !g.roles?.some(r => r.id === g.id) || !Array.isArray(c.permission_overwrites)) return
  // Check @everyone, not the privileged bot or optional roles from the web UI.
  const bits = require("./discord/utils").getPermissions(g.id, [], g.roles, undefined, c.permission_overwrites)
  if (approved === "private_test") return !(bits & perms.ViewChannel) && privateTest(discord, g, c) ? approved : undefined
  if (!(bits & perms.ViewChannel)) return
  if (g.rules_channel_id === id || !(bits & perms.SendMessages)) return "read_only"
  // Only a specifically paired announcement channel can opt into writes.
  // Check the bot's own overwrite even when it has an existing webhook.
  if (approved === "announcement") {
    const bot = discord.user?.id
    if (c.type !== 5 || !snowflake(bot)) return "read_only"
    const grants = c.permission_overwrites.filter(o => o.type === 1 && o.id === bot)
    const required = perms.ViewChannel | perms.SendMessages | perms.ManageWebhooks
    if (grants.length !== 1 || (BigInt(grants[0].allow) & required) !== required ||
        (BigInt(grants[0].deny) & required)) return "read_only"
    return approved
  }
  if (c.type === 5) return "read_only"
  return approved
}

const writable = (discord, id) => ["chat", "private_test", "announcement"].includes(mode(discord, id))

// Coalesce concurrent validations only. Never retain an authorization result
// between events or trust an expired positive cache after permissions change.
const pending = new Map()
function readState(api, room) {
  if (!pending.has(room)) pending.set(room, api.getAllState(room).finally(() => pending.delete(room)))
  return pending.get(room)
}

// Re-read both sides before each relay. Only an explicit link operation may
// tighten state. Drift later pauses delivery until the operator corrects it.
async function protect(api, room, space, direction, apply = false, inspect) {
  const events = await readState(api, room)
  const state = Object.fromEntries(events.filter(e => e.state_key === "").map(e => [e.type, e.content]))
  const create = state["m.room.create"]
  const current = state["m.room.power_levels"]
  if (!create || !current || !state["m.room.name"]?.name?.trim() || state["m.room.encryption"] ||
      state["m.room.tombstone"] || (space ? create.type || !(Number(create.room_version) >= 9) : create.type !== "m.space")) {
    throw new Error("Expected a named, unencrypted space or restricted-capable room")
  }
  const powers = structuredClone(current)
  powers.invite = Math.max(powers.invite ?? 0, 50)
  powers.notifications = {...powers.notifications, room: Math.max(powers.notifications?.room ?? 50, 100)}
  if (direction === "read_only") {
    const {events_default = 0} = powers
    powers.events ??= {}
    powers.events["m.reaction"] ??= events_default
    powers.events_default = Math.max(powers.events_default ?? 0, 50)
    for (const type of ["m.room.message", "m.sticker", "org.matrix.msc3381.poll.start"]) {
      if (powers.events?.[type] !== undefined) powers.events[type] = Math.max(powers.events[type], 50)
    }
  }
  if (direction === "private_test") {
    const server = require("./matrix/read-registration").reg.ooye.server_name
    const allowed = id => owner(id) || (id.startsWith("@_ooye_") && id.endsWith(":" + server))
    const members = events.filter(e => e.type === "m.room.member" && ["join", "invite"].includes(e.content.membership))
    if (!members.some(e => owner(e.state_key) && e.content.membership === "join") ||
        members.some(e => !allowed(e.state_key))) throw Error("Test room must be private to the owner and bridge")
    powers.invite = Math.max(powers.invite, 100)
  }
  const wanted = {
    "m.room.power_levels": powers,
    "m.room.history_visibility": {history_visibility: "joined"},
    "m.room.guest_access": {guest_access: "forbidden"},
    "m.room.join_rules": space && direction !== "private_test"
      ? {join_rule: "restricted", allow: [{type: "m.room_membership", room_id: space}]}
      : {join_rule: "invite"}
  }
  for (const [type, content] of Object.entries(wanted)) {
    if (isDeepStrictEqual(state[type], content)) continue
    if (!apply) return false
    await api.sendState(room, type, "", content)
  }
  inspect?.(events)
  return true
}

async function relay({db, discord, api}, id, outbound, inspect) {
  const where = outbound ? "c.room_id = ?" : "c.channel_id = ?"
  const row = db.prepare("SELECT c.channel_id, c.room_id, s.space_id FROM channel_room c " +
    "JOIN guild_space s USING(guild_id) JOIN guild_active a USING(guild_id) " +
    "WHERE c.guild_id = ? AND a.autocreate = 0 AND s.privacy_level = 0 AND c.thread_parent IS NULL AND " +
    where).get(config.guild_id || "", id)
  if (!row || !pair(row.channel_id, row.room_id, row.space_id)) return false
  const direction = mode(discord, row.channel_id)
  if (!direction || (outbound && !writable(discord, row.channel_id))) return false
  return await protect(api, row.space_id) && await protect(api, row.room_id, row.space_id, direction, false, inspect)
}

// Only a message actually bridged through the current pair is a valid target.
// Never infer a target from its time, a cached channel, or room membership.
function mapped(db, target) {
  if (typeof target !== "string") return
  const key = target.startsWith("$") ? "event_id" : "message_id"
  const row = db.prepare("SELECT e.event_id, e.message_id, c.channel_id, c.room_id FROM event_message e " +
    "JOIN message_room USING(message_id) JOIN historical_channel_room h USING(historical_room_index) " +
    "JOIN channel_room c ON c.channel_id = h.reference_channel_id AND c.room_id = h.room_id " +
    "WHERE e." + key + " = ? AND c.guild_id = ? AND c.thread_parent IS NULL ORDER BY e.part LIMIT 1")
    .get(target, config.guild_id)
  if (row && pair(row.channel_id, row.room_id)) return row
}

function packet(db, {t, d}) {
  const local = id => snowflake(id) && mapped(db, id)?.channel_id === d.channel_id
  if (t === "MESSAGE_CREATE" || t === "MESSAGE_UPDATE") {
    // Crossposts and forwards can contain a complete snapshot of another channel.
    if (d.backfill || d.message_snapshots?.length || d.message_reference?.type === MessageReferenceType.Forward ||
        (d.flags & MessageFlags.IsCrosspost)) return false
    return t === "MESSAGE_CREATE" ? [0, 19].includes(d.type) : local(d.id)
  }
  if (t === "MESSAGE_DELETE_BULK") {
    d.ids = d.ids.filter(local)
    return d.ids.length > 0
  }
  if (t === "MESSAGE_DELETE") return local(d.id)
  return t.startsWith("MESSAGE_REACTION_") && local(d.message_id)
}

// Ordinary membership updates are deliberately suppressed. Carry only the
// joined sender's current room profile from this relay's own state check.
// Neither an event payload nor an old SQLite row can supply a picture.
const profiles = new WeakMap()
function member(event) {
  return profiles.get(event) || {}
}

async function matrix(event, bot, context) {
  profiles.delete(event)
  if (event.type === "m.room.member") {
    return event.state_key === bot && (["leave", "ban"].includes(event.content.membership) ||
      (event.content.membership === "invite" && owner(event.sender) && target(event.room_id)))
  }
  if (!["m.room.message", "m.sticker", "m.reaction", "m.room.redaction"].includes(event.type)) return false
  if (event.content?.["m.relates_to"]?.key === "🔁" || event.content?.["m.relates_to"]?.rel_type === "m.thread") return false
  const edit = event.content?.["m.relates_to"]
  if (edit?.rel_type === "m.replace" && (!edit.event_id || !event.content["m.new_content"])) return false
  let profile
  if (!await relay(context, event.room_id, true, events => {
    const entry = events.find(e => e.type === "m.room.member" && e.state_key === event.sender)
    if (entry?.content.membership === "join") {
      const {displayname, avatar_url} = entry.content
      profile = {
        displayname: typeof displayname === "string" ? displayname : null,
        avatar_url: typeof avatar_url === "string" ? avatar_url : null
      }
    }
  })) return false
  // A Matrix reply can carry old text in both body and formatted_body.
  // Drop unmatched relations before fetching any content or forwarding files.
  const relations = [event.content?.["m.relates_to"], event.content?.["m.new_content"]?.["m.relates_to"]]
  const targets = new Set([event.redacts, event.content?.redacts])
  for (const relation of relations) {
    targets.add(relation?.event_id)
    targets.add(relation?.["m.in_reply_to"]?.event_id)
  }
  targets.delete(undefined)
  for (const target of targets) {
    if (typeof target !== "string" || !target.startsWith("$")) return false
    let row = mapped(context.db, target)
    if (!row && event.type === "m.room.redaction") {
      // OOYE stores reaction IDs separately from message events.
      const hash = require("./matrix/utils").getEventIDHash(target)
      const id = context.db.prepare("SELECT message_id FROM reaction WHERE hashed_event_id = ?").pluck().get(hash)
      row = mapped(context.db, id)
    }
    if (row?.room_id !== event.room_id) return false
    const original = await context.api.getEvent(event.room_id, target).catch(() => null)
    if (original?.room_id !== event.room_id || original.event_id !== target) return false
  }
  if (profile && ["m.room.message", "m.sticker"].includes(event.type)) {
    // Never fetch a message-supplied avatar or reveal the room picture
    // behind a different or cleared avatar, including extra chunks of edits.
    if ([event.content, event.content?.["m.new_content"]].some(c =>
      c?.["com.beeper.per_message_profile"]?.avatar_url != null)) profile.avatar_url = null
    profiles.set(event, profile)
  }
  return true
}

module.exports = {guild, installQuery, space, pair, target, owner, loginRoom, mode, writable, protect, relay, mapped, packet, matrix, member}
