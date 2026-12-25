// Runs INSIDE the Homarr container (started by setup-dashboard.sh).
// stdin: KEY=VALUE lines, then a line "---TEMPLATE---", then board-template.json.
// Secrets arrive on stdin only and are stored encrypted, the way Homarr does it.
const fs = require("fs");
const crypto = require("crypto");
const Database = require("/app/node_modules/better-sqlite3");
const bcrypt = require("/app/node_modules/bcrypt");

const raw = fs.readFileSync(0, "utf8");
const cut = raw.indexOf("---TEMPLATE---\n");
const cfg = {};
for (const line of raw.slice(0, cut).split("\n")) {
  const i = line.indexOf("=");
  if (i > 0) cfg[line.slice(0, i)] = line.slice(i + 1);
}
const tpl = JSON.parse(raw.slice(cut + "---TEMPLATE---\n".length));
const installed = new Set((cfg.INSTALLED || "").split(",").filter(Boolean));
const has = (stack) => !stack || installed.has(stack);
const fill = (s) => s.replace(/\{([A-Z_]+)\}/g, (_, k) => {
  if (!cfg[k]) throw new Error(`Missing value for ${k}`);
  return cfg[k];
});
const wrap = (o) => JSON.stringify({ json: o });
const slug = (s) => s.toLowerCase().replace(/[^a-z0-9]+/g, "-");

const key = Buffer.from(process.env.SECRET_ENCRYPTION_KEY, "hex");
const encrypt = (text) => {
  const iv = crypto.randomBytes(16);
  const c = crypto.createCipheriv("aes-256-cbc", key, iv);
  return `${Buffer.concat([c.update(text), c.final()]).toString("hex")}.${iv.toString("hex")}`;
};

const file = "/appdata/db/db.sqlite";
const db = new Database(file, { timeout: 15000 });
db.pragma("foreign_keys = ON");
const run = (sql, ...a) => db.prepare(sql).run(...a);
const get = (sql, ...a) => db.prepare(sql).get(...a);

const BOARD = "rhs-board";
const boardByName = get("SELECT id FROM board WHERE name = ?", tpl.board.name);
const replace = cfg.REPLACE === "1";
if (boardByName && boardByName.id !== BOARD) {
  console.error(`A different board named "${tpl.board.name}" already exists. Rename it in Homarr first.`);
  process.exit(3);
}
const buildBoard = !boardByName || replace;

(async () => {
  if (boardByName && replace) {
    const copy = `/appdata/db/db-before-board-${Date.now()}.sqlite`;
    await db.backup(copy);
    console.log(`Database copied to ${copy}`);
  }

  // New install: create the admin account and skip the first-run wizard, which would import
  // every container a second time and build its own board. Never touches existing users.
  const fresh = !get('SELECT 1 FROM "user"') && get("SELECT 1 FROM onboarding WHERE step = 'start'");
  const hash = fresh && cfg.HOMARR_ADMIN_PASSWORD ? await bcrypt.hash(cfg.HOMARR_ADMIN_PASSWORD, 10) : null;

  const waiting = [];
  db.transaction(() => {
    if (hash) {
      const user = crypto.randomUUID();
      const group = crypto.randomUUID();
      run('INSERT INTO "user" (id, name, password, completed_manage_tour, completed_board_tour) VALUES (?,?,?,1,1)', user, "admin", hash);
      run('INSERT INTO "group" (id, name, owner_id, position) VALUES (?,?,?,0)', group, "credentials-admin", user);
      run('INSERT INTO "groupPermission" (group_id, permission) VALUES (?,?)', group, "admin");
      run('INSERT INTO "groupMember" (group_id, user_id) VALUES (?,?)', group, user);
      run("UPDATE onboarding SET step = 'finish', previous_step = 'setup'");
    }
    // Integrations: create once, then only add or refresh secrets that were supplied.
    for (const g of tpl.integrations.filter((x) => has(x.stack))) {
      const id = `rhs-int-${slug(g.kind)}`;
      run(`INSERT INTO integration (id, name, url, kind, external_url) VALUES (?,?,?,?,?)
           ON CONFLICT(id) DO NOTHING`, id, g.name, fill(g.url), g.kind, fill(g.externalUrl));
      const pairs = Object.entries(g.secrets);
      if (pairs.every(([, env]) => cfg[env])) {
        for (const [kind, env] of pairs) {
          run(`INSERT INTO integrationSecret (kind, value, updated_at, integration_id) VALUES (?,?,?,?)
               ON CONFLICT(integration_id, kind) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at`,
            kind, encrypt(cfg[env]), Date.now(), id);
        }
      } else if (!get("SELECT 1 FROM integrationSecret WHERE integration_id = ?", id)) {
        waiting.push(`${g.name} (${pairs.map(([, env]) => env).join(", ")})`);
      }
    }
    if (!buildBoard) return;

    run("DELETE FROM board WHERE id = ?", BOARD);
    const b = tpl.board;
    run(`INSERT INTO board (id, name, is_public, page_title, primary_color, secondary_color, opacity, item_radius, custom_css)
         VALUES (?,?,?,?,?,?,?,?,?)`,
      BOARD, b.name, cfg.PUBLIC === "1" ? 1 : 0, b.pageTitle, b.primaryColor, b.secondaryColor, b.opacity, b.itemRadius, b.customCss.join("\n"));
    for (const l of tpl.layouts) {
      run("INSERT INTO layout (id, name, board_id, column_count, breakpoint, role) VALUES (?,?,?,?,?,?)",
        `rhs-layout-${l.key}`, l.name, BOARD, l.columns, l.breakpoint, l.role);
    }
    for (const s of tpl.sections) {
      run("INSERT INTO section (id, board_id, kind, x_offset, y_offset, options) VALUES (?,?,?,?,?,?)",
        `rhs-sec-${s.key}`, BOARD, s.kind, s.at ? null : 0, s.at ? null : 0, wrap(s.options));
    }
    for (const s of tpl.sections.filter((x) => x.at)) {
      for (const [l, p] of Object.entries(s.at)) {
        run("INSERT INTO section_layout (section_id, layout_id, parent_section_id, x_offset, y_offset, width, height) VALUES (?,?,?,?,?,?,?)",
          `rhs-sec-${s.key}`, `rhs-layout-${l}`, "rhs-sec-root", ...p);
      }
    }
    const place = (id, x) => {
      for (const [l, p] of Object.entries(x.at)) {
        run("INSERT INTO item_layout (item_id, section_id, layout_id, x_offset, y_offset, width, height) VALUES (?,?,?,?,?,?,?)",
          id, `rhs-sec-${x.section}`, `rhs-layout-${l}`, ...p);
      }
    };
    for (const a of tpl.apps.filter((x) => has(x.stack))) {
      const id = `rhs-app-${slug(a.name)}`;
      const href = fill(a.href);
      run(`INSERT INTO app (id, name, description, icon_url, href, ping_url) VALUES (?,?,?,?,?,?)
           ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description,
             icon_url=excluded.icon_url, href=excluded.href, ping_url=excluded.ping_url`,
        id, a.name, a.description, a.icon, href, href);
      run("INSERT INTO item (id, board_id, kind, options) VALUES (?,?,?,?)", `rhs-item-${slug(a.name)}`, BOARD, "app",
        wrap({ appId: id, openIn: "newTab", showTitle: true, pingEnabled: a.ping }));
      place(`rhs-item-${slug(a.name)}`, a);
    }
    tpl.widgets.filter((x) => has(x.stack)).forEach((w, n) => {
      const id = `rhs-widget-${n}-${slug(w.kind)}`;
      const options = { ...w.options };
      if (options.embedUrl) options.embedUrl = fill(options.embedUrl);
      run("INSERT INTO item (id, board_id, kind, options) VALUES (?,?,?,?)", id, BOARD, w.kind, wrap(options));
      place(id, w);
      for (const kind of w.integrations || []) {
        const g = tpl.integrations.find((x) => x.kind === kind);
        if (has(g.stack)) run("INSERT INTO integration_item (item_id, integration_id) VALUES (?,?)", id, `rhs-int-${slug(kind)}`);
      }
    });

    // Make it the home board, keeping any other board settings.
    const row = get("SELECT value FROM serverSetting WHERE setting_key = 'board'");
    const cur = row ? JSON.parse(row.value).json : { enableStatusByDefault: true, forceDisableStatus: false };
    run(`INSERT INTO serverSetting (setting_key, value) VALUES ('board', ?)
         ON CONFLICT(setting_key) DO UPDATE SET value = excluded.value`,
      wrap({ ...cur, homeBoardId: BOARD, mobileHomeBoardId: BOARD }));
    run(`UPDATE "group" SET home_board_id = ? WHERE name = 'everyone'`, BOARD);
  })();

  console.log(buildBoard ? "Homarr board installed." : "Board already there, left as it is (use --replace to rebuild it).");
  if (hash) console.log("Admin account created: user admin, password in homarr/.env (HOMARR_ADMIN_PASSWORD).");
  if (waiting.length) console.log("Still need a login or key: " + waiting.join("; "));
  db.close();
})().catch((e) => { console.error(e.message); process.exit(1); });
