"use strict";

// Run inside the Nix package check against the installed native SQLite module.
const assert = require("node:assert/strict");
const { createRequire } = require("node:module");
const app = createRequire(process.env.OOYE_ROOT + "/start.js");
const ensureSender = app("./lucidity-sender.cjs");
const Database = app("better-sqlite3");
const id = "123456789012345678";
const mxid = "@_ooye_bot:test.heartlandta.org";
const reg = {
  id: "ooye", sender_localpart: "_ooye_bot", as_token: "synthetic-only",
  ooye: {
    server_name: "test.heartlandta.org", namespace_prefix: "_ooye_",
    server_origin: "http://127.0.0.1:8008",
  },
};
const bot = { id, username: "Test Bot", bot: true };
const user = { getSelf: async () => bot };
const discord = { snow: { user } };
const db = new Database(":memory:");
db.exec("CREATE TABLE sim (user_id TEXT PRIMARY KEY, username TEXT, sim_name TEXT, mxid TEXT)");
const start = () => ensureSender(db, reg, discord, id);
const rows = () => db.prepare("SELECT * FROM sim").all();
const expected = [{ user_id: id, username: bot.username, sim_name: "bot", mxid }];

async function check() {
  let registration = Response.json({ user_id: mxid });
  let identity = { user_id: mxid, is_guest: false };
  const calls = [];
  globalThis.fetch = async (url, options) => {
    assert.equal(options.redirect, "error");
    assert.equal(options.headers.Authorization, "Bearer " + reg.as_token);
    const path = url.slice(reg.ooye.server_origin.length);
    assert.equal(url, "http://127.0.0.1:8008" + path);
    calls.push(path);
    if (path === "/_matrix/client/v3/register") {
      assert.equal(options.method, "POST");
      assert.deepEqual(JSON.parse(options.body), {
        username: "_ooye_bot", type: "m.login.application_service", inhibit_login: true,
      });
      return registration.clone();
    }
    assert.equal(path, "/_matrix/client/v3/account/whoami");
    assert.equal(options.method, "GET");
    return Response.json(identity);
  };

  await start();
  await start();
  assert.deepEqual(rows(), expected);
  assert.deepEqual(calls, [
    "/_matrix/client/v3/register", "/_matrix/client/v3/account/whoami",
    "/_matrix/client/v3/account/whoami",
  ]);
  identity = { user_id: "@someone:test.heartlandta.org" };
  await assert.rejects(start, /Matrix sender identity/);
  assert.deepEqual(rows(), expected);
  db.exec("DELETE FROM sim");

  // Interrupted after registration, before the local transaction.
  registration = Response.json({ errcode: "M_USER_IN_USE" }, { status: 400 });
  await assert.rejects(start, /Matrix sender identity/);
  assert.deepEqual(rows(), []);
  identity = { user_id: mxid };
  await start();
  assert.deepEqual(rows(), expected);
  db.exec("UPDATE sim SET user_id = 'other'");
  await assert.rejects(start, /stored identity/);
  assert.equal(rows()[0].user_id, "other");
  db.exec("DELETE FROM sim");

  registration = Response.json({ errcode: "M_FORBIDDEN" }, { status: 403 });
  await assert.rejects(start, /Matrix sender registration/);
  user.getSelf = async () => ({ ...bot, id: "other" });
  await assert.rejects(start, /Discord bot identity/);
  user.getSelf = async () => { throw new Error(reg.as_token); };
  await assert.rejects(start, { message: "OOYE startup failed while checking Discord bot identity" });
  assert.deepEqual(rows(), []);
}

check().finally(() => db.close());
