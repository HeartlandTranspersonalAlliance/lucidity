{
  lib,
  buildNpmPackage,
  makeWrapper,
  nodejs_22,
  ooyeSrc,
}:
buildNpmPackage {
  pname = "out-of-your-element";
  version = "3.8.3";
  src = ooyeSrc;

  npmDepsHash = "sha256-zc0frNlkE+oBemnkYmzhAGSlLelpJOrD6W+oGWwOAN4=";
  nodejs = nodejs_22;
  dontNpmBuild = true;
  nativeBuildInputs = [makeWrapper];

  # v3.8.3 initializes retrigger's prepared statements before the first
  # migration. Check the sender before either event dispatcher can run.
  postPatch = ''
    cp ${./ooye-policy.cjs} src/lucidity.cjs
    cp ${./ooye-avatars.cjs} src/lucidity-avatars.cjs
    ${nodejs_22}/bin/node ${./ooye-overlay.cjs}

    substituteInPlace start.js \
      --replace-fail 'sync.require("./src/m2d/event-dispatcher")' "" \
      --replace-fail 'await migrate.migrate(db)' 'await migrate.migrate(db)
      await require("./lucidity-sender.cjs")(db, reg, discord, require("./addbot").id)
      passthrough.avatars = require("./src/lucidity-avatars.cjs").start(sync.require("./src/matrix/api"))
      sync.require("./src/m2d/event-dispatcher")'

    # Only the identity steps of upstream scripts/setup.js. Do not change
    # profiles, upload media or make any room, guild or history requests.
    cat > lucidity-sender.cjs <<'JS'
    "use strict"
    module.exports = async function ensureSender(db, reg, discord, id) {
      let stage = "registration settings"
      try {
        const sender = reg.sender_localpart
        const origin = reg.ooye.server_origin
        if (reg.id !== "ooye" || sender !== "_ooye_bot" || reg.ooye.namespace_prefix !== "_ooye_" ||
            origin !== "http://127.0.0.1:8008" || !/^\d{17,20}$/.test(id)) throw new Error()
        const mxid = "@" + sender + ":" + reg.ooye.server_name
        const name = sender.slice(reg.ooye.namespace_prefix.length)

        // Only user_id is unique in OOYE's sim schema. Never replace an
        // existing identity or adopt a sender belonging to another bot.
        stage = "stored identity"
        const matches = db.prepare("SELECT user_id, sim_name, mxid FROM sim WHERE user_id = ? OR sim_name = ? OR mxid = ?")
        function exists() {
          const rows = matches.all(id, name, mxid)
          if (!rows.length) return false
          const row = rows[0]
          if (rows.length !== 1 || row.user_id !== id || row.sim_name !== name || row.mxid !== mxid) throw new Error()
          return true
        }
        const initialized = exists()
        stage = "Discord bot identity"
        const bot = await discord.snow.user.getSelf()
        if (bot.bot !== true || bot.id !== id || typeof bot.username !== "string" || !bot.username) throw new Error()

        const request = (path, body) => fetch(origin + "/_matrix/client/v3/" + path, {
          method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(10000),
          headers: {Authorization: "Bearer " + reg.as_token, "Content-Type": "application/json"},
          body: JSON.stringify(body)
        })
        if (!initialized) {
          stage = "Matrix sender registration"
          const result = await request("register", {
            type: "m.login.application_service", username: sender, inhibit_login: true
          })
          const data = await result.json()
          // Registration can outlive a failed startup. Even M_USER_IN_USE
          // must be followed by an exact, unimpersonated identity check.
          if (result.ok ? data.user_id !== mxid : result.status !== 400 || data.errcode !== "M_USER_IN_USE") throw new Error()
        }
        stage = "Matrix sender identity"
        const result = await request("account/whoami")
        const identity = await result.json()
        if (!result.ok || identity.user_id !== mxid || identity.is_guest === true) throw new Error()
        stage = "stored identity"
        db.transaction(() => {
          if (!exists()) db.prepare("INSERT INTO sim (user_id, username, sim_name, mxid) VALUES (?, ?, ?, ?)")
            .run(id, bot.username, name, mxid)
        }).immediate()
      } catch {
        // Network and database exceptions may carry credentials and payloads.
        throw new Error("OOYE startup failed while checking " + stage)
      }
    }
    JS
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/ooye" "$out/bin"
    cp -R . "$out/lib/ooye"
    makeWrapper ${nodejs_22}/bin/node "$out/bin/ooye" \
      --set OOYE_ROOT "$out/lib/ooye" \
      --add-flags "--enable-source-maps $out/lib/ooye/start.js"
    runHook postInstall
  '';

  # Exercise the installed launcher from a separate state directory. Stop in
  # the preload before start.js can open a database or connect to Discord.
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    node --check "$out/lib/ooye/start.js"
    cat > "$TMPDIR/ooye-check.cjs" <<'JS'
    const assert = require("node:assert/strict")
    const root = process.env.OOYE_ROOT
    assert.equal(process.argv[1], root + "/start.js")
    const app = require("node:module").createRequire(root + "/package.json")
    assert.equal(app("./package.json").version, process.env.version)
    app.resolve("htmx.org/dist/htmx.js")
    app("temporal-polyfill-lite/global")
    app("sharp").block({operation: ["VipsForeignLoadNsgif", "VipsForeignLoadTiff", "VipsForeignLoadVips"]})
    const Database = app("better-sqlite3")
    const db = new Database(":memory:")
    assert.equal(db.pragma("quick_check", {simple: true}), "ok")
    db.close()
    process.exit(0)
    JS
    (cd "$TMPDIR" && NODE_OPTIONS="--require=$TMPDIR/ooye-check.cjs" "$out/bin/ooye")
    OOYE_ROOT="$out/lib/ooye" node ${../../tests/ooye-sender.cjs}
    OOYE_ROOT="$out/lib/ooye" node ${../../tests/ooye-policy.cjs}
    NODE_PATH="$out/lib/ooye/node_modules" node ${../../tests/ooye-avatars.cjs} "$out/lib/ooye/src/lucidity-avatars.cjs"
    runHook postInstallCheck
  '';

  meta = {
    description = "Matrix to Discord bridge";
    homepage = "https://gitdab.com/cadence/out-of-your-element";
    license = lib.licenses.agpl3Plus;
    mainProgram = "ooye";
    platforms = ["x86_64-linux"];
  };
}
