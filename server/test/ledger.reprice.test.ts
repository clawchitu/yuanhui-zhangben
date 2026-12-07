// H11 改进价（§3.3「改进价的记法」、§4.3 reprice、§5.2「改进价」、§5.6、§6.1、§14 H11）：经 /v1/sync 写库、拒绝原因、权限、撤销交互、同步下发。
// 算法本身的向量在 cost.vectors.test.ts / ledger.vectors.sync.test.ts（contracts/vectors/cost.json 的 cost-28…43）；报表在 reports.test.ts。
import { readFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { resolve } from "node:path";
import fc from "fast-check";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createTestDb, type TestDb } from "./helpers/db.ts";
import { bearer, errorLog, login, makeApp, makeLoginShop, pair, TestClock } from "./helpers/auth.ts";
import { CONTRACTS_DIR } from "./helpers/contract.ts";
import { expectContract, op, pullAll, sync, syncOk, upsertFull } from "./helpers/sync.ts";
import { assertDbLedger as assertDbLedgerIn } from "./helpers/ledger.ts";
import { derivedId } from "../src/ledger/ids.ts";
import { MemLedger } from "../src/ledger/invariants.ts";
import { REPRICE_REASONS } from "../src/ledger/reprice.ts";

let tdb: TestDb;
beforeAll(async () => {
  tdb = await createTestDb();
});
afterAll(() => tdb.drop());

type Op = ReturnType<typeof op>;
const AT = "2026-11-20T01:59:00Z"; // 服务器时钟（TestClock）是 02:00Z = 上海 11-20 10:00
const BARCODE = "6900000000001";

async function setup(o: { demo?: boolean } = {}) {
  const shop = await makeLoginShop(tdb, o);
  const clock = new TestClock();
  const log = errorLog();
  const app = makeApp(tdb, { clock, logStream: log.stream });
  const boss = await login(app, shop.username);
  const sendAs = async (token: string, ...ops: Op[]) => (await syncOk(app, token, { epoch: shop.epoch, ops, pull: false })).results as Array<Record<string, unknown>>;
  const send = (...ops: Op[]) => sendAs(boss.token, ...ops);
  const newProduct = async (extra?: Record<string, unknown>) => {
    const u = upsertFull({ extra });
    await send(u);
    return u.payload.product_id as string;
  };
  const product = (pid: string) => tdb.kysely.selectFrom("products").selectAll().where("store_id", "=", shop.storeId).where("id", "=", pid).executeTakeFirstOrThrow();
  const ver = async (pid: string) => Number((await product(pid)).stock_ver);
  const entries = (pid: string) => tdb.kysely.selectFrom("entries").selectAll().where("store_id", "=", shop.storeId).where("product_id", "=", pid).orderBy("seq").execute();
  /** 改进价：base_ver 取库里现在的版本 */
  const repriceOp = async (pid: string, target: string, unit: number, x: { id?: string; entryId?: string; at?: string; baseVer?: number } = {}) =>
    op("reprice", { entry_id: x.entryId ?? randomUUID(), target_entry_id: target, product_id: pid, unit_cost_fen: unit, base_ver: x.baseVer ?? (await ver(pid)) }, { id: x.id, at: x.at ?? AT });
  const state = async (pid: string) => {
    const p = await product(pid);
    return [p.stock_qty, Number(p.stock_value_fen), p.last_cost_fen === null ? null : Number(p.last_cost_fen)];
  };
  const check = (pid: string) => assertDbLedgerIn(tdb.kysely, shop.storeId, pid);
  const opRow = (id: string) => tdb.kysely.selectFrom("ops").selectAll().where("store_id", "=", shop.storeId).where("id", "=", id).executeTakeFirst();
  return { shop, clock, app, boss, send, sendAs, newProduct, product, ver, entries, repriceOp, state, check, opRow, log };
}
type H = Awaited<ReturnType<typeof setup>>;

const stockIn = (pid: string, n: number, unit: number, x: { at?: string; packQty?: number; expiry?: string } = {}) =>
  op("stock_in", { entry_id: randomUUID(), product_id: pid, barcode: BARCODE, pack_qty: x.packQty ?? 1, pack_count: n, unit_cost_fen: unit, ...(x.expiry ? { expiry_date: x.expiry } : {}) }, { at: x.at ?? AT });
const opening = (pid: string, counted_qty: number, unit?: number, at = AT) =>
  op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty, ...(unit === undefined ? {} : { unit_cost_fen: unit }) }, { at });
const sale = (pid: string, n: number, price = 10000, at = AT) =>
  op("sale_batch", {
    batch_id: randomUUID(),
    paid_total_fen: n * price,
    lines: [{ entry_id: randomUUID(), product_id: pid, barcode: BARCODE, name: "x", unit_name: "个", pack_qty: 1, pack_count: n, unit_price_fen: price }],
  }, { at });
const count = (pid: string, counted_qty: number, base_ver: number, at = AT) => op("count", { entry_id: randomUUID(), product_id: pid, counted_qty, base_qty: 0, base_ver }, { at });
const voidOp = (entry_id: string, at = "2026-11-20T01:59:30Z") => op("void", { target: { entry_id } }, { at });
const eid = (o: Op) => o.payload.entry_id as string;
const saleLine = (o: Op) => (o.payload.lines as Array<{ entry_id: string }>)[0]!.entry_id;
type E = Awaited<ReturnType<H["entries"]>>[number];
const row = (e: E) => [e.type, e.qty_delta, Number(e.amount_fen), Number(e.cogs_fen), Number(e.value_delta_fen), e.unit_cost_fen === null ? null : Number(e.unit_cost_fen)];
const applied = (o: Op) => [{ id: o.id, status: "applied" }];
const invalid = (o: Op, reason: string) => [{ id: o.id, status: "rejected", code: "invalid", reason }];

/** 例一（§5.2 必过向量 cost-28）：新品进 10 个 × 58.00，卖 6 个，把进价改成 85.00 */
async function example(h: H) {
  const pid = await h.newProduct();
  const s = stockIn(pid, 10, 5800);
  const sl = sale(pid, 6);
  await h.send(s, sl);
  const r = await h.repriceOp(pid, eid(s), 8500);
  return { pid, s, sl, r };
}

describe("改进价入账", () => {
  it("例一：新行 + 目标行的冲销行 + cost_adjust + 补记；店里剩的 4 个按 85 算，卖掉 6 个少算的 162 元补记在今天；目标行打撤销；stock_ver + 1、不写 last_count_at", async () => {
    const h = await setup();
    const { pid, s, sl, r } = await example(h);
    expect(await h.state(pid)).toEqual([4, 23200, 5800]);
    const v0 = await h.ver(pid);
    expect(await h.send(r)).toEqual(applied(r));
    const { es, p } = await h.check(pid);
    expect(es.map(row)).toEqual([
      ["stock_in", 10, 58000, 0, 58000, 5800],
      ["sale", -6, 60000, 34800, -34800, null],
      ["stock_in", 10, 85000, 0, 85000, 8500],
      ["stock_in", -10, -58000, 0, -58000, 5800],
      ["cost_adjust", 0, 0, 0, -16200, null],
      ["cost_fix", 0, 0, 16200, 0, null],
    ]);
    const [orig, soldRow, fresh, reversal, adjust, fix] = es as [E, E, E, E, E, E];
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    expect([Number(p.stock_ver), p.last_count_at, p.cost_known]).toEqual([v0 + 1, null, true]);
    // 新行：id 是手机给的，展示字段照抄目标行，flags.reprice 就是修改记录
    expect(fresh).toMatchObject({ id: eid(r), op_id: r.id, reverses_entry_id: null, voided_at: null, barcode: BARCODE, pack_qty: 1, pack_count: 10, name_snapshot: orig.name_snapshot, device_id: h.boss.deviceId });
    expect(fresh.flags).toEqual({ reprice: { of: eid(s), origin: eid(s), old_unit_cost_fen: 5800, first_occurred_at: "2026-11-20T01:59:00.000Z" } });
    // 冲销行：指向目标行，件数取反，单价照抄（§3.3 撤销记法）
    expect(reversal).toMatchObject({ reverses_entry_id: eid(s), op_id: r.id, pack_count: -10, pack_qty: 1, barcode: BARCODE, flags: {} });
    expect([adjust.flags, fix.flags, fix.cost_missing, soldRow.cost_fix_entry_id]).toEqual([{}, { reprice_fix: true }, false, null]);
    // 卖出行一个字不动（过去的成本不改，补记在今天）
    expect([soldRow.id, Number(soldRow.cogs_fen), soldRow.voided_at]).toEqual([saleLine(sl), 34800, null]);
    // 目标行：打撤销（时间 = 服务器收到改价的时间、设备 = 改价的手机），别的不变
    expect([orig.voided_at!.toISOString(), orig.voided_by_device, Number(orig.amount_fen)]).toEqual(["2026-11-20T02:00:00.000Z", h.boss.deviceId, 58000]);
    // 四行的时间都是服务器的现在（不是手机报的 01:59）；seq 连续
    for (const e of [fresh, reversal, adjust, fix]) expect([e.occurred_at.toISOString(), e.op_id]).toEqual(["2026-11-20T02:00:00.000Z", r.id]);
    expect(es.map((e) => Number(e.seq) - Number(es[0]!.seq))).toEqual([0, 1, 2, 3, 4, 5]);
    expect((await h.opRow(r.id))!).toMatchObject({ type: "reprice", status: "applied" });
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  });

  it("幂等：重发三次都是第一次的结果、流水不多；同一个 op id 换了内容 → id_conflict 不应用（I8）", async () => {
    const h = await setup();
    const { pid, r } = await example(h);
    await h.send(r);
    const before = await h.entries(pid);
    for (let i = 0; i < 3; i++) expect(await h.send(r)).toEqual([{ id: r.id, status: "applied", replayed: true }]);
    expect(await h.send({ ...r, payload: { ...r.payload, unit_cost_fen: 9000 } })).toEqual([{ id: r.id, status: "rejected", code: "id_conflict" }]);
    expect(await h.entries(pid)).toEqual(before);
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    await h.app.close();
  });

  it("改低：例二的反方向（85 → 58），货值降、补记是负数；再改回 85：货值、平均进价、累计成本都回到原样（逐分）", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    const s = stockIn(pid, 10, 8500);
    await h.send(s, sale(pid, 6));
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    const r1 = await h.repriceOp(pid, eid(s), 5800);
    expect(await h.send(r1)).toEqual(applied(r1));
    expect(await h.state(pid)).toEqual([4, 23200, 5800]);
    let es = (await h.check(pid)).es;
    expect(es.slice(2).map(row)).toEqual([
      ["stock_in", 10, 58000, 0, 58000, 5800],
      ["stock_in", -10, -85000, 0, -85000, 8500],
      ["cost_adjust", 0, 0, 0, 16200, null],
      ["cost_fix", 0, 0, -16200, 0, null],
    ]);
    // 第二次：目标是第一次的新行；修改记录里的 origin 还是最初那一行
    const stale = await h.repriceOp(pid, eid(s), 8500);
    expect(await h.send(stale)).toEqual(invalid(stale, "target_voided"));
    const r2 = await h.repriceOp(pid, eid(r1), 8500);
    expect(await h.send(r2)).toEqual(applied(r2));
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    es = (await h.check(pid)).es;
    expect(es.find((e) => e.id === eid(r2))!.flags).toEqual({ reprice: { of: eid(r1), origin: eid(s), old_unit_cost_fen: 5800, first_occurred_at: "2026-11-20T01:59:00.000Z" } });
    const sum = (k: "cogs_fen" | "value_delta_fen" | "amount_fen", t?: string) => es.filter((e) => t === undefined || e.type === t).reduce((a, e) => a + Number(e[k]), 0);
    expect([sum("cogs_fen"), sum("value_delta_fen"), sum("amount_fen", "stock_in")]).toEqual([51000, 34000, 85000]);
    await h.app.close();
  });

  it("整箱（一箱 12 个 × 2 箱，改的是每箱的价）；期初（改的是每个的进价）；没卖过的不记补记；改成 0 合法", async () => {
    const h = await setup();
    const a = await h.newProduct();
    const s = stockIn(a, 2, 12000, { packQty: 12 });
    await h.send(s, sale(a, 5));
    const r = await h.repriceOp(a, eid(s), 14400);
    expect(await h.send(r)).toEqual(applied(r));
    // 24 个，每个 5.00 → 6.00；卖了 5 个：剩 19 个 × 6.00 = 114.00，补记 5 × 1.00
    expect(await h.state(a)).toEqual([19, 22800, 1200]);
    const ea = (await h.check(a)).es;
    expect(ea.slice(2).map(row)).toEqual([
      ["stock_in", 24, 28800, 0, 28800, 14400],
      ["stock_in", -24, -24000, 0, -24000, 12000],
      ["cost_adjust", 0, 0, 0, -1000, null],
      ["cost_fix", 0, 0, 1000, 0, null],
    ]);
    expect(ea.slice(2, 4).map((e) => [e.pack_qty, e.pack_count])).toEqual([[12, 2], [12, -2]]);

    const b = await h.newProduct();
    const o = opening(b, 7, 300);
    await h.send(o);
    const rb = await h.repriceOp(b, eid(o), 0);
    expect(await h.send(rb)).toEqual(applied(rb));
    expect(await h.state(b)).toEqual([7, 0, 0]);
    // 没卖过：只有新行和冲销行，差价全在这两行里
    expect((await h.check(b)).es.slice(1).map(row)).toEqual([["opening", 7, 0, 0, 0, 0], ["opening", -7, 0, 0, -2100, 300]]);
    await h.app.close();
  });
});

describe("拒绝（都留档、带 reason、重发同结果、不动账）", () => {
  it("base_ver 过时 → stale 带回最新账面数和版本（别的手机刚卖了一个）；带新版本再交能过", async () => {
    const h = await setup();
    const { pid, s, r } = await example(h);
    const v = await h.ver(pid);
    await h.send(sale(pid, 1));
    const before = await h.entries(pid);
    expect(await h.send(r)).toEqual([{ id: r.id, status: "rejected", code: "stale", current: { stock_qty: 3, stock_ver: v + 1 } }]);
    expect((await h.send(r))[0]).toMatchObject({ code: "stale", replayed: true });
    expect(await h.entries(pid)).toEqual(before);
    const again = await h.repriceOp(pid, eid(s), 8500);
    expect(await h.send(again)).toEqual(applied(again));
    // 卖了 7 个：剩 3 × 85.00，补记 7 × 27.00
    expect(await h.state(pid)).toEqual([3, 25500, 8500]);
    expect(Number((await h.check(pid)).es.at(-1)!.cogs_fen)).toBe(18900);
    await h.app.close();
  });

  it("每种 reason 各一条：商品不存在 / 目标不对 / 已撤销 / 不是最近一次 / 被迟到补偿过 / 超过 35 天 / 和原来一样 / 超上限 / id 被占", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    const other = await h.newProduct();
    const s1 = stockIn(pid, 10, 5800);
    const sl = sale(pid, 2);
    const s2 = stockIn(pid, 5, 6000);
    const so = stockIn(other, 1, 100);
    await h.send(s1, sl, s2, so);
    const cases: Array<[string, Op]> = [
      ["no_product", await h.repriceOp(pid, eid(s2), 7000).then((o) => ({ ...o, payload: { ...o.payload, product_id: randomUUID() } }))],
      ["no_target", await h.repriceOp(pid, randomUUID(), 7000)],
      ["no_target", await h.repriceOp(pid, saleLine(sl), 7000)], // 卖出行
      ["no_target", await h.repriceOp(pid, eid(so), 7000)], // 别的商品的进货
      ["not_latest", await h.repriceOp(pid, eid(s1), 7000)],
      ["same_price", await h.repriceOp(pid, eid(s2), 6000)],
      ["over_limit", await h.repriceOp(pid, eid(s2), 20_000_000)], // 5 件 × 20,000,000 = 100,000,000
      ["id_taken", await h.repriceOp(pid, eid(s2), 7000, { entryId: eid(s1) })],
      ["id_taken", await h.repriceOp(pid, eid(s2), 7000, { entryId: eid(s1).toUpperCase() })],
    ];
    const before = [await h.entries(pid), await h.product(pid)];
    for (const [reason, o] of cases) {
      expect(await h.send(o), reason).toEqual(invalid(o, reason));
      expect((await h.opRow(o.id))!, reason).toMatchObject({ type: "reprice", status: "rejected", reject_code: "invalid" });
      expect(await h.send(o), reason).toEqual([{ ...invalid(o, reason)[0], replayed: true }]);
    }
    expect([await h.entries(pid), await h.product(pid)]).toEqual(before);
    for (const [reason] of cases) expect(REPRICE_REASONS).toContain(reason);

    // 已撤销
    await h.send(voidOp(eid(s2)));
    const tv = await h.repriceOp(pid, eid(s2), 7000);
    expect(await h.send(tv)).toEqual(invalid(tv, "target_voided"));
    // 冲销行不是目标
    const rev = (await h.entries(pid)).find((e) => e.reverses_entry_id === eid(s2))!;
    const nr = await h.repriceOp(pid, rev.id, 7000);
    expect(await h.send(nr)).toEqual(invalid(nr, "no_target"));
    // 撤销了后一次，目标回落到前一次：能改
    const ok = await h.repriceOp(pid, eid(s1), 7000);
    expect(await h.send(ok)).toEqual(applied(ok));
    await h.check(pid);
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  });

  it("没填进价的期初不是目标（no_target）；商品没有任何带进价的进货 → no_target", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    const o = opening(pid, 5);
    await h.send(o);
    const r = await h.repriceOp(pid, eid(o), 100);
    expect(await h.send(r)).toEqual(invalid(r, "no_target"));
    await h.app.close();
  });

  it("超过 35 天（和手机本地窗口同一条线）：第 35 天还能改，过了不行；改过一次以后按最初那次算，不能靠再改一次续期", async () => {
    const h = await setup();
    const [a, b] = [await h.newProduct(), await h.newProduct()];
    // 服务器现在是上海 11-20 10:00，窗口（含今天共 35 天）从 10-17 00:00（上海）起
    const sa = stockIn(a, 1, 100, { at: "2026-10-16T15:59:59Z" });
    const sb = stockIn(b, 1, 100, { at: "2026-10-16T16:00:00Z" });
    await h.send(sa, sb);
    const ra = await h.repriceOp(a, eid(sa), 200);
    const rb = await h.repriceOp(b, eid(sb), 200);
    expect(await h.send(ra, rb)).toEqual([...invalid(ra, "too_old"), ...applied(rb)]);
    h.clock.advance(86_400_000);
    const rb2 = await h.repriceOp(b, eid(rb), 300, { at: "2026-11-21T01:59:00Z" });
    expect(await h.send(rb2)).toEqual(invalid(rb2, "too_old"));
    expect(await h.state(b)).toEqual([1, 200, 200]);
    await h.app.close();
  });

  it("被迟到补偿过的进货（那次的价没进货值，§5.6 第 4 条）→ late_compensated", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    await h.send(opening(pid, 5, 100, "2026-11-20T01:00:00Z"));
    await h.send(count(pid, 5, await h.ver(pid), "2026-11-20T01:30:00Z"));
    const s = stockIn(pid, 3, 200, { at: "2026-11-20T01:10:00Z" });
    await h.send(s);
    expect((await h.entries(pid)).some((e) => (e.flags as Record<string, unknown>).late_before_count === true)).toBe(true);
    const r = await h.repriceOp(pid, eid(s), 300);
    expect(await h.send(r)).toEqual(invalid(r, "late_compensated"));
    await h.app.close();
  });

  it("服务器派生的流水 id（冲销行 / cost_adjust / 补记行）事先被占 → rejected invalid（id_taken），不是 500；整个 op 回滚", async () => {
    for (const k of [1, 2, 3]) {
      const h = await setup();
      const { pid, s } = await example(h);
      const other = await h.newProduct();
      const id = randomUUID();
      const last = Number((await tdb.kysely.selectFrom("entries").select((eb) => eb.fn.max("seq").as("m")).where("store_id", "=", h.shop.storeId).executeTakeFirstOrThrow()).m);
      // 占位这笔进货落在 last+1，改价的四行落在 last+2 … last+5
      const squat = op("stock_in", { entry_id: derivedId(h.shop.storeId, "entry", id, String(last + 2 + k)), product_id: other, barcode: BARCODE, pack_qty: 1, pack_count: 1, unit_cost_fen: 1 }, { at: AT });
      expect(await h.send(squat)).toEqual(applied(squat));
      const before = [await h.entries(pid), await h.product(pid)];
      const r = await h.repriceOp(pid, eid(s), 8500, { id });
      expect(await h.send(r), `第 ${k} 条派生行`).toEqual(invalid(r, "id_taken"));
      expect(await h.send(r)).toEqual([{ ...invalid(r, "id_taken")[0], replayed: true }]);
      expect([await h.entries(pid), await h.product(pid)]).toEqual(before);
      expect(h.log.lines).toEqual([]);
      await h.app.close();
    }
  });

  it("urn:uuid: 前缀的 id（schema 放行、Postgres 不认）：三个 id 字段都是 rejected invalid 带 reason，不是 500", async () => {
    const h = await setup();
    const { pid, s } = await example(h);
    const urn = (x: string) => `urn:uuid:${x}`;
    const base = await h.repriceOp(pid, eid(s), 8500);
    const cases: Array<[string, Op]> = [
      ["id_taken", { ...base, id: randomUUID(), payload: { ...base.payload, entry_id: urn(randomUUID()) } }],
      ["no_target", { ...base, id: randomUUID(), payload: { ...base.payload, target_entry_id: urn(eid(s)) } }],
      ["no_product", { ...base, id: randomUUID(), payload: { ...base.payload, product_id: urn(pid) } }],
    ];
    for (const [reason, o] of cases) {
      const r = await sync(h.app, h.boss.token, { epoch: h.shop.epoch, ops: [o], pull: false });
      expect([r.status, r.body.results], reason).toEqual([200, invalid(o, reason)]);
    }
    expect(await h.state(pid)).toEqual([4, 23200, 5800]);
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  });

  it("payload 不合 schema（缺 base_ver、负数、小数、超上限、多余字段）→ rejected invalid，不带 reason，不动账", async () => {
    const h = await setup();
    const { pid, s } = await example(h);
    const base = await h.repriceOp(pid, eid(s), 8500);
    const { base_ver: _b, ...noVer } = base.payload;
    const bads = [noVer, { ...base.payload, unit_cost_fen: -1 }, { ...base.payload, unit_cost_fen: 85.5 }, { ...base.payload, unit_cost_fen: 100_000_000 }, { ...base.payload, pack_count: 3 }].map((payload) => ({ ...base, id: randomUUID(), payload }));
    expect(await h.send(...bads)).toEqual(bads.map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    expect(await h.state(pid)).toEqual([4, 23200, 5800]);
    await h.app.close();
  });

  it("contracts/vectors/limits.json 的改进价向量逐条：ok 的入账，invalid 的拒掉", async () => {
    const all = JSON.parse(readFileSync(resolve(CONTRACTS_DIR, "vectors/limits.json"), "utf8")).cases as Array<{ id: string; op_type: string; fields: { pack_count?: number; unit_cost_fen: number }; expected: string }>;
    const cases = all.filter((c) => c.op_type === "reprice");
    expect(cases.length).toBeGreaterThanOrEqual(6);
    const h = await setup();
    for (const c of cases) {
      const pid = await h.newProduct();
      const t = c.fields.pack_count === undefined ? opening(pid, 1, 100) : stockIn(pid, c.fields.pack_count, 100);
      await h.send(t);
      const r = await h.repriceOp(pid, eid(t), c.fields.unit_cost_fen);
      const res = (await h.send(r))[0]!;
      expect(res.status, c.id).toBe(c.expected === "ok" ? "applied" : "rejected");
      if (c.expected !== "ok") expect(res.code, c.id).toBe("invalid");
      await h.check(pid);
    }
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  });
});

describe("权限（§6.1：只有家用能改；审核号在演示店可以）", () => {
  it("收银员 → forbidden，不动账；另一台家用机能改", async () => {
    const h = await setup();
    const { pid, s } = await example(h);
    const cashier = await pair(h.app, h.boss.token, "cashier", "收银");
    const family = await pair(h.app, h.boss.token, "family", "家里");
    const r = await h.repriceOp(pid, eid(s), 8500);
    expect(await h.sendAs(cashier.token, r)).toEqual([{ id: r.id, status: "rejected", code: "forbidden" }]);
    expect(await h.state(pid)).toEqual([4, 23200, 5800]);
    const r2 = await h.repriceOp(pid, eid(s), 8500);
    expect(await h.sendAs(family.token, r2)).toEqual(applied(r2));
    expect((await h.entries(pid)).find((e) => e.id === eid(r2))!.device_id).toBe(family.deviceId);
    await h.app.close();
  });

  it("审核号在演示店能改", async () => {
    const h = await setup({ demo: true });
    expect((await tdb.kysely.selectFrom("accounts").select("kind").where("id", "=", h.shop.accountId).executeTakeFirstOrThrow()).kind).toBe("review");
    const { pid, r } = await example(h);
    expect(await h.send(r)).toEqual(applied(r));
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    await h.app.close();
  });

  it("串店：拿别家店的商品 / 流水 id 来改 → no_product / no_target，别家的账一个字不动", async () => {
    const mine = await setup();
    const theirs = await setup();
    const t = await example(theirs);
    const before = [await theirs.entries(t.pid), await theirs.product(t.pid)];
    const a = op("reprice", { entry_id: randomUUID(), target_entry_id: eid(t.s), product_id: t.pid, unit_cost_fen: 1, base_ver: await theirs.ver(t.pid) }, { at: AT });
    expect(await mine.send(a)).toEqual(invalid(a, "no_product"));
    const m = await example(mine);
    const b = await mine.repriceOp(m.pid, eid(t.s), 1);
    expect(await mine.send(b)).toEqual(invalid(b, "no_target"));
    expect([await theirs.entries(t.pid), await theirs.product(t.pid)]).toEqual(before);
    await mine.app.close();
    await theirs.app.close();
  });

  it("被踢的家用机补传的改价：held 不入账；家用点「记上」才改，行记在被踢的那台上；暂存期间账动过 → 记上是 409，不改", async () => {
    const h = await setup();
    const a = await example(h);
    const b = await example(h);
    const phone = await pair(h.app, h.boss.token, "family", "旧手机");
    expect((await h.app.inject({ method: "POST", url: `/v1/devices/${phone.deviceId}/revoke`, headers: bearer(h.boss.token) })).statusCode).toBe(204);
    h.clock.advance(3600_000);
    const ra = await h.repriceOp(a.pid, eid(a.s), 8500);
    const rb = await h.repriceOp(b.pid, eid(b.s), 8500);
    expect(await h.sendAs(phone.token, ra, rb)).toEqual([ra, rb].map((o) => ({ id: o.id, status: "held" })));
    expect(await h.state(a.pid)).toEqual([4, 23200, 5800]);
    const list = (await h.app.inject({ method: "GET", url: "/v1/held-ops", headers: bearer(h.boss.token) })).json().held as Array<Record<string, unknown>>;
    for (const x of list) await expectContract("HeldOp", x);
    expect(list.map((x) => [x.type, x.can_accept])).toEqual([["reprice", true], ["reprice", true]]);
    // 0.1.0 的家用机（HeldAPI.swift）：type 按字符串解、payload 原样存（只有字符串和整数），键和以前一样 → 列得出来，能点「记上 / 不要」
    for (const x of list) {
      expect(Object.keys(x).sort()).toEqual(["can_accept", "device_id", "device_label", "device_role", "id", "occurred_at", "payload", "type"]);
      for (const v of Object.values(x.payload as Record<string, unknown>)) expect(typeof v === "string" || Number.isSafeInteger(v)).toBe(true);
    }
    const res = (id: string) => h.app.inject({ method: "POST", url: `/v1/held-ops/${id}/resolve`, headers: bearer(h.boss.token), payload: { action: "accept" } });
    const ok = await res(ra.id);
    expect([ok.statusCode, ok.json().status]).toEqual([200, "applied"]);
    expect(await h.state(a.pid)).toEqual([4, 34000, 8500]);
    const fresh = (await h.check(a.pid)).es.find((e) => e.id === eid(ra))!;
    expect([fresh.device_id, (fresh.flags as Record<string, unknown>).late_from_revoked]).toEqual([phone.deviceId, true]);
    // b：暂存期间又卖了一个，版本对不上
    await h.send(sale(b.pid, 1, 10000, "2026-11-20T02:30:00Z"));
    const no = await res(rb.id);
    expect(no.statusCode, no.body).toBe(409);
    expect(await h.state(b.pid)).toEqual([3, 17400, 5800]);
    await h.app.close();
  });
});

describe("和别的功能的交互", () => {
  it("手机时钟慢了一个多月：改价的行照样记在服务器的今天，上个月的流水一行不多", async () => {
    const h = await setup();
    const { pid, s } = await example(h);
    const r = await h.repriceOp(pid, eid(s), 8500, { at: "2026-10-10T03:00:00Z" });
    expect(await h.send(r)).toEqual(applied(r));
    const es = (await h.check(pid)).es;
    expect(es.slice(2).map((e) => e.occurred_at.toISOString())).toEqual(Array(4).fill("2026-11-20T02:00:00.000Z"));
    expect(es[0]!.voided_at!.toISOString()).toBe("2026-11-20T02:00:00.000Z");
    expect((await h.opRow(r.id))!.occurred_at.toISOString()).toBe("2026-10-10T03:00:00.000Z");
    await h.app.close();
  });

  it("手机时钟偏慢（occurred_at 早于最近一次盘点）：改价照常生效，不被迟到补偿抵消，也不改 last_count_at", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    const s = stockIn(pid, 10, 5800, { at: "2026-11-20T01:00:00Z" });
    await h.send(s, sale(pid, 6, 10000, "2026-11-20T01:05:00Z"));
    await h.send(count(pid, 4, await h.ver(pid), "2026-11-20T01:30:00Z"));
    const lc = (await h.product(pid)).last_count_at;
    const r = await h.repriceOp(pid, eid(s), 8500, { at: "2026-11-20T01:20:00Z" });
    expect(await h.send(r)).toEqual(applied(r));
    expect(await h.state(pid)).toEqual([4, 34000, 8500]);
    const { es, p } = await h.check(pid);
    expect(es.some((e) => (e.flags as Record<string, unknown>).late_before_count === true)).toBe(false);
    expect(p.last_count_at).toEqual(lc);
    await h.app.close();
  });

  it("保质期批次：不关不建，来源改指到新行（rev 前进、下发）；撤销新行照常关批次", async () => {
    const h = await setup();
    const pid = await h.newProduct({ track_expiry: true });
    const s = stockIn(pid, 10, 5800, { expiry: "2027-03-01" });
    await h.send(s, sale(pid, 6));
    const lots = () => tdb.kysely.selectFrom("stock_lots").selectAll().where("store_id", "=", h.shop.storeId).where("product_id", "=", pid).execute();
    const [l0] = await lots();
    expect([l0!.source_entry_id, l0!.qty_left]).toEqual([eid(s), 4]);
    const r = await h.repriceOp(pid, eid(s), 8500);
    await h.send(r);
    const [l1, ...rest] = await lots();
    expect(rest).toEqual([]);
    expect([l1!.id, l1!.source_entry_id, l1!.qty_in, l1!.qty_left, l1!.closed_at, String(l1!.expiry_date)]).toEqual([l0!.id, eid(r), 10, 4, null, String(l0!.expiry_date)]);
    expect(Number(l1!.rev)).toBeGreaterThan(Number(l0!.rev));
    // 新行和冲销行照抄到期日
    expect((await h.entries(pid)).slice(2, 4).map((e) => String(e.expiry_date))).toEqual([String(l0!.expiry_date), String(l0!.expiry_date)]);
    const replica = await pullAll(h.app, h.boss.token, h.shop.epoch);
    expect(replica.lots.get(l0!.id)).toMatchObject({ source_entry_id: eid(r), qty_left: 4 });
    const v = voidOp(eid(r));
    expect(await h.send(v)).toEqual(applied(v));
    expect((await lots()).map((l) => [l.closed_reason, l.closed_at !== null])).toEqual([["voided", true]]);
    await h.check(pid);
    await h.app.close();
  });

  it("撤销：被取代的原行再撤是无操作；改价自动生成的三行（冲销行 / cost_adjust / 补记）不能撤；新行能撤，撤完目标回落到更早那次", async () => {
    const h = await setup();
    const pid = await h.newProduct();
    const s0 = stockIn(pid, 5, 5000);
    const s = stockIn(pid, 10, 5800);
    const sl = sale(pid, 6);
    await h.send(s0, s, sl);
    // 进第二次时店里有 5 个 × 50：每个货的差价 = 10 × 27 / 15 = 18
    const r = await h.repriceOp(pid, eid(s), 8500);
    await h.send(r);
    expect(await h.state(pid)).toEqual([9, 66000, 8500]);
    const es = (await h.check(pid)).es;
    const [, , , fresh, reversal, adjust, fix] = es as E[];
    expect([adjust!.type, Number(adjust!.value_delta_fen), fix!.type, Number(fix!.cogs_fen)]).toEqual(["cost_adjust", -10800, "cost_fix", 10800]);
    const n = es.length;
    // 原行：已撤销，再撤无操作
    const v0 = voidOp(eid(s));
    expect(await h.send(v0)).toEqual(applied(v0));
    expect((await h.entries(pid)).length).toBe(n);
    for (const e of [reversal!, adjust!, fix!]) {
      const v = voidOp(e.id);
      expect(await h.send(v), e.type).toEqual([{ id: v.id, status: "rejected", code: "invalid" }]);
    }
    expect(await h.state(pid)).toEqual([9, 66000, 8500]);
    // 撤新行：照撤销进货的老规矩记一行冲销；改价当天记的 cost_adjust / 补记不冲（§5.2 已知误差）
    const v = voidOp(fresh!.id);
    expect(await h.send(v)).toEqual(applied(v));
    const after = (await h.check(pid)).es;
    // 冲销行 + 库存变负后按 v = q × c 归位的 cost_adjust（撤销进货的老规矩）
    expect(after.slice(n).map((e) => [...row(e).slice(0, 3), e.reverses_entry_id])).toEqual([["stock_in", -10, -85000, eid(r)], ["cost_adjust", 0, 0, null]]);
    expect(await h.state(pid)).toEqual([-1, -8500, 8500]);
    expect((await h.product(pid)).stock_qty).toBe(-1);
    // 目标回落到第一次进货
    const bad = await h.repriceOp(pid, eid(r), 6000);
    expect(await h.send(bad)).toEqual(invalid(bad, "target_voided"));
    const r0 = await h.repriceOp(pid, eid(s0), 6000);
    expect(await h.send(r0)).toEqual(applied(r0));
    await h.check(pid);
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  });

  it("改价之后撤销之前的卖出：照老规矩按卖出行自己的成本回架，补记不冲；不变式照旧成立；之后还能再改", async () => {
    const h = await setup();
    const { pid, sl, r } = await example(h);
    await h.send(r);
    const v = voidOp(saleLine(sl));
    expect(await h.send(v)).toEqual(applied(v));
    // 4 个 340.00 + 回架 6 个 × 58.00 = 688.00；补记的 162.00 留在成本里（方案 1.4 的已知小误差）
    expect(await h.state(pid)).toEqual([10, 68800, 8500]);
    const es = (await h.check(pid)).es;
    expect(es.reduce((a, e) => a + Number(e.cogs_fen), 0)).toBe(16200);
    const r2 = await h.repriceOp(pid, eid(r), 5800);
    expect(await h.send(r2)).toEqual(applied(r2));
    await h.check(pid);
    await h.app.close();
  });
});

const OLD_ENTRY_TYPES = ["sale", "stock_in", "opening", "count", "cost_adjust", "cost_fix", "expire_loss", "supplier_return"];
const OLD_FLAG_KEYS = ["late_before_count", "late_from_revoked", "voided_by_revoked", "offline_over_24h"];

describe("同步下发（旧版 0.1.0 能照常解码）", () => {
  it("家用机拉到：新行、冲销行、cost_adjust、补记、原行的撤销标记、商品的新货值和进价；响应里所有 entries.type 都在旧版枚举内；flags 只多了旧版会忽略的键", async () => {
    const h = await setup();
    const { pid, s, r } = await example(h);
    const replica = await pullAll(h.app, h.boss.token, h.shop.epoch);
    const cursors = { ...replica.cursors };
    await h.send(r);
    const body = await syncOk(h.app, h.boss.token, { epoch: h.shop.epoch, cursors });
    const es = body.changes.entries as Array<Record<string, any>>;
    expect(es.map((e) => e.type).sort()).toEqual(["cost_adjust", "cost_fix", "stock_in", "stock_in", "stock_in"]);
    for (const e of es) expect(OLD_ENTRY_TYPES).toContain(e.type);
    expect(es.find((e) => e.id === eid(s))!.voided_at).toBe("2026-11-20T02:00:00.000Z");
    expect(es.find((e) => e.id === eid(r))).toMatchObject({ unit_cost_fen: 8500, amount_fen: 85000, pack_count: 10, flags: { reprice: { of: eid(s), origin: eid(s), old_unit_cost_fen: 5800 } } });
    expect(es.find((e) => e.type === "cost_fix")).toMatchObject({ cogs_fen: 16200, value_delta_fen: 0, flags: { reprice_fix: true } });
    const p = (body.changes.products as Array<Record<string, any>>).find((x) => x.id === pid)!;
    expect([p.private.stock_qty, p.private.stock_value_fen, p.private.last_cost_fen]).toEqual([4, 34000, 8500]);
    // 旧版的 Flags 结构只认四个可选 Bool 键，别的键忽略：新键的值不是这四个名字，旧键的类型没变
    for (const e of es) for (const [k, v] of Object.entries(e.flags as Record<string, unknown>)) expect(OLD_FLAG_KEYS.includes(k) ? typeof v : "new").toMatch(/boolean|new/);
    // 整店从头拉一遍也一样
    const full = await pullAll(h.app, h.boss.token, h.shop.epoch);
    for (const e of full.entries.values()) expect(OLD_ENTRY_TYPES).toContain(e.type);
    expect(full.products.get(pid)).toMatchObject({ private: { stock_qty: 4, stock_value_fen: 34000, last_cost_fen: 8500 } });
    await h.app.close();
  });

  it("收银员：拿不到进货和成本的行，也看不到货值和进价（裁剪照旧）", async () => {
    const h = await setup();
    const { pid, r } = await example(h);
    await h.send(r);
    const cashier = await pair(h.app, h.boss.token, "cashier", "收银");
    const replica = await pullAll(h.app, cashier.token, h.shop.epoch);
    for (const e of replica.entries.values()) expect(e.type).toBe("sale");
    const text = JSON.stringify([...replica.entries.values(), replica.products.get(pid)]);
    for (const k of ["unit_cost_fen", "cogs_fen", "value_delta_fen", "stock_value_fen", "last_cost_fen", "reprice"]) expect(text, k).not.toContain(k);
    await h.app.close();
  });
});

describe("库里的结果 = 内存参考实现（MemLedger）", () => {
  it("随机的进货 / 卖出 / 改价 / 撤销序列：每一步两边的数量、货值、进价一致，被拒的两边都拒；不变式逐步成立；平均进价不为负", async () => {
    const stepArb = fc.oneof(
      { weight: 3, arbitrary: fc.record({ k: fc.constant("in" as const), n: fc.integer({ min: 1, max: 12 }), unit: fc.integer({ min: 0, max: 9999 }) }) },
      { weight: 4, arbitrary: fc.record({ k: fc.constant("sale" as const), n: fc.integer({ min: 1, max: 9 }) }) },
      { weight: 4, arbitrary: fc.record({ k: fc.constant("reprice" as const), unit: fc.integer({ min: 0, max: 9999 }), pick: fc.nat(3) }) },
      { weight: 2, arbitrary: fc.record({ k: fc.constant("void" as const), pick: fc.nat(50) }) },
      { weight: 1, arbitrary: fc.record({ k: fc.constant("open" as const), n: fc.integer({ min: 0, max: 12 }), unit: fc.integer({ min: 0, max: 9999 }) }) },
    );
    const h = await setup();
    let repriced = 0;
    let refused = 0;
    await fc.assert(
      fc.asyncProperty(fc.array(stepArb, { minLength: 3, maxLength: 14 }), async (steps) => {
        const pid = await h.newProduct();
        const mem = new MemLedger({ q: 0n, v: 0n, c: null, k: false });
        /** 每一步的主流水 id（库里）↔ MemLedger 的行号 */
        const mains: Array<{ id: string; step: number; kind: string }> = [];
        let opened = false;
        for (const st of steps) {
          const first = !opened;
          opened = true;
          if (st.k === "open" && !first) continue;
          let o: Op;
          let act: Parameters<MemLedger["apply"]>[0];
          if (st.k === "in") {
            o = stockIn(pid, st.n, st.unit);
            act = { type: "stock_in", pack_qty: 1n, pack_count: BigInt(st.n), unit_cost_fen: BigInt(st.unit) };
          } else if (st.k === "sale") {
            o = sale(pid, st.n, 10000);
            act = { type: "sale", pack_qty: 1n, pack_count: BigInt(st.n), amount_fen: BigInt(st.n * 10000), list_amount_fen: BigInt(st.n * 10000) };
          } else if (st.k === "open") {
            o = opening(pid, st.n, st.unit);
            act = { type: "opening", counted_qty: BigInt(st.n), unit_cost_fen: BigInt(st.unit) };
          } else if (st.k === "void") {
            if (mains.length === 0) continue;
            const m = mains[st.pick % mains.length]!;
            o = voidOp(m.id);
            act = { type: "void", target: m.step };
          } else {
            const priced = mains.filter((m) => m.kind !== "sale");
            if (priced.length === 0) continue;
            // 多半挑最近那一条（能改），偶尔挑更早的（应当被拒）
            const m = priced[Math.max(0, priced.length - 1 - (st.pick === 3 ? 1 : 0))]!;
            o = await h.repriceOp(pid, m.id, st.unit);
            act = { type: "reprice", target: m.step, unit_cost_fen: BigInt(st.unit) };
          }
          let memOk = true;
          let stepNo = -1;
          try {
            stepNo = mem.apply(act)[0] ?? -1;
          } catch {
            memOk = false;
          }
          const res = (await h.send(o))[0]!;
          expect(res.status === "applied", `${JSON.stringify(st)} → ${JSON.stringify(res)}（内存：${memOk}）`).toBe(memOk);
          if (st.k === "reprice") res.status === "applied" ? repriced++ : refused++;
          if (res.status === "applied" && st.k !== "void") mains.push({ id: st.k === "sale" ? saleLine(o) : eid(o), step: stepNo, kind: st.k });
          const { p } = await h.check(pid);
          expect([BigInt(p.stock_qty), BigInt(p.stock_value_fen), p.last_cost_fen === null ? null : BigInt(p.last_cost_fen), p.cost_known]).toEqual([mem.state.q, mem.state.v, mem.state.c, mem.state.k]);
          if (p.stock_qty > 0) expect(Number(p.stock_value_fen)).toBeGreaterThanOrEqual(0);
        }
      }),
      { numRuns: 40 },
    );
    expect(repriced).toBeGreaterThan(20);
    expect(refused).toBeGreaterThan(0);
    expect(h.log.lines).toEqual([]);
    await h.app.close();
  }, 120_000);
});
