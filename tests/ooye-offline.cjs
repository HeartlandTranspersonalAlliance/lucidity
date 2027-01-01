"use strict";

// Test VM only. The Nix wrapper invokes the packaged OOYE start.js from a
// writable state directory, with this file preloaded via NODE_OPTIONS.
const { createRequire } = require("node:module");
const { Socket } = require("node:net");
const { join } = require("node:path");
const fromOOYE = createRequire(join(process.env.OOYE_ROOT, "start.js"));

// All approved identity requests are simulated below. Reject real sockets,
// including any attempted connection before Discord is ready.
Socket.prototype.connect = function () {
  throw new Error("Unexpected outbound connection in the offline OOYE test");
};

const { reg } = fromOOYE("./src/matrix/read-registration");
if (reg?.ooye?.discord_token !== "MTIzNDU2Nzg5MDEyMzQ1Njc4.test.offline" ||
    reg.ooye.server_name !== "test.heartlandta.org" ||
    reg.ooye.server_origin !== "http://127.0.0.1:8008") {
  throw new Error("OOYE offline mode requires the synthetic VM registration");
}

const id = fromOOYE("./addbot").id;
const user = { id, bot: true, username: "OOYE Test", discriminator: "0000" };
const mxid = "@_ooye_bot:test.heartlandta.org";
const { UserMethods } = fromOOYE("snowtransfer");
UserMethods.prototype.getSelf = async () => user;
let verified = false;
globalThis.fetch = async (url, options) => {
  const base = "http://127.0.0.1:8008/_matrix/client/v3/";
  if (options?.headers?.Authorization === "Bearer " + reg.as_token) {
    if (url === base + "register" && options.method === "POST") {
      const body = JSON.parse(options.body);
      if (body.username === "_ooye_bot" && body.type === "m.login.application_service" &&
          body.inhibit_login === true) return Response.json({ user_id: mxid });
    }
    if (url === base + "account/whoami" && options.method === "GET") {
      verified = true;
      return Response.json({ user_id: mxid, is_guest: false });
    }
  }
  throw new Error("Unexpected fetch in the offline OOYE test");
};

const { Client } = fromOOYE("cloudstorm");
Client.prototype.connect = async function () {
  const { db } = fromOOYE("./src/passthrough");
  const row = db.prepare("SELECT user_id, sim_name, mxid FROM sim").all();
  if (!verified || row.length !== 1 || row[0].user_id !== id ||
      row[0].sim_name !== "bot" || row[0].mxid !== mxid) {
    throw new Error("The offline OOYE sender was not initialized");
  }
  // READY triggers a separate Discord REST call to register slash commands.
  this._restClient.interaction.editApplicationCommands = async () => [];

  // start.js attaches its ready listener after connect() and applyPower().
  // Wait for it explicitly so neither migrations nor startup are time-based.
  this.on("newListener", function onListener(name) {
    if (name !== "ready") return;
    this.off("newListener", onListener);
    setImmediate(() => {
      this.emit("event", {
        op: 0, t: "READY", s: 1,
        d: {
          user,
          application: { id, flags: 0 },
          guilds: [],
        },
      });
      this.emit("ready");
    });
  });
};
