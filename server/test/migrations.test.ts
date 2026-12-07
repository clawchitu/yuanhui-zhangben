// 验收：迁移在空库上跑通且可重复执行；§3 全部表、列齐全，与契约一致。
import { cpSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { listMigrations, migrate, MIGRATIONS_DIR } from "../src/db.ts";
import { makeApp } from "./helpers/auth.ts";
import { makeFastShop } from "./helpers/ledger.ts";
import { op, syncOk, upsertFull } from "./helpers/sync.ts";
import { createTestDb, type TestDb } from "./helpers/db.ts";
import { CONTRACTS_DIR, loadOpenApi } from "./helpers/contract.ts";

// §3.1–§3.3 每张表的字段：直接从 docs/plan-v2.md 的表格里解析（不手抄，计划改了测试跟着变）
const PLAN = readFileSync(resolve(CONTRACTS_DIR, "../docs/plan-v2.md"), "utf8");
function specFromPlan(): Record<string, string[]> {
  const sec = PLAN.slice(PLAN.indexOf("### 3.1"), PLAN.indexOf("### 3.4"));
  const out: Record<string, string[]> = {};
  for (const m of sec.matchAll(/^\| `([a-z_]+)` \| `([^`]+)` \|/gm)) {
    out[m[1]] = m[2].split(",").map((f) => f.trim().split(/\s+/)[0]);
  }
  return out;
}
const SPEC = specFromPlan();
// S09 的四张运维表（演示店重置状态、注销导出任务、清除进度、待删对象）：不是业务数据、不同步给手机，§3 的表格里没有，
// 字段以 migrations/0002_demo_and_deletion.sql（store_purges.next_try_at 来自 0003）为准，在这里手抄一份做结构回归保护（多了、少了都会红）
const S09_TABLES: Record<string, string[]> = {
  demo_stores: ["store_id", "review_password_hash", "seeded_at", "next_reset_at"],
  export_jobs: ["store_id", "requested_at", "object_key", "done_at", "attempts", "next_try_at", "last_error", "cancelled_at", "stale_cleared_at"],
  store_purges: ["store_id", "purged_at", "swept_at", "objects_cleared_at", "attempts", "last_error", "next_try_at"],
  object_discards: ["object_key", "upload_id", "store_id", "created_at", "attempts", "next_try_at", "last_error"],
};

// S22d 的商品图候选表（全局、不分店，与 barcode_catalog 一样不进 §3 的表格），字段以 migrations/0005_catalog_image_candidates.sql 为准
const S22D_TABLES: Record<string, string[]> = {
  catalog_image_candidates: ["barcode", "idx", "source_url", "state", "cid", "object_key", "attempts", "next_try_at", "last_error", "fetched_at"],
};

// H10 的换购表：以计划 §3.3 的表格为准（#96 已合，SPEC 里有 redeems，下面的用例里同名键由 SPEC 覆盖）；
// 这里手抄的一份只是兜底（计划的表格解析不到这一行时仍按 migrations/0008_redeems.sql 的字段核对）
const H10_TABLES: Record<string, string[]> = {
  redeems: ["id", "store_id", "op_id", "reverses_id", "amount_fen", "device_id", "occurred_at", "received_at", "voided_at", "voided_by_device", "flags", "rev"],
};

// 索引：名字 → 定义里必须出现的片段（结构回归保护，Codex 审核意见）
const INDEXES: Record<string, string> = {
  accounts_pkey: "(id)",
  accounts_store_id_id_key: "(store_id, id)",
  accounts_username_lower_key: "UNIQUE INDEX accounts_username_lower_key ON accounts USING btree (lower(username))",
  accounts_store_key: "UNIQUE INDEX accounts_store_key ON accounts USING btree (store_id)",
  stores_pkey: "(id)",
  devices_pkey: "(store_id, id)",
  devices_token_hash_key: "(token_hash)",
  devices_active_label_key: "(store_id, label) WHERE (revoked_at IS NULL)",
  devices_account_idx: "(store_id, account_id)",
  pairing_tokens_pkey: "(id)",
  pairing_tokens_token_hash_key: "(token_hash)",
  pairing_tokens_store_idx: "(store_id, expires_at)",
  products_pkey: "(store_id, id)",
  products_store_rev_key: "UNIQUE INDEX products_store_rev_key ON products USING btree (store_id, rev)",
  products_store_name_idx: "(store_id, name)",
  products_needs_review_idx: "(store_id) WHERE needs_review",
  product_barcodes_pkey: "(store_id, barcode)",
  product_barcodes_store_rev_key: "UNIQUE INDEX product_barcodes_store_rev_key ON product_barcodes USING btree (store_id, rev)",
  product_barcodes_product_idx: "(store_id, product_id)",
  product_barcodes_prefix_idx: "(store_id, barcode text_pattern_ops) WHERE (deleted_at IS NULL)",
  product_aliases_pkey: "(store_id, alias_id)",
  barcode_catalog_pkey: "(barcode)",
  ops_pkey: "(store_id, id)",
  ops_device_idx: "(store_id, device_id, received_at)",
  ops_held_idx: "(store_id, device_id) WHERE (status = 'held'::text)",
  sale_batches_pkey: "(store_id, id)",
  sale_batches_store_rev_key: "UNIQUE INDEX sale_batches_store_rev_key ON sale_batches USING btree (store_id, rev)",
  sale_batches_occurred_idx: "(store_id, occurred_at)",
  entries_pkey: "(store_id, id)",
  entries_store_id_id_type_key: "UNIQUE INDEX entries_store_id_id_type_key ON entries USING btree (store_id, id, type)",
  entries_store_seq_key: "UNIQUE INDEX entries_store_seq_key ON entries USING btree (store_id, seq)",
  entries_store_rev_key: "UNIQUE INDEX entries_store_rev_key ON entries USING btree (store_id, rev)",
  entries_reverses_key: "UNIQUE INDEX entries_reverses_key ON entries USING btree (store_id, reverses_entry_id) WHERE ((reverses_entry_id IS NOT NULL) AND (type <> 'cost_fix'::text))",
  entries_occurred_idx: "(store_id, occurred_at)",
  entries_product_idx: "(store_id, product_id, seq)",
  entries_batch_idx: "(store_id, batch_id) WHERE (batch_id IS NOT NULL)",
  entries_op_idx: "(store_id, op_id)",
  entries_device_idx: "(store_id, device_id, occurred_at)",
  redeems_pkey: "(store_id, id)",
  redeems_store_rev_key: "UNIQUE INDEX redeems_store_rev_key ON redeems USING btree (store_id, rev)",
  redeems_reverses_key: "UNIQUE INDEX redeems_reverses_key ON redeems USING btree (store_id, reverses_id) WHERE (reverses_id IS NOT NULL)",
  redeems_occurred_idx: "(store_id, occurred_at)",
  redeems_op_idx: "(store_id, op_id)",
  redeems_device_idx: "(store_id, device_id, occurred_at)",
  stock_lots_pkey: "(store_id, id)",
  stock_lots_store_rev_key: "UNIQUE INDEX stock_lots_store_rev_key ON stock_lots USING btree (store_id, rev)",
  stock_lots_open_idx: "(store_id, product_id, expiry_date",
  stock_lots_source_idx: "(store_id, source_entry_id)",
  lot_moves_pkey: "(store_id, entry_id, lot_id)",
  lot_moves_lot_idx: "(store_id, lot_id)",
  image_jobs_pkey: "(store_id, product_id)",
  demo_stores_pkey: "(store_id)",
  export_jobs_pkey: "(store_id)",
  store_purges_pkey: "(store_id)",
  object_discards_pkey: "(object_key, upload_id)",
  image_jobs_pending_idx: "(next_try_at) WHERE (done_at IS NULL)",
  catalog_image_candidates_pkey: "(barcode, idx)",
  catalog_image_candidates_cid_key: "UNIQUE INDEX catalog_image_candidates_cid_key ON catalog_image_candidates USING btree (barcode, cid) WHERE (state = 'ready'::text)",
  catalog_image_candidates_due_idx: "(next_try_at) WHERE (state = 'pending'::text)",
  removed_pkey: "(store_id, rev)",
  removed_row_idx: "(store_id, kind, row_id)",
  schema_migrations_pkey: "(name)",
};

async function columns(t: TestDb): Promise<Record<string, Record<string, string>>> {
  const r = await t.pool.query<{ table_name: string; column_name: string; data_type: string }>(
    "SELECT table_name, column_name, data_type FROM information_schema.columns WHERE table_schema = $1",
    [t.schema],
  );
  const out: Record<string, Record<string, string>> = {};
  for (const row of r.rows) (out[row.table_name] ??= {})[row.column_name] = row.data_type;
  return out;
}

async function checkValues(t: TestDb, table: string, column: string): Promise<string[]> {
  const r = await t.pool.query<{ def: string }>(
    `SELECT pg_get_constraintdef(c.oid) AS def FROM pg_constraint c
       JOIN pg_class k ON k.oid = c.conrelid JOIN pg_namespace n ON n.oid = k.relnamespace
      WHERE n.nspname = $1 AND k.relname = $2 AND c.contype = 'c'`,
    [t.schema, table],
  );
  const def = r.rows.map((x) => x.def).find((d) => d.includes(`(${column} = ANY`) || d.includes(`((${column} = ANY`));
  if (!def) throw new Error(`${table}.${column} 没有枚举 CHECK`);
  return [...def.matchAll(/'([^']+)'::text/g)].map((m) => m[1]).sort();
}

describe("迁移", () => {
  let t: TestDb;
  beforeAll(async () => {
    t = await createTestDb({ migrate: false });
  });
  afterAll(() => t.drop());

  it("空库上跑通：执行全部迁移文件", async () => {
    const files = listMigrations().map((f) => f.name);
    expect(files[0]).toBe("0001_init.sql");
    expect(await migrate(t.pool)).toEqual(files);
  });

  it("可重复执行：第二、三次什么都不做，表结构不变", async () => {
    const before = await columns(t);
    expect(await migrate(t.pool)).toEqual([]);
    expect(await migrate(t.pool)).toEqual([]);
    expect(await columns(t)).toEqual(before);
    const r = await t.pool.query("SELECT count(*)::int AS n FROM schema_migrations");
    expect(r.rows[0].n).toBe(listMigrations().length);
  });

  it("两个进程同时迁移：咨询锁串行化，只执行一次", async () => {
    const t2 = await createTestDb({ migrate: false });
    try {
      const [a, b] = await Promise.all([migrate(t2.pool), migrate(t2.pool)]);
      expect([...a, ...b].sort()).toEqual(listMigrations().map((f) => f.name));
    } finally {
      await t2.drop();
    }
  });

  it("已执行的迁移文件被改过 → 拒绝执行", async () => {
    await t.pool.query("UPDATE schema_migrations SET checksum = 'tampered' WHERE name = '0001_init.sql'");
    await expect(migrate(t.pool)).rejects.toThrow(/内容被改了/);
    await t.pool.query("UPDATE schema_migrations SET checksum = $1 WHERE name = '0001_init.sql'", [listMigrations()[0].checksum]);
  });

  it("§3 的每张表、每个字段都在（从计划解析），没有多余的表和列", async () => {
    expect(Object.keys(SPEC).filter((t) => t !== "redeems").length).toBe(15);
    expect(SPEC.lot_moves).toEqual(["store_id", "entry_id", "lot_id", "qty"]);
    expect(SPEC.ops).toContain("resolved_by_device");
    const cols = await columns(t);
    // H10_TABLES 在前：计划里已经有 redeems 时以计划为准（同名键被 SPEC 盖掉），两处不一致会在这里红
    const all = { ...H10_TABLES, ...SPEC, ...S09_TABLES, ...S22D_TABLES };
    expect(Object.keys(cols).sort()).toEqual([...Object.keys(all), "schema_migrations"].sort());
    for (const [table, fields] of Object.entries(all)) {
      expect(Object.keys(cols[table]).sort(), table).toEqual([...fields].sort());
    }
  });

  it("索引齐全，定义与预期一致（手机生成 id 的表主键是 (store_id, id)）", async () => {
    const r = await t.pool.query<{ indexname: string; indexdef: string }>(
      "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = $1",
      [t.schema],
    );
    const got = Object.fromEntries(r.rows.map((x) => [x.indexname, x.indexdef.replaceAll(`${t.schema}.`, "")]));
    expect(Object.keys(got).sort()).toEqual(Object.keys(INDEXES).sort());
    for (const [name, frag] of Object.entries(INDEXES)) expect(got[name], name).toContain(frag);
  });

  it("金额列一律 bigint（整数分），数量列 integer，时间列 timestamptz", async () => {
    const cols = await columns(t);
    for (const [table, c] of Object.entries(cols)) {
      for (const [name, type] of Object.entries(c)) {
        if (name.endsWith("_fen")) expect(type, `${table}.${name}`).toBe("bigint");
        if (name === "rev" || name === "seq" || name === "stock_ver") expect(type, `${table}.${name}`).toBe("bigint");
        if (name.endsWith("_at") && name !== "low_at") expect(type, `${table}.${name}`).toBe("timestamp with time zone");
        if (["qty_delta", "stock_qty", "qty_in", "qty_left", "qty", "pack_qty", "pack_count"].includes(name))
          expect(type, `${table}.${name}`).toBe("integer");
      }
    }
  });

  it("每张业务表都有 store_id（stores 本身、barcode_catalog 全局缓存除外）", async () => {
    const cols = await columns(t);
    for (const table of Object.keys(SPEC)) {
      if (["stores", "barcode_catalog"].includes(table)) continue;
      expect(cols[table], table).toHaveProperty("store_id");
    }
  });

  it("枚举 CHECK 与契约一致", async () => {
    const api = await loadOpenApi();
    const s = api.components.schemas;
    const opsSchema = JSON.parse(readFileSync(resolve(CONTRACTS_DIR, "ops.schema.json"), "utf8"));
    expect(await checkValues(t, "entries", "type")).toEqual([...s.EntryType.enum].sort());
    expect(await checkValues(t, "ops", "type")).toEqual([...opsSchema.$defs.op_type.enum].sort());
    expect(await checkValues(t, "removed", "kind")).toEqual([...s.Removed.properties.kind.enum].sort());
    expect(await checkValues(t, "devices", "role")).toEqual([...s.Role.enum].sort());
    expect(await checkValues(t, "pairing_tokens", "role")).toEqual([...s.Role.enum].sort());
    const reasons = s.StockLot.properties.closed_reason.oneOf.find((x: { enum?: string[] }) => x.enum).enum;
    expect(await checkValues(t, "stock_lots", "closed_reason")).toEqual([...reasons].sort());
    const statuses = api.components.schemas.OpResult.properties.status.enum;
    expect(await checkValues(t, "ops", "status")).toEqual([...statuses].sort());
    expect(await checkValues(t, "accounts", "kind")).toEqual(["family", "review"]);
    expect(await checkValues(t, "catalog_image_candidates", "state")).toEqual(["failed", "pending", "ready"]);
  });

  it("0005 商品图候选表：ready 必须有 cid 和对象键；序号只能 0–5；同条码同内容只能一张 ready；删条码库行连带删候选", async () => {
    await t.pool.query("INSERT INTO barcode_catalog (barcode, found, name, source) VALUES ('m5', true, 'x', 'kuainiao')");
    const ins = (idx: number, state: string, cid: string | null, key: string | null) =>
      t.pool.query("INSERT INTO catalog_image_candidates (barcode, idx, source_url, state, cid, object_key) VALUES ('m5', $1, 'https://a/b', $2, $3, $4)", [idx, state, cid, key]);
    await expect(ins(0, "ready", null, null)).rejects.toThrow();
    await expect(ins(6, "pending", null, null)).rejects.toThrow();
    await expect(ins(0, "ready", "XYZ", "k")).rejects.toThrow();
    await ins(0, "ready", "0123456789abcdef", "k0");
    await expect(ins(1, "ready", "0123456789abcdef", "k0")).rejects.toThrow();
    await ins(1, "failed", "0123456789abcdef", null);
    await t.pool.query("DELETE FROM barcode_catalog WHERE barcode = 'm5'");
    expect((await t.pool.query("SELECT count(*)::int AS n FROM catalog_image_candidates WHERE barcode = 'm5'")).rows[0].n).toBe(0);
  });

  it("契约里同步下发的字段都有对应的列（Product.private、ProductBarcode、Entry、SaleBatch、StockLot、Removed）", async () => {
    const cols = await columns(t);
    const s = (await loadOpenApi()).components.schemas;
    // 由列推导、不单独存的字段
    const derived: Record<string, string[]> = {
      Product: ["archived", "private"],
      Entry: ["device_label"],
      Redeem: ["device_label"],
    };
    const check = (schemaName: string, props: object, table: string) => {
      for (const k of Object.keys(props)) {
        if (derived[schemaName]?.includes(k)) continue;
        expect(cols[table], `${schemaName}.${k} → ${table}`).toHaveProperty(k);
      }
    };
    check("Product", s.Product.properties, "products");
    check("Product.private", s.Product.properties.private.properties, "products");
    check("ProductBarcode", s.ProductBarcode.properties, "product_barcodes");
    check("Entry", s.Entry.properties, "entries");
    check("SaleBatch", s.SaleBatch.properties, "sale_batches");
    check("StockLot", s.StockLot.properties, "stock_lots");
    check("Redeem", s.Redeem.properties, "redeems");
    check("Removed", s.Removed.properties, "removed");
  });
});

// H10：0008 在有数据的库上执行（线上就是这种情况）。先只迁到 0007，用真实的同步写路径造一份账，再迁 0008。
describe("0008 换购：在已有数据的库上迁移", () => {
  let t: TestDb;
  let old: string;
  /** 只到 0008 为止的迁移目录：这一组只看 0008 这一步（之后的迁移各有自己的一组） */
  let upTo8: string;
  beforeAll(async () => {
    t = await createTestDb({ migrate: false });
    old = mkdtempSync(join(tmpdir(), "yh-mig-"));
    upTo8 = mkdtempSync(join(tmpdir(), "yh-mig8-"));
    for (const f of listMigrations()) {
      if (f.name < "0008") cpSync(join(MIGRATIONS_DIR, f.name), join(old, f.name));
      if (f.name < "0009") cpSync(join(MIGRATIONS_DIR, f.name), join(upTo8, f.name));
    }
  });
  afterAll(async () => {
    rmSync(old, { recursive: true, force: true });
    rmSync(upTo8, { recursive: true, force: true });
    await t.drop();
  });

  const TABLES = ["stores", "accounts", "devices", "pairing_tokens", "products", "product_barcodes", "product_aliases", "ops", "sale_batches", "entries", "stock_lots", "lot_moves", "removed", "image_jobs"];
  async function dump() {
    const out: Record<string, unknown[]> = {};
    for (const name of TABLES) out[name] = (await t.pool.query(`SELECT to_jsonb(x) AS j FROM ${name} x ORDER BY to_jsonb(x)::text`)).rows.map((r) => r.j);
    return out;
  }
  const opsTypeChecks = async () =>
    (await t.pool.query<{ conname: string; def: string }>(
      `SELECT c.conname, pg_get_constraintdef(c.oid) AS def FROM pg_constraint c JOIN pg_class k ON k.oid = c.conrelid JOIN pg_namespace n ON n.oid = k.relnamespace
        WHERE n.nspname = $1 AND k.relname = 'ops' AND c.contype = 'c' AND pg_get_constraintdef(c.oid) LIKE '%type = ANY%'`,
      [t.schema],
    )).rows;

  it("迁移前造的老数据（每种 op、流水、批次、撤销、被拒的留档）逐行不变；只执行 0008；第二次没有新的迁移；之后能记换购，乱写的 type 仍被 CHECK 拒", async () => {
    expect(await migrate(t.pool, old)).toEqual(listMigrations().filter((f) => f.name < "0008").map((f) => f.name));
    // 0001 里那条匿名 CHECK 的名字（迁移按定义找它，这里把线上会遇到的名字钉住）
    expect((await opsTypeChecks()).map((c) => c.conname)).toEqual(["ops_type_check"]);
    const shop = await makeFastShop(t.kysely);
    const app = makeApp(t);
    const u = upsertFull({ extra: { track_expiry: true } });
    const pid = u.payload.product_id as string;
    const [entry, batch, lotEntry] = [randomUUID(), randomUUID(), randomUUID()];
    const ops = [
      u,
      op("product_edit", { product_id: pid, price_fen: 350 }),
      op("barcode_link", { barcode: "16900000000019", product_id: pid, pack_qty: 24, unit_name: "箱" }),
      op("barcode_unlink", { barcode: "16900000000019", product_id: pid }),
      op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 10, unit_cost_fen: 100 }),
      op("stock_in", { entry_id: lotEntry, product_id: pid, barcode: "6900000000001", pack_qty: 1, pack_count: 5, unit_cost_fen: 120, expiry_date: "2027-03-01" }),
      op("sale_batch", { batch_id: batch, paid_total_fen: 600, lines: [{ entry_id: entry, product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: 2, unit_price_fen: 350 }] }),
      op("void", { target: { entry_id: entry } }),
      op("count", { entry_id: randomUUID(), product_id: pid, counted_qty: 1, base_qty: 0, base_ver: 0 }), // 版本过时：rejected stale 留档
      op("product_review_complete", { entry_id: randomUUID(), product_id: pid, unit_cost_fen: 100, counted_qty: 1, base_ver: 0 }),
      op("expiry_dispose", { lot_id: randomUUID(), handle_ver: 0, actual_qty: 1, action: "discard", entry_id: randomUUID() }),
      op("lot_snooze", { lot_id: randomUUID(), handle_ver: 0, actual_qty: 1, days: 3 }),
    ];
    const r = await syncOk(app, shop.family.token, { epoch: shop.epoch, ops, pull: false });
    expect(r.results.map((x: { status: string }) => x.status).slice(0, 8)).toEqual(Array(8).fill("applied"));
    const before = await dump();
    expect(new Set((before.ops as Array<{ type: string }>).map((o) => o.type)).size).toBe(12);
    expect(before.entries!.length).toBeGreaterThanOrEqual(4);
    expect(before.stock_lots!.length).toBeGreaterThanOrEqual(1);

    expect(await migrate(t.pool, upTo8)).toEqual(["0008_redeems.sql"]);
    expect(await dump()).toEqual(before);
    expect(await migrate(t.pool, upTo8)).toEqual([]);
    expect(await migrate(t.pool, upTo8)).toEqual([]);
    expect(await dump()).toEqual(before);
    const checks = await opsTypeChecks();
    expect(checks.map((c) => c.conname)).toEqual(["ops_type_check"]);
    expect(checks[0]!.def).toContain("'redeem'");

    // 迁移后：老数据还能撤销、能记换购；ops.type 乱写仍被拒
    const rid = randomUUID();
    const after = await syncOk(app, shop.family.token, {
      epoch: shop.epoch,
      ops: [op("redeem", { redeem_id: rid, amount_fen: 800 }), op("void", { target: { redeem_id: rid } }), op("void", { target: { batch_id: batch } })],
    });
    expect(after.results.map((x: { status: string }) => x.status)).toEqual(["applied", "applied", "applied"]);
    expect(after.changes.redeems).toHaveLength(2);
    await app.close();
    await expect(
      t.pool.query(
        "INSERT INTO ops (id, store_id, device_id, type, payload, payload_hash, occurred_at, status, result) VALUES ($1, $2, $3, 'bogus', '{}', 'x', now(), 'applied', '{}')",
        [randomUUID(), shop.storeId, shop.family.id],
      ),
    ).rejects.toMatchObject({ code: "23514", constraint: "ops_type_check" });
  });

  it("失败路径：ops 上有第二条含 type = ANY 的 CHECK（认不出该换哪条）→ 0008 报错、整个迁移回滚：原 ops_type_check 还在、没有 redeems 表、schema_migrations 没有这一行；去掉多余的那条后能迁", async () => {
    const t2 = await createTestDb({ migrate: false });
    try {
      await migrate(t2.pool, old);
      await t2.pool.query("ALTER TABLE ops ADD CONSTRAINT ops_type_extra CHECK (type IN ('sale_batch', 'void', 'product_upsert', 'product_edit', 'barcode_link', 'barcode_unlink', 'stock_in', 'opening', 'product_review_complete', 'count', 'expiry_dispose', 'lot_snooze'))");
      const checks = async () =>
        (await t2.pool.query<{ conname: string; def: string }>(
          `SELECT c.conname, pg_get_constraintdef(c.oid) AS def FROM pg_constraint c JOIN pg_class k ON k.oid = c.conrelid JOIN pg_namespace n ON n.oid = k.relnamespace
            WHERE n.nspname = $1 AND k.relname = 'ops' AND c.contype = 'c' AND pg_get_constraintdef(c.oid) LIKE '%type = ANY%' ORDER BY c.conname`,
          [t2.schema],
        )).rows;
      const before = await checks();
      expect(before.map((c) => c.conname)).toEqual(["ops_type_check", "ops_type_extra"]);
      await expect(migrate(t2.pool, upTo8)).rejects.toThrow(/0008_redeems\.sql 失败.*应该正好一条/s);
      expect(await checks()).toEqual(before);
      expect(before[0]!.def).not.toContain("redeem");
      expect((await t2.pool.query("SELECT to_regclass($1) AS r", [`${t2.schema}.redeems`])).rows[0].r).toBeNull();
      expect((await t2.pool.query("SELECT name FROM schema_migrations WHERE name LIKE '0008%'")).rows).toEqual([]);
      // 迁移锁放掉了、能重试：处理掉多余的约束后正常执行
      await t2.pool.query("ALTER TABLE ops DROP CONSTRAINT ops_type_extra");
      expect(await migrate(t2.pool, upTo8)).toEqual(["0008_redeems.sql"]);
      expect((await checks()).map((c) => c.conname)).toEqual(["ops_type_check"]);
    } finally {
      await t2.drop();
    }
  });

  it("redeems 的约束：原行金额必须为正、冲销行必须为负且指向原行；一行最多冲销一次；冲销行不能再被撤销；rev 店内唯一；金额不超过上限", async () => {
    const shop = await makeFastShop(t.kysely);
    const opId = randomUUID();
    await t.pool.query(
      "INSERT INTO ops (id, store_id, device_id, type, payload, payload_hash, occurred_at, status, result) VALUES ($1, $2, $3, 'redeem', '{}', 'x', now(), 'applied', '{}')",
      [opId, shop.storeId, shop.family.id],
    );
    let rev = 1000;
    const ins = (o: { id?: string; amount: number; reverses?: string | null; voided?: boolean; rev?: number }) =>
      t.pool.query(
        `INSERT INTO redeems (id, store_id, op_id, reverses_id, amount_fen, device_id, occurred_at, voided_at, voided_by_device, rev)
         VALUES ($1, $2, $3, $4, $5, $6, now(), $7, $8, $9)`,
        [o.id ?? randomUUID(), shop.storeId, opId, o.reverses ?? null, o.amount, shop.family.id, o.voided ? new Date() : null, o.voided ? shop.family.id : null, o.rev ?? ++rev],
      );
    const a = randomUUID();
    await ins({ id: a, amount: 800, rev: 2000 });
    await expect(ins({ amount: 0 })).rejects.toMatchObject({ code: "23514" });
    await expect(ins({ amount: -5 })).rejects.toMatchObject({ code: "23514", constraint: "redeems_sign_check" });
    await expect(ins({ amount: 5, reverses: a })).rejects.toMatchObject({ code: "23514", constraint: "redeems_sign_check" });
    await expect(ins({ amount: 100_000_000 })).rejects.toMatchObject({ code: "23514" });
    await expect(ins({ amount: -5, reverses: randomUUID() })).rejects.toMatchObject({ code: "23503", constraint: "redeems_reverses_fkey" });
    await expect(ins({ amount: 5, rev: 2000 })).rejects.toMatchObject({ code: "23505", constraint: "redeems_store_rev_key" });
    await expect(ins({ id: a, amount: 5 })).rejects.toMatchObject({ code: "23505", constraint: "redeems_pkey" });
    await ins({ amount: -800, reverses: a });
    await expect(ins({ amount: -800, reverses: a })).rejects.toMatchObject({ code: "23505", constraint: "redeems_reverses_key" });
    await expect(ins({ amount: -1, reverses: a, voided: true })).rejects.toMatchObject({ code: "23514", constraint: "redeems_voided_consistent" });
    await expect(t.pool.query("UPDATE redeems SET voided_at = now() WHERE id = $1", [a])).rejects.toMatchObject({ code: "23514", constraint: "redeems_voided_consistent" });
    // 别的店的 op / 设备不能被引用（复合外键带 store_id）
    const other = await makeFastShop(t.kysely);
    await expect(
      t.pool.query("INSERT INTO redeems (id, store_id, op_id, amount_fen, device_id, occurred_at, rev) VALUES ($1, $2, $3, 5, $4, now(), 1)", [randomUUID(), other.storeId, opId, other.family.id]),
    ).rejects.toMatchObject({ code: "23503" });
  });
});

// H11：0009 在有数据的库上执行。先只迁到 0008，用真实的同步写路径造一份账（含换购），再迁 0009。
describe("0009 改进价：在已有数据的库上迁移", () => {
  let t: TestDb;
  let old: string;
  beforeAll(async () => {
    t = await createTestDb({ migrate: false });
    old = mkdtempSync(join(tmpdir(), "yh-mig9-"));
    for (const f of listMigrations()) if (f.name < "0009") cpSync(join(MIGRATIONS_DIR, f.name), join(old, f.name));
  });
  afterAll(async () => {
    rmSync(old, { recursive: true, force: true });
    await t.drop();
  });

  const TABLES = ["stores", "accounts", "devices", "pairing_tokens", "products", "product_barcodes", "product_aliases", "ops", "sale_batches", "entries", "redeems", "stock_lots", "lot_moves", "removed", "image_jobs"];
  const dump = async (d: TestDb) => {
    const out: Record<string, unknown[]> = {};
    for (const name of TABLES) out[name] = (await d.pool.query(`SELECT to_jsonb(x) AS j FROM ${name} x ORDER BY to_jsonb(x)::text`)).rows.map((r) => r.j);
    return out;
  };
  /** 这个 schema 的全部约束、索引、列（名字和定义） */
  const structure = async (d: TestDb) => ({
    constraints: (await d.pool.query<{ t: string; n: string; def: string }>(
      `SELECT k.relname AS t, c.conname AS n, pg_get_constraintdef(c.oid) AS def FROM pg_constraint c JOIN pg_class k ON k.oid = c.conrelid JOIN pg_namespace ns ON ns.oid = k.relnamespace
        WHERE ns.nspname = $1 ORDER BY 1, 2`,
      [d.schema],
    )).rows,
    indexes: (await d.pool.query("SELECT tablename, indexname, indexdef FROM pg_indexes WHERE schemaname = $1 ORDER BY 1, 2", [d.schema])).rows,
    columns: (await d.pool.query("SELECT table_name, column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_schema = $1 ORDER BY 1, 2", [d.schema])).rows,
  });
  const opsTypeChecks = async (d: TestDb) => (await structure(d)).constraints.filter((c) => c.t === "ops" && c.def.includes("type = ANY"));

  it("迁移前造的老数据（每种 op 含换购、流水、批次、撤销、被拒的留档）逐行不变；只执行 0009；第二、三次没有新的迁移；之后能改进价，乱写的 type 仍被 CHECK 拒", async () => {
    expect(await migrate(t.pool, old)).toEqual(listMigrations().filter((f) => f.name < "0009").map((f) => f.name));
    expect((await opsTypeChecks(t)).map((c) => c.n)).toEqual(["ops_type_check"]);
    const shop = await makeFastShop(t.kysely);
    const app = makeApp(t);
    const u = upsertFull({ extra: { track_expiry: true } });
    const pid = u.payload.product_id as string;
    const [entry, batch, stockEntry, rid] = [randomUUID(), randomUUID(), randomUUID(), randomUUID()];
    const ops = [
      u,
      op("product_edit", { product_id: pid, price_fen: 350 }),
      op("barcode_link", { barcode: "16900000000019", product_id: pid, pack_qty: 24, unit_name: "箱" }),
      op("barcode_unlink", { barcode: "16900000000019", product_id: pid }),
      op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 10, unit_cost_fen: 100 }),
      op("stock_in", { entry_id: stockEntry, product_id: pid, barcode: "6900000000001", pack_qty: 1, pack_count: 5, unit_cost_fen: 120, expiry_date: "2027-03-01" }),
      op("sale_batch", { batch_id: batch, paid_total_fen: 700, lines: [{ entry_id: entry, product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: 2, unit_price_fen: 350 }] }),
      op("redeem", { redeem_id: rid, amount_fen: 800 }),
      op("void", { target: { redeem_id: rid } }),
      op("count", { entry_id: randomUUID(), product_id: pid, counted_qty: 1, base_qty: 0, base_ver: 0 }), // 版本过时：rejected stale 留档
      op("product_review_complete", { entry_id: randomUUID(), product_id: pid, unit_cost_fen: 100, counted_qty: 1, base_ver: 0 }),
      op("expiry_dispose", { lot_id: randomUUID(), handle_ver: 0, actual_qty: 1, action: "discard", entry_id: randomUUID() }),
      op("lot_snooze", { lot_id: randomUUID(), handle_ver: 0, actual_qty: 1, days: 3 }),
    ];
    const r = await syncOk(app, shop.family.token, { epoch: shop.epoch, ops, pull: false });
    expect(r.results.map((x: { status: string }) => x.status).slice(0, 9)).toEqual(Array(9).fill("applied"));
    const before = await dump(t);
    expect(new Set((before.ops as Array<{ type: string }>).map((o) => o.type)).size).toBe(13);
    expect(before.entries!.length).toBeGreaterThanOrEqual(3);
    expect(before.redeems!.length).toBe(2);
    const shape = await structure(t);

    expect(await migrate(t.pool)).toEqual(["0009_reprice.sql"]);
    expect(await dump(t)).toEqual(before);
    expect(await migrate(t.pool)).toEqual([]);
    expect(await migrate(t.pool)).toEqual([]);
    expect(await dump(t)).toEqual(before);
    // 结构上只换了 ops_type_check 这一条的定义：别的约束、索引、列一个字不变
    const after = await structure(t);
    const notType = (c: { t: string; n: string }) => !(c.t === "ops" && c.n === "ops_type_check");
    expect(after.constraints.filter(notType)).toEqual(shape.constraints.filter(notType));
    expect([after.indexes, after.columns]).toEqual([shape.indexes, shape.columns]);
    const checks = await opsTypeChecks(t);
    expect(checks.map((c) => c.n)).toEqual(["ops_type_check"]);
    expect(checks[0]!.def).toContain("'reprice'");
    expect(await checkValues(t, "ops", "type")).toEqual([...(shape.constraints.find((c) => c.t === "ops" && c.n === "ops_type_check")!.def.matchAll(/'([^']+)'::text/g))].map((m) => m[1]).concat("reprice").sort());

    // 迁移后：迁移前记的那次进货能改进价（新行、冲销行、调整、补记都记上），老数据还能撤销；ops.type 乱写仍被拒
    const ver = Number((await t.kysely.selectFrom("products").select("stock_ver").where("store_id", "=", shop.storeId).where("id", "=", pid).executeTakeFirstOrThrow()).stock_ver);
    const fixed = randomUUID();
    const done = await syncOk(app, shop.family.token, {
      epoch: shop.epoch,
      ops: [op("reprice", { entry_id: fixed, target_entry_id: stockEntry, product_id: pid, unit_cost_fen: 150, base_ver: ver }), op("void", { target: { batch_id: batch } })],
    });
    expect(done.results.map((x: { status: string }) => x.status)).toEqual(["applied", "applied"]);
    const rows = await t.kysely.selectFrom("entries").select(["id", "type", "reverses_entry_id"]).where("store_id", "=", shop.storeId).where("op_id", "=", done.results[0].id).orderBy("seq").execute();
    expect(rows.map((x) => [x.type, x.reverses_entry_id])).toEqual([["stock_in", null], ["stock_in", stockEntry], ["cost_adjust", null], ["cost_fix", null]]);
    expect(rows[0]!.id).toBe(fixed);
    await app.close();
    await expect(
      t.pool.query(
        "INSERT INTO ops (id, store_id, device_id, type, payload, payload_hash, occurred_at, status, result) VALUES ($1, $2, $3, 'bogus', '{}', 'x', now(), 'applied', '{}')",
        [randomUUID(), shop.storeId, shop.family.id],
      ),
    ).rejects.toMatchObject({ code: "23514", constraint: "ops_type_check" });
  });

  it("失败路径：ops 上有第二条含 type = ANY 的 CHECK（认不出该换哪条）→ 0009 报错、整个迁移回滚：原 ops_type_check 原样还在（不含 reprice）、数据不变、schema_migrations 没有这一行；去掉多余的那条后能迁", async () => {
    const t2 = await createTestDb({ migrate: false });
    try {
      await migrate(t2.pool, old);
      const shop = await makeFastShop(t2.kysely);
      const app = makeApp(t2);
      const u = upsertFull();
      await syncOk(app, shop.family.token, { epoch: shop.epoch, ops: [u, op("stock_in", { entry_id: randomUUID(), product_id: u.payload.product_id, barcode: "6900000000001", pack_qty: 1, pack_count: 5, unit_cost_fen: 120 })], pull: false });
      await app.close();
      await t2.pool.query("ALTER TABLE ops ADD CONSTRAINT ops_type_extra CHECK (type IN ('sale_batch', 'void', 'product_upsert', 'product_edit', 'barcode_link', 'barcode_unlink', 'stock_in', 'opening', 'product_review_complete', 'count', 'expiry_dispose', 'lot_snooze', 'redeem'))");
      const before = { checks: await opsTypeChecks(t2), data: await dump(t2) };
      expect(before.checks.map((c) => c.n)).toEqual(["ops_type_check", "ops_type_extra"]);
      await expect(migrate(t2.pool)).rejects.toThrow(/0009_reprice\.sql 失败.*应该正好一条/s);
      expect(await opsTypeChecks(t2)).toEqual(before.checks);
      expect(before.checks[0]!.def).not.toContain("reprice");
      expect(await dump(t2)).toEqual(before.data);
      expect((await t2.pool.query("SELECT name FROM schema_migrations WHERE name LIKE '0009%'")).rows).toEqual([]);
      // 迁移锁放掉了、能重试：处理掉多余的约束后正常执行
      await t2.pool.query("ALTER TABLE ops DROP CONSTRAINT ops_type_extra");
      expect(await migrate(t2.pool)).toEqual(["0009_reprice.sql"]);
      expect((await opsTypeChecks(t2)).map((c) => [c.n, c.def.includes("'reprice'")])).toEqual([["ops_type_check", true]]);
      expect(await dump(t2)).toEqual(before.data);
    } finally {
      await t2.drop();
    }
  });

  it("0009 之前的库不收 type = 'reprice' 的 op（CHECK 拒），之后收；entries.type 的枚举没有动（改进价不加流水类型）", async () => {
    const t3 = await createTestDb({ migrate: false });
    try {
      await migrate(t3.pool, old);
      const shop = await makeFastShop(t3.kysely);
      const insert = () =>
        t3.pool.query(
          "INSERT INTO ops (id, store_id, device_id, type, payload, payload_hash, occurred_at, status, result) VALUES ($1, $2, $3, 'reprice', '{}', 'x', now(), 'applied', '{}')",
          [randomUUID(), shop.storeId, shop.family.id],
        );
      await expect(insert()).rejects.toMatchObject({ code: "23514", constraint: "ops_type_check" });
      const entryTypes = await checkValues(t3, "entries", "type");
      expect(await migrate(t3.pool)).toEqual(["0009_reprice.sql"]);
      await insert();
      expect(await checkValues(t3, "entries", "type")).toEqual(entryTypes);
      expect(entryTypes).toEqual(["cost_adjust", "cost_fix", "count", "expire_loss", "opening", "sale", "stock_in", "supplier_return"]);
    } finally {
      await t3.drop();
    }
  });
});
