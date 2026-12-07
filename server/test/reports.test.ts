// S07 报表与查询接口（§5.3、§7、设计稿 09 / 10 / 07a / 07c）。全部经 /v1/sync 写库，再调真实 HTTP 接口，响应按 openapi 校验。
import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createTestDb, type TestDb } from "./helpers/db.ts";
import { TestClock, bearer, login, makeApp, makeLoginShop, pair } from "./helpers/auth.ts";
import { Replica, expectContract, op, pullAll, upsertFull, upsertQuick } from "./helpers/sync.ts";
import { RECON_KEYS, SH, allEntries, allRedeems, expectMonthMatches, recompute, redeemOp, saleOp, shopIO, stockInOp, voidOp } from "./helpers/reports.ts";

let tdb: TestDb;
beforeAll(async () => {
  tdb = await createTestDb();
});
afterAll(() => tdb.drop());

/** 设计稿 10 的时刻：2026-11-20 19:48（上海） */
const NOW = Date.parse("2026-11-20T11:48:00Z");

async function setup(now = NOW) {
  const shop = await makeLoginShop(tdb);
  const clock = new TestClock(now);
  const app = makeApp(tdb, { clock });
  const boss = await login(app, shop.username);
  const io = shopIO(app, boss.token, shop.epoch);
  const product = async (o: { price: number; name: string; extra?: Record<string, unknown> }) => {
    const u = upsertFull({ price: o.price, name: o.name, extra: o.extra });
    await io.send(u);
    return u.payload.product_id as string;
  };
  return { shop, clock, app, boss, ...io, product };
}
const prod = (storeId: string, id: string) => tdb.kysely.selectFrom("products").selectAll().where("store_id", "=", storeId).where("id", "=", id).executeTakeFirstOrThrow();
const lotOf = (storeId: string, pid: string, expiry: string) =>
  tdb.kysely.selectFrom("stock_lots").selectAll().where("store_id", "=", storeId).where("product_id", "=", pid).where("expiry_date", "=", expiry).executeTakeFirstOrThrow();
const storeValue = async (storeId: string) =>
  (await tdb.kysely.selectFrom("products").select("stock_value_fen").where("store_id", "=", storeId).execute()).reduce((s, p) => s + Number(p.stock_value_fen), 0);

/**
 * 设计稿 10 的夹具（单位：分）。
 * 10 月：中华 进 4100 @500、卖 100 @650；农夫山泉（管保质期）进 5675 @100（批次 A，11-05 到期）；红牛 期初 2 个没填进价（货值 0）。
 *   → 11 月初货值 = 2,050,000 − 50,000 + 567,500 = 2,567,500（¥25,675）。
 * 11 月：进货 中华 2000 @500、农夫 58（批次 B，11-12 到期）+ 160（批次 C，11-18）+ 5702（批次 D）@100 = 1,592,000（¥15,920）；
 *   1–20 日每天两笔卖出（中华 140 @600 + 农夫 125 @150 优惠 2 元 / 最后一天 8 元；农夫 74 @200，最后一天 133 和 73），
 *   卖出合计 中华 2800、农夫 3987 → 进价 1,400,000 + 398,700 = 1,798,700（¥17,987），实收 2,347,400（¥23,474），优惠 4,600；
 *   11-05 多卖中华 10 个、11-06 撤销（跨天、同月）；11-10 卖农夫 5 个当场撤销；
 *   11-13 扔掉批次 B 58 个（¥58）；11-18 批次 C 退供货商 160 个（¥160）；11-19 晚盘点农夫少 128 个（¥128）。
 *   → 现在货值 = 中华 3200 × 500 + 农夫 7262 × 100 = 2,326,200（¥23,262）。
 */
async function design10() {
  const s = await setup();
  const zh = await s.product({ price: 600, name: "中华（硬）" });
  const nf = await s.product({ price: 150, name: "农夫山泉 550ml", extra: { track_expiry: true } });
  const rb = await s.product({ price: 600, name: "红牛 250ml" });
  await s.send(stockInOp(zh, 4100, 500, SH("2026-10-05T10:00:00")), stockInOp(nf, 5675, 100, SH("2026-10-05T10:05:00"), "2026-11-05"));
  await s.send(op("opening", { entry_id: randomUUID(), product_id: rb, counted_qty: 2 }, { at: SH("2026-10-06T10:00:00") }));
  await s.send(saleOp([{ pid: zh, n: 100, price: 650 }], SH("2026-10-20T15:00:00")).op);
  await s.send(
    stockInOp(zh, 2000, 500, SH("2026-11-01T09:00:00")),
    stockInOp(nf, 58, 100, SH("2026-11-01T09:05:00"), "2026-11-12"),
    stockInOp(nf, 160, 100, SH("2026-11-01T09:10:00"), "2026-11-18"),
    stockInOp(nf, 5702, 100, SH("2026-11-01T09:15:00"), "2027-06-30"),
  );
  const batches: Array<{ day: string; b1: ReturnType<typeof saleOp>; b2: ReturnType<typeof saleOp> }> = [];
  let extra!: ReturnType<typeof saleOp>;
  for (let d = 1; d <= 20; d++) {
    const day = `2026-11-${String(d).padStart(2, "0")}`;
    const last = d === 20;
    const b1 = saleOp([{ pid: zh, n: 140, price: 600 }, { pid: nf, n: last ? 133 : 125, price: 150 }], SH(`${day}T12:00:00`), last ? 800 : 200);
    const b2 = saleOp([{ pid: nf, n: last ? 73 : 74, price: 200 }], SH(`${day}T12:30:00`));
    await s.send(b1.op, b2.op);
    batches.push({ day, b1, b2 });
    if (d === 5) {
      extra = saleOp([{ pid: zh, n: 10, price: 600 }], SH("2026-11-05T15:00:00"));
      await s.send(extra.op);
    }
    if (d === 6) await s.send(voidOp({ entry_id: extra.entryIds[0]! }, SH("2026-11-06T09:00:00")));
    if (d === 10) {
      const x = saleOp([{ pid: nf, n: 5, price: 150 }], SH("2026-11-10T15:00:00"));
      await s.send(x.op, voidOp({ batch_id: x.batch_id }, SH("2026-11-10T15:05:00")));
    }
    if (d === 13) {
      const B = await lotOf(s.shop.storeId, nf, "2026-11-12");
      await s.send(op("expiry_dispose", { lot_id: B.id, handle_ver: B.handle_ver, actual_qty: 58, action: "discard", entry_id: randomUUID() }, { at: SH("2026-11-13T10:00:00") }));
    }
    if (d === 18) {
      const C = await lotOf(s.shop.storeId, nf, "2026-11-18");
      await s.send(op("expiry_dispose", { lot_id: C.id, handle_ver: C.handle_ver, actual_qty: 160, action: "return", entry_id: randomUUID() }, { at: SH("2026-11-18T10:00:00") }));
    }
    if (d === 19) {
      const p = await prod(s.shop.storeId, nf);
      await s.send(op("count", { entry_id: randomUUID(), product_id: nf, counted_qty: p.stock_qty - 128, base_qty: p.stock_qty, base_ver: Number(p.stock_ver) }, { at: SH("2026-11-19T20:00:00") }));
    }
  }
  return { ...s, zh, nf, rb, batches, extra };
}

describe("设计稿 10 的夹具", () => {
  it("本月的账逐分复现：卖了 23,474、赚了 5,487、月初 + 进货 41,595、卖掉的进价 17,987、盘点少 128、过期 58、退货 160、现在货值 23,262", async () => {
    const f = await design10();
    const m = await f.get("/v1/reports/month?month=2026-11", "ReportMonth");
    expect(m).toMatchObject({ month: "2026-11", sold_fen: 2_347_400, profit_fen: 548_700, discount_fen: 4_600, expire_loss_fen: 5_800, stock_value_end_fen: 2_326_200, cost_missing_count: 0, loss_cost_missing_count: 0 });
    expect(m.reconciliation).toEqual({
      stock_value_start_fen: 2_567_500,
      rows: [
        { key: "stock_in", amount_fen: 1_592_000, cost_missing_count: 0 },
        { key: "sale", amount_fen: -1_798_700, cost_missing_count: 0 },
        { key: "count", amount_fen: -12_800, cost_missing_count: 0 },
        { key: "expire_loss", amount_fen: -5_800, cost_missing_count: 0 },
        { key: "supplier_return", amount_fen: -16_000, cost_missing_count: 0 },
      ],
      stock_value_end_fen: 2_326_200,
    });
    // 设计稿上的写法：月初 + 本月进货 = 41,595；减四行 = 23,262；进货花了 15,920
    const r = m.reconciliation;
    expect(r.stock_value_start_fen + r.rows[0].amount_fen).toBe(4_159_500);
    expect(4_159_500 - 1_798_700 - 12_800 - 5_800 - 16_000).toBe(2_326_200);
    // 现在货值 = 全部商品投影的货值之和（I2），赚了 = 卖了 − 卖掉的进价
    expect(await storeValue(f.shop.storeId)).toBe(2_326_200);
    expect(m.sold_fen + r.rows[1].amount_fen).toBe(m.profit_fen);
    // 每日柱状图：1–20 日，5 日多卖 6,000、6 日撤销 −6,000、10 日当场撤销相抵
    expect(m.daily).toHaveLength(20);
    const daily = Object.fromEntries(m.daily.map((d: any) => [d.date, d.sold_fen]));
    expect([daily["2026-11-01"], daily["2026-11-05"], daily["2026-11-06"], daily["2026-11-10"], daily["2026-11-20"]]).toEqual([117_350, 123_350, 111_350, 117_350, 117_750]);
    expect(m.daily.reduce((s: number, d: any) => s + d.sold_fen, 0)).toBe(m.sold_fen);
    expect(m.daily.reduce((s: number, d: any) => s + d.profit_fen, 0)).toBe(m.profit_fen);
    // 与独立重算一致
    expectMonthMatches(m, recompute(await allEntries(tdb, f.shop.storeId), "2026-11"));

    // 10 月：月初 0，进货 2,617,500，卖出 −50,000，期初（红牛没填进价）为 0 不显示
    const oct = await f.get("/v1/reports/month?month=2026-10", "ReportMonth");
    expect([oct.sold_fen, oct.profit_fen, oct.reconciliation.stock_value_start_fen, oct.stock_value_end_fen, oct.reconciliation.rows.length, oct.daily.length]).toEqual([65_000, 15_000, 0, 2_567_500, 5, 31]);
    // 没带参数 = 本月
    expect(await f.get("/v1/reports/month")).toEqual(m);
    await f.app.close();
  });

  it("今天的账（09）：卖了、赚了、优惠、笔数、卖得最好、快没货、快过期", async () => {
    const f = await design10();
    const t = await f.get("/v1/reports/today", "ReportToday");
    // 20 日：实收 117,750；进价 中华 140×500 + 农夫 206×100 = 90,600 → 赚了 27,150；优惠 800；两笔
    expect(t).toMatchObject({ date: "2026-11-20", sold_fen: 117_750, profit_fen: 27_150, discount_fen: 800, count: 2, cost_missing_count: 0, loss_cost_missing_count: 0 });
    const es20 = (await allEntries(tdb, f.shop.storeId)).filter((e) => e.type === "sale" && e.occurred_at.toISOString().startsWith("2026-11-20"));
    const amt = (pid: string) => es20.filter((e) => e.product_id === pid).reduce((x, e) => x + Number(e.amount_fen), 0);
    expect(t.top_sellers).toEqual([
      { product_id: f.nf, name: "农夫山泉 550ml", qty: 206, amount_fen: amt(f.nf) },
      { product_id: f.zh, name: "中华（硬）", qty: 140, amount_fen: amt(f.zh) },
    ]);
    expect(t.top_sellers[0].amount_fen + t.top_sellers[1].amount_fen).toBe(117_750);
    // 快没货：红牛 2 个 ≤ 店里默认提醒线 3
    expect(t.low_stock).toEqual([{ product_id: f.rb, name: "红牛 250ml", qty: 2 }]);
    // 快过期：批次 A（11-05 到期）还剩 5675 − 3987 − 128（盘亏按到期日扣）= 1560；B、C 已处理关闭，D 2027 年到期
    expect(t.expiring).toEqual([{ product_id: f.nf, name: "农夫山泉 550ml", qty: 1560, expiry_date: "2026-11-05" }]);
    // 与重算一致（日）
    const r = recompute(await allEntries(tdb, f.shop.storeId), "2026-11-20");
    expect([t.sold_fen, t.profit_fen, t.discount_fen, t.count]).toEqual([r.sold, r.profit, r.discount, r.records]);
    // 5 日：三笔（两笔日常 + 多卖的那笔，后来被撤销也算一笔）；6 日撤销本身不算一笔，那天卖了少 6,000
    const d5 = await f.get("/v1/reports/today?date=2026-11-05", "ReportToday");
    const d6 = await f.get("/v1/reports/today?date=2026-11-06", "ReportToday");
    expect([d5.count, d5.sold_fen, d6.count, d6.sold_fen]).toEqual([3, 123_350, 2, 111_350]);
    // 10 日当场撤销的那笔：算一笔，卖了不变，卖得最好不含它
    const d10 = await f.get("/v1/reports/today?date=2026-11-10");
    expect([d10.count, d10.sold_fen, d10.top_sellers.find((x: any) => x.product_id === f.nf).qty]).toEqual([3, 117_350, 199]);
    await f.app.close();
  });

  it("记的账（07a / 07c）：不含冲销行，原行带 voided_at；按天列表与翻页", async () => {
    const f = await design10();
    const d5 = await f.get("/v1/entries?date=2026-11-05");
    expect(d5.entries.every((e: any) => e.reverses_entry_id === null)).toBe(true);
    expect(d5.entries).toHaveLength(4);
    expect(d5.batches).toHaveLength(3);
    const ex = d5.entries.find((e: any) => e.id === f.extra.entryIds[0]);
    expect(ex.voided_at).toBe("2026-11-06T01:00:00.000Z");
    expect(ex.device_label).toBeDefined();
    // 6 日的冲销行不出现在任何一天的列表里
    const d6 = await f.get("/v1/entries?date=2026-11-06");
    expect(d6.entries.map((e: any) => e.reverses_entry_id)).toEqual([null, null, null]);
    for (const e of [...d5.entries, ...d6.entries]) await (await import("./helpers/sync.ts")).expectContract("Entry", e);

    const days = await f.get("/v1/entries/days?before=2026-11-07&limit=3");
    expect(days.days).toEqual([
      { date: "2026-11-06", count: 2, amount_fen: 111_350 },
      { date: "2026-11-05", count: 3, amount_fen: 123_350 },
      { date: "2026-11-04", count: 2, amount_fen: 117_350 },
    ]);
    // 默认 before = 今天（不含）、limit = 7
    const def = await f.get("/v1/entries/days");
    expect(def.days.map((d: any) => d.date)).toEqual(["2026-11-19", "2026-11-18", "2026-11-17", "2026-11-16", "2026-11-15", "2026-11-14", "2026-11-13"]);
    // 19 日：两笔卖出 + 盘点；18 日：两笔 + 退货；13 日：两笔 + 扔掉
    expect([def.days[0].count, def.days[1].count, def.days[6].count]).toEqual([3, 3, 3]);
    // 翻页：逐页（每页 1–7 天）拼起来 = 一次拉 31 天，不重不漏
    for (const size of [1, 2, 5, 7]) {
      const got: any[] = [];
      let before = "2026-11-21";
      for (;;) {
        const page = (await f.get(`/v1/entries/days?before=${before}&limit=${size}`)).days;
        got.push(...page);
        if (page.length < size) break;
        before = page[page.length - 1].date;
      }
      const all = (await f.get("/v1/entries/days?before=2026-11-21&limit=31")).days;
      expect(got).toEqual(all);
      expect(all).toHaveLength(23); // 11 月 1–20 日 + 10 月 5、6、20 日
    }
    await f.app.close();
  });
});

describe("口径的逐分用例", () => {
  it("本单改价（§14 H04，口径 B）：行 unit_price_fen 不等于商品卖价也照收，list_amount 按行价，优惠只来自抹零；商品卖价不变", async () => {
    const s = await setup();
    const erg = await s.product({ price: 3500, name: "二锅头" });
    const beer = await s.product({ price: 600, name: "啤酒" });
    // 二锅头卖价 35.00，这一单改成 20.00；啤酒 2 × 6.00 不改。原价合计 3200，再抹零 0.50 → 实收 3150
    const sale = saleOp([{ pid: erg, n: 1, price: 2000 }, { pid: beer, n: 2, price: 600 }], SH("2026-11-20T10:00:00"), 50);
    expect(await s.send(sale.op)).toEqual([{ id: sale.op.id, status: "applied" }]);
    const es = await allEntries(tdb, s.shop.storeId);
    const line = (id: string) => es.find((e) => e.id === id)!;
    expect(sale.entryIds.map((id) => Number(line(id).list_amount_fen))).toEqual([2000, 1200]);
    // §5.1 按行价分摊：roundDiv(2000 × 3150, 3200) = 1969，roundDiv(1200 × 3150, 3200) = 1181，Σ = 3150
    expect(sale.entryIds.map((id) => Number(line(id).amount_fen))).toEqual([1969, 1181]);
    const b = await tdb.kysely.selectFrom("sale_batches").selectAll().where("store_id", "=", s.shop.storeId).where("id", "=", sale.batch_id).executeTakeFirstOrThrow();
    expect([Number(b.list_total_fen), Number(b.paid_total_fen)]).toEqual([3200, 3150]);
    expect(Number((await prod(s.shop.storeId, erg)).price_fen), "不回写商品卖价").toBe(3500);
    const t = await s.get("/v1/reports/today", "ReportToday");
    expect([t.sold_fen, t.discount_fen], "优惠 = Σ(list − amount) = 只有抹掉的 0.50，不含改价少收的 15.00").toEqual([3150, 50]);
    const m = await s.get("/v1/reports/month", "ReportMonth");
    expect(m.discount_fen).toBe(50);
    await s.app.close();
  });

  it("按批汇总（S05-12）：撤一行、整批撤、补记后撤销 → 每批原行之和 = paid_total_fen，冲销行落在撤销那天", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    const b = await s.product({ price: 500, name: "b" });
    const c = await s.product({ price: 200, name: "c" });
    await s.send(stockInOp(a, 50, 100, SH("2026-11-01T08:00:00")), stockInOp(b, 50, 200, SH("2026-11-01T08:00:00")));
    await s.send(op("opening", { entry_id: randomUUID(), product_id: c, counted_qty: 10 }, { at: SH("2026-11-01T08:00:00") }));
    const one = saleOp([{ pid: a, n: 2, price: 300 }, { pid: b, n: 1, price: 500 }], SH("2026-11-02T10:00:00"), 50); // 撤一行
    const all = saleOp([{ pid: a, n: 1, price: 300 }, { pid: b, n: 2, price: 500 }], SH("2026-11-02T11:00:00"), 30); // 整批撤
    const fixed = saleOp([{ pid: c, n: 3, price: 200 }, { pid: a, n: 1, price: 300 }], SH("2026-11-02T12:00:00")); // 补记后撤销
    await s.send(one.op, all.op, fixed.op);
    const p = await prod(s.shop.storeId, c);
    await s.send(op("opening", { entry_id: randomUUID(), product_id: c, counted_qty: 7, unit_cost_fen: 120, base_ver: Number(p.stock_ver) }, { at: SH("2026-11-02T20:00:00") }));
    await s.send(
      voidOp({ entry_id: one.entryIds[1]! }, SH("2026-11-03T09:00:00")),
      voidOp({ batch_id: all.batch_id }, SH("2026-11-03T09:10:00")),
      voidOp({ entry_id: fixed.entryIds[0]! }, SH("2026-11-04T09:00:00")),
    );
    const d2 = await s.get("/v1/entries?date=2026-11-02");
    for (const sb of d2.batches) {
      const sum = d2.entries.filter((e: any) => e.batch_id === sb.id).reduce((x: number, e: any) => x + e.amount_fen, 0);
      expect(sum, sb.id).toBe(sb.paid_total_fen);
    }
    expect(d2.batches.map((x: any) => x.paid_total_fen)).toEqual([1050, 1270, 900]);
    // 数据库里冲销行带原 batch_id；不加 reverses_entry_id IS NULL 会把它们算进批里
    const es = await allEntries(tdb, s.shop.storeId);
    expect(es.filter((e) => e.batch_id === all.batch_id && e.reverses_entry_id !== null)).toHaveLength(2);
    // 冲销行落在撤销那天：2 日卖了 3220（全部原行），3 日 −（b 那行 + 整批），4 日 −600（c 那行）及冲销 cost_fix
    const day = async (d: string) => s.get(`/v1/reports/today?date=${d}`, "ReportToday");
    const [d2r, d3r, d4r] = [await day("2026-11-02"), await day("2026-11-03"), await day("2026-11-04")];
    const lineAmt = (id: string) => Number(es.find((e) => e.id === id)!.amount_fen);
    expect(d2r.sold_fen).toBe(1050 + 1270 + 900);
    expect(d3r.sold_fen).toBe(-lineAmt(one.entryIds[1]!) - 1270);
    expect(d4r.sold_fen).toBe(-600);
    // c 的卖出补记前是 cost_missing：2 日的「赚了」不含它；补记的 cost_fix（2 日 20:00）进 2 日的「赚了」；4 日撤销时冲销 cost_fix
    const fix = es.find((e) => e.type === "cost_fix" && e.reverses_entry_id === null)!;
    expect([Number(fix.amount_fen), Number(fix.cogs_fen)]).toEqual([600, 360]);
    expect(d4r.profit_fen).toBe(-(600 - 360));
    for (const d of ["2026-11-02", "2026-11-03", "2026-11-04"]) {
      const r = recompute(es, d);
      const t = await day(d);
      expect([t.sold_fen, t.profit_fen, t.discount_fen, t.count], d).toEqual([r.sold, r.profit, r.discount, r.records]);
    }
    const m = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    expectMonthMatches(m, recompute(es, "2026-11"));
    expect(m.stock_value_end_fen).toBe(await storeValue(s.shop.storeId));
    await s.app.close();
  });

  it("跨月撤销不改变上月：10 月卖、11 月撤 → 10 月报表一分不变，11 月月初 = 10 月月末，冲销算在 11 月", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    await s.send(stockInOp(a, 20, 100, SH("2026-10-01T08:00:00")), stockInOp(a, 10, 130, SH("2026-10-02T08:00:00")));
    const sale = saleOp([{ pid: a, n: 4, price: 300 }], SH("2026-10-31T23:59:59.999"));
    await s.send(sale.op);
    const octBefore = await s.get("/v1/reports/month?month=2026-10");
    await s.send(voidOp({ batch_id: sale.batch_id }, SH("2026-11-01T00:00:00")));
    const oct = await s.get("/v1/reports/month?month=2026-10");
    const nov = await s.get("/v1/reports/month?month=2026-11");
    expect(oct).toEqual(octBefore);
    expect(oct.sold_fen).toBe(1200);
    // 平均进价 (2000 + 1300) / 30 = 110 → 卖 4 个进价 440
    expect([oct.profit_fen, oct.reconciliation.stock_value_end_fen]).toEqual([1200 - 440, 3300 - 440]);
    expect(nov.reconciliation.stock_value_start_fen).toBe(oct.reconciliation.stock_value_end_fen);
    expect([nov.sold_fen, nov.profit_fen, nov.stock_value_end_fen]).toEqual([-1200, -760, 3300]);
    expect(nov.reconciliation.rows.find((r: any) => r.key === "sale").amount_fen).toBe(440);
    // 日界线：10-31 23:59:59.999 算 10-31，11-01 00:00:00 算 11-01
    expect((await s.get("/v1/reports/today?date=2026-10-31")).sold_fen).toBe(1200);
    expect((await s.get("/v1/reports/today?date=2026-11-01")).sold_fen).toBe(-1200);
    expect((await s.get("/v1/entries/days?before=2026-11-02&limit=2")).days).toEqual([
      { date: "2026-11-01", count: 0, amount_fen: -1200 },
      { date: "2026-10-31", count: 1, amount_fen: 1200 },
    ]);
    await s.app.close();
  });

  it("cost_missing：没补记的卖出不进「赚了」并计数（种数 / 笔数）；补记的 cost_fix 进「赚了」不进「卖了」；进价未知的损耗另计笔数", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    const b = await s.product({ price: 300, name: "b", extra: { track_expiry: true } });
    const k = await s.product({ price: 300, name: "k" });
    await s.send(stockInOp(k, 10, 100, SH("2026-11-01T08:00:00")));
    await s.send(op("opening", { entry_id: randomUUID(), product_id: a, counted_qty: 10 }, { at: SH("2026-11-01T08:00:00") }));
    await s.send(op("opening", { entry_id: randomUUID(), product_id: b, counted_qty: 10, expiry_date: "2026-11-03" }, { at: SH("2026-11-01T08:00:00") }));
    await s.send(
      saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-02T10:00:00")).op,
      saleOp([{ pid: a, n: 2, price: 300 }, { pid: k, n: 1, price: 300 }], SH("2026-11-02T11:00:00")).op,
      saleOp([{ pid: b, n: 1, price: 300 }], SH("2026-11-02T12:00:00")).op,
    );
    const lot = await lotOf(s.shop.storeId, b, "2026-11-03");
    await s.send(op("expiry_dispose", { lot_id: lot.id, handle_ver: lot.handle_ver, actual_qty: 2, action: "discard", entry_id: randomUUID() }, { at: SH("2026-11-04T10:00:00") }));
    const pb = await prod(s.shop.storeId, b);
    await s.send(op("count", { entry_id: randomUUID(), product_id: b, counted_qty: pb.stock_qty - 1, base_qty: pb.stock_qty, base_ver: Number(pb.stock_ver) }, { at: SH("2026-11-04T11:00:00") }));

    let m = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    // 卖了含全部 5 个 1500；赚了只有 k 的 300 − 100
    expect([m.sold_fen, m.profit_fen, m.cost_missing_count, m.loss_cost_missing_count]).toEqual([1500, 200, 2, 2]);
    const rows = (x: any) => Object.fromEntries(x.reconciliation.rows.map((r: any) => [r.key, r.cost_missing_count]));
    expect(rows(m)).toEqual({ stock_in: 0, sale: 3, count: 1, expire_loss: 1, supplier_return: 0 });
    let t = await s.get("/v1/reports/today?date=2026-11-02", "ReportToday");
    expect([t.sold_fen, t.profit_fen, t.cost_missing_count]).toEqual([1500, 200, 2]);
    expectMonthMatches(m, recompute(await allEntries(tdb, s.shop.storeId), "2026-11"));

    // 补全 a：进价 150，数到 7 → cost_fix 3 个 × 150（实收 900、进价 450），记在补全那天（11-05）
    const pa = await prod(s.shop.storeId, a);
    await s.send(op("product_review_complete", { entry_id: randomUUID(), product_id: a, counted_qty: 7, unit_cost_fen: 150, base_ver: Number(pa.stock_ver) }, { at: SH("2026-11-05T10:00:00") }));
    m = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    expect([m.sold_fen, m.profit_fen, m.cost_missing_count]).toEqual([1500, 200 + 450, 1]);
    expect(rows(m).sale).toBe(1);
    t = await s.get("/v1/reports/today?date=2026-11-05", "ReportToday");
    expect([t.sold_fen, t.profit_fen, t.count]).toEqual([0, 450, 1]);
    t = await s.get("/v1/reports/today?date=2026-11-02");
    expect([t.sold_fen, t.profit_fen, t.cost_missing_count]).toEqual([1500, 200, 1]);
    expectMonthMatches(m, recompute(await allEntries(tdb, s.shop.storeId), "2026-11"));
    await s.app.close();
  });

  it("迟到补偿行（§5.6 第 4 条）：迟到的卖出照记收入和成本，补偿的 count 行和它同一天、同一笔；对账照样成立", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    await s.send(stockInOp(a, 10, 100, SH("2026-11-01T08:00:00")));
    const p = await prod(s.shop.storeId, a);
    await s.send(op("count", { entry_id: randomUUID(), product_id: a, counted_qty: 8, base_qty: 10, base_ver: Number(p.stock_ver) }, { at: SH("2026-11-03T20:00:00") }));
    await s.send(saleOp([{ pid: a, n: 2, price: 300 }], SH("2026-11-03T10:00:00")).op); // 盘点前卖的，盘点后才传上来
    const t = await s.get("/v1/reports/today?date=2026-11-03", "ReportToday");
    expect([t.sold_fen, t.profit_fen, t.count]).toEqual([600, 400, 2]);
    const m = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    const rows = Object.fromEntries(m.reconciliation.rows.map((r: any) => [r.key, r.amount_fen]));
    // 盘亏 2 个（−200），迟到卖出 −200，补偿 count +200 → 盘点行净 0；库存 8 货值 800
    expect([rows.sale, rows.count, m.stock_value_end_fen]).toEqual([-200, 0, 800]);
    expect(m.stock_value_end_fen).toBe(await storeValue(s.shop.storeId));
    expectMonthMatches(m, recompute(await allEntries(tdb, s.shop.storeId), "2026-11"));
    await s.app.close();
  });
});

describe("权限与参数", () => {
  const URLS = ["/v1/reports/today", "/v1/reports/month", "/v1/entries?date=2026-11-20", "/v1/entries/days"];
  it("收银员全部 403（响应只有错误码）、被踢 401 revoked、没令牌 401（真实请求）", async () => {
    const s = await setup();
    const cas = await pair(s.app, s.boss.token, "cashier", "小王");
    for (const url of URLS) {
      const res = await s.app.inject({ method: "GET", url, headers: bearer(cas.token) });
      expect([res.statusCode, res.json()], url).toEqual([403, { code: "forbidden" }]);
      const anon = await s.app.inject({ method: "GET", url });
      expect([anon.statusCode, anon.json().code], url).toEqual([401, "unauthorized"]);
    }
    const kicked = await pair(s.app, s.boss.token, "family", "旧手机");
    expect((await s.app.inject({ method: "POST", url: `/v1/devices/${kicked.deviceId}/revoke`, headers: bearer(s.boss.token) })).statusCode).toBe(204);
    for (const url of URLS) {
      const res = await s.app.inject({ method: "GET", url, headers: bearer(kicked.token) });
      expect([res.statusCode, res.json().code], url).toEqual([401, "revoked"]);
    }
    await s.app.close();
  });

  it("别的店的流水看不到；参数不合法 400；时间范围边界", async () => {
    const s = await setup();
    const other = await setup();
    const a = await other.product({ price: 300, name: "a" });
    await other.send(stockInOp(a, 5, 100, SH("2026-11-20T08:00:00")), saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-20T09:00:00")).op);
    const t = await s.get("/v1/reports/today", "ReportToday");
    expect([t.sold_fen, t.count, t.top_sellers, t.low_stock, t.expiring]).toEqual([0, 0, [], [], []]);
    expect((await s.get("/v1/entries?date=2026-11-20")).entries).toEqual([]);
    expect((await s.get("/v1/entries/days")).days).toEqual([]);
    const m = await s.get("/v1/reports/month", "ReportMonth");
    expect([m.reconciliation.stock_value_start_fen, m.stock_value_end_fen, m.daily.length]).toEqual([0, 0, 20]);
    // 将来的月份：柱状图为空；过去的闰年 2 月：29 天
    expect((await s.get("/v1/reports/month?month=2026-12")).daily).toEqual([]);
    expect((await s.get("/v1/reports/month?month=2024-02")).daily).toHaveLength(29);
    for (const url of ["/v1/reports/today?date=2026-02-30", "/v1/reports/today?date=2026-11-5", "/v1/reports/month?month=2026-13", "/v1/reports/month?month=0000-12",
      "/v1/reports/today?date=0000-01-01", "/v1/entries/days?before=10000-01-01",
      "/v1/entries", "/v1/entries?date=x", "/v1/entries/days?limit=0", "/v1/entries/days?limit=32", "/v1/entries/days?before=2026-11-31"]) {
      const res = await s.app.inject({ method: "GET", url, headers: bearer(s.boss.token) });
      expect([res.statusCode, res.json().code], url).toEqual([400, "invalid"]);
    }
    // 上海日界线：今天 00:00:00 算今天，前一刻算昨天
    await s.send(stockInOp((await s.product({ price: 100, name: "z" })), 5, 10, SH("2026-11-19T00:00:00")));
    const z = (await tdb.kysely.selectFrom("products").select("id").where("store_id", "=", s.shop.storeId).executeTakeFirstOrThrow()).id;
    await s.send(saleOp([{ pid: z, n: 1, price: 100 }], SH("2026-11-19T23:59:59.999")).op, saleOp([{ pid: z, n: 2, price: 100 }], SH("2026-11-20T00:00:00")).op);
    expect([(await s.get("/v1/reports/today?date=2026-11-19")).sold_fen, (await s.get("/v1/reports/today")).sold_fen]).toEqual([100, 200]);
    expect((await s.get("/v1/entries?date=2026-11-19")).entries.map((e: any) => e.type)).toEqual(["stock_in", "sale"]);
    await s.app.close();
    await other.app.close();
  });
});

describe("返修（PR #18 Codex / Fable 第一轮）", () => {
  it("历史日期（Codex 1）：1970 年、公元 1 年的流水能按日期查明细、日报、月报，并能当 07c 的翻页游标；夏令时那几年按上海当地时间归日", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    // §14 S05-4：只要存得下就照收，1970 年、公元 1 年都入账
    const y1 = saleOp([{ pid: a, n: 1, price: 100 }], SH("0001-01-01T12:00:00"));
    const y1970 = saleOp([{ pid: a, n: 2, price: 300 }], SH("1970-01-02T10:00:00"));
    // 1988-07-02 00:30 上海夏令时（UTC+9）= UTC 07-01 15:30；按上海当地时间算 7 月 2 日
    const dst = saleOp([{ pid: a, n: 1, price: 500 }], "1988-07-02T00:30:00+09:00");
    await s.send(y1.op, y1970.op, dst.op);
    const days = (await s.get("/v1/entries/days?before=2026-11-20&limit=31")).days;
    expect(days).toEqual([
      { date: "1988-07-02", count: 1, amount_fen: 500 },
      { date: "1970-01-02", count: 1, amount_fen: 600 },
      { date: "0001-01-01", count: 1, amount_fen: 100 },
    ]);
    // 每一天都能用列表给出的日期查明细和日报，月报也包含它
    for (const d of days) {
      const es = (await s.get(`/v1/entries?date=${d.date}`)).entries;
      expect(es.map((e: any) => e.amount_fen), d.date).toEqual([d.amount_fen]);
      expect((await s.get(`/v1/reports/today?date=${d.date}`, "ReportToday")).sold_fen, d.date).toBe(d.amount_fen);
      const m = await s.get(`/v1/reports/month?month=${d.date.slice(0, 7)}`, "ReportMonth");
      expect([m.sold_fen, m.daily.reduce((x: number, y: any) => x + y.sold_fen, 0)], d.date).toEqual([d.amount_fen, d.amount_fen]);
    }
    expect((await s.get("/v1/entries?date=1988-07-01")).entries).toEqual([]);
    // 翻页：游标落在 1970、公元 1 年也能继续
    const got: any[] = [];
    let before = "2026-11-20";
    for (;;) {
      const page = (await s.get(`/v1/entries/days?before=${before}&limit=1`)).days;
      got.push(...page);
      if (page.length < 1) break;
      before = page[0].date;
    }
    expect(got).toEqual(days);
    // 月初货值：1970-02 的月初 = 之前全部流水（两笔卖出，进价未知、货值 0）
    const feb = await s.get("/v1/reports/month?month=1970-02", "ReportMonth");
    expect([feb.reconciliation.stock_value_start_fen, feb.daily.length]).toEqual([0, 28]);
    // 合法范围的两头：公元 1 年 1 月、9999 年 12 月都能查（将来的月份柱状图为空）
    expect((await s.get("/v1/reports/month?month=0001-01", "ReportMonth")).sold_fen).toBe(100);
    expect((await s.get("/v1/reports/month?month=9999-12", "ReportMonth")).daily).toEqual([]);
    expect((await s.get("/v1/reports/today?date=9999-12-31", "ReportToday")).sold_fen).toBe(0);
    expect((await s.get("/v1/entries/days?before=0001-01-01")).days).toEqual([]);
    await s.app.close();
  });

  it("午夜附近（Codex 2）：服务器 23:59 收到次日 00:01 的卖出（5 分钟时钟偏差以内）→ 柱状图画到那一天，每日之和 = 月合计", async () => {
    const s = await setup(Date.parse(SH("2026-11-20T23:59:00")));
    const a = await s.product({ price: 300, name: "a" });
    await s.send(stockInOp(a, 9, 100, SH("2026-11-01T08:00:00")));
    await s.send(saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-21T00:01:00")).op);
    const m = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    expect([m.sold_fen, m.profit_fen]).toEqual([300, 200]);
    expect(m.daily.map((d: any) => d.date).at(-1)).toBe("2026-11-21");
    expect(m.daily).toHaveLength(21);
    expect(m.daily.at(-1)).toEqual({ date: "2026-11-21", sold_fen: 300, profit_fen: 200 });
    expect([m.daily.reduce((x: number, d: any) => x + d.sold_fen, 0), m.daily.reduce((x: number, d: any) => x + d.profit_fen, 0)]).toEqual([300, 200]);
    // 那一天的日报、07c 同样按 occurred_at 归到 21 日
    expect((await s.get("/v1/reports/today?date=2026-11-21")).sold_fen).toBe(300);
    expect((await s.get("/v1/entries/days?before=2026-11-22&limit=1")).days).toEqual([{ date: "2026-11-21", count: 1, amount_fen: 300 }]);
    // 月末那一刻同理：跨进下个月的那笔不进本月，也不让本月柱状图多画
    const s2 = await setup(Date.parse(SH("2026-11-30T23:59:00")));
    const b = await s2.product({ price: 300, name: "b" });
    await s2.send(stockInOp(b, 9, 100, SH("2026-11-01T08:00:00")), saleOp([{ pid: b, n: 1, price: 300 }], SH("2026-12-01T00:01:00")).op);
    const nov = await s2.get("/v1/reports/month?month=2026-11", "ReportMonth");
    const dec = await s2.get("/v1/reports/month?month=2026-12", "ReportMonth");
    expect([nov.sold_fen, nov.daily.length, dec.sold_fen, dec.daily]).toEqual([0, 30, 300, [{ date: "2026-12-01", sold_fen: 300, profit_fen: 200 }]]);
    await s.app.close();
    await s2.app.close();
  });

  it("月界处的月末货值（Codex 3，§14 S07-4）：11-30 23:59 收到 12-01 00:01 的卖出 → 11 月月末 = 12 月第一刻之前的流水之和（900），不是商品投影（800）；11 月月末 = 12 月月初", async () => {
    const s = await setup(Date.parse(SH("2026-11-30T23:59:00")));
    const a = await s.product({ price: 300, name: "a" });
    await s.send(stockInOp(a, 9, 100, SH("2026-11-01T08:00:00")));
    await s.send(saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-12-01T00:01:00")).op);
    const nov = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    const dec = await s.get("/v1/reports/month?month=2026-12", "ReportMonth");
    expect([nov.stock_value_end_fen, nov.reconciliation.stock_value_end_fen, await storeValue(s.shop.storeId)]).toEqual([900, 900, 800]);
    expect([dec.reconciliation.stock_value_start_fen, dec.stock_value_end_fen]).toEqual([900, 800]);
    expect(dec.reconciliation.rows.find((r: any) => r.key === "sale").amount_fen).toBe(-100);
    // 没带参数 = 服务器所在的月（11 月），同样是 900
    expect((await s.get("/v1/reports/month")).stock_value_end_fen).toBe(900);
    // 契约的说法跟着改准确：不再写「本月 = 现在」
    const { readFileSync } = await import("node:fs");
    const line = readFileSync(new URL("../../contracts/openapi.yaml", import.meta.url), "utf8").split("\n").find((l) => /^\s+stock_value_end_fen: .*description/.test(l))!;
    expect(line).toContain("下个月第一刻（上海时间）之前全部流水");
    expect(line).not.toContain("本月则为现在");
    await s.app.close();
  });

  it("快没货不出负数（Fable 1，§14 S07-6）：quick 登记没进货就卖 → 待确认，不进快没货；正式登记没进货就卖 → 照列（手机显示没货了）", async () => {
    const s = await setup();
    const q = upsertQuick({ name: "临时货", price: 500 });
    await s.send(q);
    const quick = q.payload.product_id as string;
    expect((await prod(s.shop.storeId, quick)).needs_review).toBe(true);
    const formal = await s.product({ price: 300, name: "正式没进货" });
    await s.send(saleOp([{ pid: quick, n: 3, price: 500 }], SH("2026-11-20T09:00:00")).op, saleOp([{ pid: formal, n: 2, price: 300 }], SH("2026-11-20T09:05:00")).op);
    expect([(await prod(s.shop.storeId, quick)).stock_qty, (await prod(s.shop.storeId, formal)).stock_qty]).toEqual([-3, -2]);
    const t = await s.get("/v1/reports/today", "ReportToday");
    expect(t.low_stock).toEqual([{ product_id: formal, name: "正式没进货", qty: -2 }]);
    // 补全之后不再待确认，按数到的库存照常判断
    const p = await prod(s.shop.storeId, quick);
    await s.send(op("product_review_complete", { entry_id: randomUUID(), product_id: quick, counted_qty: 1, unit_cost_fen: 300, base_ver: Number(p.stock_ver) }, { at: SH("2026-11-20T10:00:00") }));
    expect((await s.get("/v1/reports/today")).low_stock).toEqual([
      { product_id: formal, name: "正式没进货", qty: -2 },
      { product_id: quick, name: "临时货", qty: 1 },
    ]);
    await s.app.close();
  });

  it("07c 不列「0 笔 ¥0.00」的日子（Fable 2，§14 S07-7）：10 日进货、12 日撤销这笔进货 → 12 日不列；只有冲销行但金额非零的日子照列", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    const si = stockInOp(a, 5, 100, SH("2026-11-10T09:00:00"));
    await s.send(si);
    await s.send(voidOp({ entry_id: si.payload.entry_id as string }, SH("2026-11-12T09:00:00")));
    await s.send(stockInOp(a, 5, 100, SH("2026-11-13T09:00:00")), saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-13T10:00:00")).op);
    const sale = saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-14T10:00:00"));
    await s.send(sale.op);
    await s.send(voidOp({ batch_id: sale.batch_id }, SH("2026-11-15T10:00:00")));
    expect((await s.get("/v1/entries/days?before=2026-11-20&limit=31")).days).toEqual([
      { date: "2026-11-15", count: 0, amount_fen: -300 },
      { date: "2026-11-14", count: 1, amount_fen: 300 },
      { date: "2026-11-13", count: 2, amount_fen: 300 },
      { date: "2026-11-10", count: 1, amount_fen: 0 },
    ]);
    // 12 日照样能查（列表为空），日报 0 笔
    expect((await s.get("/v1/entries?date=2026-11-12")).entries).toEqual([]);
    expect((await s.get("/v1/reports/today?date=2026-11-12")).count).toBe(0);
    await s.app.close();
  });

  it("契约：ReportToday.count 必填（§14 S07-1，手机 09 要用）；笔数按 op 计", async () => {
    const { loadOpenApi } = await import("./helpers/contract.ts");
    const api: any = await loadOpenApi();
    expect(api.components.schemas.ReportToday.required).toContain("count");
    expect(api.components.schemas.ReportToday.properties.count.description).toContain("不同 op 个数");
  });
});

/**
 * 换购的夹具（H10，单位：分）。服务器的「今天」是 2026-11-20。
 * 10-30 进货 a 10 个 @100（货值 1000）。
 * 10-31 23:30 换购 R0 500；11-01 00:10 撤销 R0（跨月）。
 * 11-10 换购 200，当天撤销（记了又撤：算一笔，金额相抵）。
 * 11-18 卖 a 1 个 @300（赚 200）；换购 R1 100、R2 800。
 * 11-19 撤销 R2（跨天，那天别的什么都没有）。
 * 11-20 换购 R3 1500；换购 R4 800，当天撤销。
 */
async function redeemBooks() {
  const s = await setup();
  const a = await s.product({ price: 300, name: "a" });
  await s.send(stockInOp(a, 10, 100, SH("2026-10-30T09:00:00")));
  const r0 = redeemOp(500, SH("2026-10-31T23:30:00"));
  await s.send(r0.op, voidOp({ redeem_id: r0.redeemId }, SH("2026-11-01T00:10:00")));
  const r10 = redeemOp(200, SH("2026-11-10T10:00:00"));
  await s.send(r10.op, voidOp({ redeem_id: r10.redeemId }, SH("2026-11-10T10:01:00")));
  const r1 = redeemOp(100, SH("2026-11-18T10:00:00"));
  const r2 = redeemOp(800, SH("2026-11-18T11:00:00"));
  await s.send(saleOp([{ pid: a, n: 1, price: 300 }], SH("2026-11-18T09:00:00")).op, r1.op, r2.op);
  await s.send(voidOp({ redeem_id: r2.redeemId }, SH("2026-11-19T09:00:00")));
  const r3 = redeemOp(1500, SH("2026-11-20T10:00:00"));
  const r4 = redeemOp(800, SH("2026-11-20T10:05:00"));
  await s.send(r3.op, r4.op, voidOp({ redeem_id: r4.redeemId }, SH("2026-11-20T10:06:00")));
  return { ...s, a, r0, r10, r1, r2, r3, r4 };
}

describe("换购（H10，§5.3）", () => {
  it("日报：卖了、赚了都含换购，另有 redeem_fen；跨天撤销分别落在两天；笔数含换购原行（记了又撤的仍算，撤销本身不算）；不进优惠、卖得最好", async () => {
    const f = await redeemBooks();
    const day = async (d: string) => {
      const t = await f.get(`/v1/reports/today?date=${d}`, "ReportToday");
      return [t.sold_fen, t.profit_fen, t.redeem_fen, t.count, t.discount_fen, t.top_sellers.length];
    };
    // 今天：R3 1500 + R4 800 − 800；两笔（R4 记了又撤仍算，撤销不算）
    expect(await day("2026-11-20")).toEqual([1500, 1500, 1500, 2, 0, 0]);
    expect((await f.get("/v1/reports/today", "ReportToday")).redeem_fen).toBe(1500);
    // 18 日：卖出 300（赚 200）+ 换购 900；三笔；卖得最好只有 a
    expect(await day("2026-11-18")).toEqual([1200, 1100, 900, 3, 0, 1]);
    // 19 日只有 R2 的冲销行：−800 落在撤销那天，0 笔；18 日的数不变
    expect(await day("2026-11-19")).toEqual([-800, -800, -800, 0, 0, 0]);
    // 10 日记了又撤：一笔，金额相抵
    expect(await day("2026-11-10")).toEqual([0, 0, 0, 1, 0, 0]);
    // 跨月：10-31 记、11-01 撤
    expect(await day("2026-10-31")).toEqual([500, 500, 500, 1, 0, 0]);
    expect(await day("2026-11-01")).toEqual([-500, -500, -500, 0, 0, 0]);
    // 没有换购的日子 redeem_fen 是 0（键照样在）
    expect(await day("2026-10-30")).toEqual([0, 0, 0, 1, 0, 0]);
    // 每一天都等于按定义重算
    const es = await allEntries(tdb, f.shop.storeId);
    const rds = await allRedeems(tdb, f.shop.storeId);
    expect(rds).toHaveLength(10);
    for (const d of ["2026-10-30", "2026-10-31", "2026-11-01", "2026-11-10", "2026-11-18", "2026-11-19", "2026-11-20"]) {
      const r = recompute(es, d, rds);
      expect((await day(d)).slice(0, 4), d).toEqual([r.sold, r.profit, r.redeem, r.records]);
    }
    await f.app.close();
  });

  it("月报：sold / profit / redeem_fen 含换购和冲销行，跨月撤销算在撤销那个月；daily 同口径、每日之和 = 月合计；对账行的 key 集合不变、货值不动", async () => {
    const f = await redeemBooks();
    const es = await allEntries(tdb, f.shop.storeId);
    const rds = await allRedeems(tdb, f.shop.storeId);
    const nov = await f.get("/v1/reports/month?month=2026-11", "ReportMonth");
    // 换购：−500（撤 R0）+ 200 − 200 + 100 + 800 − 800 + 1500 + 800 − 800 = 1100；卖了 = 300 + 1100；赚了 = 200 + 1100
    expect([nov.redeem_fen, nov.sold_fen, nov.profit_fen, nov.discount_fen]).toEqual([1100, 1400, 1300, 0]);
    const oct = await f.get("/v1/reports/month?month=2026-10", "ReportMonth");
    expect([oct.redeem_fen, oct.sold_fen, oct.profit_fen]).toEqual([500, 500, 500]);
    for (const [m, month] of [[oct, "2026-10"], [nov, "2026-11"]] as const) {
      expectMonthMatches(m, recompute(es, month, rds));
      expect(m.daily.reduce((x: number, d: any) => x + d.sold_fen, 0)).toBe(m.sold_fen);
      expect(m.daily.reduce((x: number, d: any) => x + d.profit_fen, 0)).toBe(m.profit_fen);
      // 每日的键只有这三个：柱状图不另带换购
      for (const d of m.daily) expect(Object.keys(d).sort()).toEqual(["date", "profit_fen", "sold_fen"]);
    }
    const daily = Object.fromEntries(nov.daily.map((d: any) => [d.date, [d.sold_fen, d.profit_fen]]));
    expect([daily["2026-11-01"], daily["2026-11-10"], daily["2026-11-18"], daily["2026-11-19"], daily["2026-11-20"], daily["2026-11-02"]]).toEqual([
      [-500, -500], [0, 0], [1200, 1100], [-800, -800], [1500, 1500], [0, 0],
    ]);
    expect(Object.fromEntries(oct.daily.map((d: any) => [d.date, d.sold_fen]))["2026-10-31"]).toBe(500);
    // 对账：行的 key 和没有换购时一模一样（五行，期初和调整为 0 不出现），金额只有进货和卖掉的进价；货值 = 商品投影
    expect(oct.reconciliation.rows.map((x: any) => x.key)).toEqual(["stock_in", "sale", "count", "expire_loss", "supplier_return"]);
    expect(nov.reconciliation.rows).toEqual([
      { key: "stock_in", amount_fen: 0, cost_missing_count: 0 },
      { key: "sale", amount_fen: -100, cost_missing_count: 0 },
      { key: "count", amount_fen: 0, cost_missing_count: 0 },
      { key: "expire_loss", amount_fen: 0, cost_missing_count: 0 },
      { key: "supplier_return", amount_fen: 0, cost_missing_count: 0 },
    ]);
    expect([oct.stock_value_end_fen, nov.reconciliation.stock_value_start_fen, nov.stock_value_end_fen, await storeValue(f.shop.storeId)]).toEqual([1000, 1000, 900, 900]);
    await f.app.close();
  });

  it("07c：金额、笔数含换购；只有换购的日子、只有换购冲销行（金额非零）的日子都列；翻页不重不漏", async () => {
    const f = await redeemBooks();
    const all = (await f.get("/v1/entries/days?before=2026-11-21&limit=31")).days;
    expect(all).toEqual([
      { date: "2026-11-20", count: 2, amount_fen: 1500 },
      { date: "2026-11-19", count: 0, amount_fen: -800 },
      { date: "2026-11-18", count: 3, amount_fen: 1200 },
      { date: "2026-11-10", count: 1, amount_fen: 0 },
      { date: "2026-11-01", count: 0, amount_fen: -500 },
      { date: "2026-10-31", count: 1, amount_fen: 500 },
      { date: "2026-10-30", count: 1, amount_fen: 0 },
    ]);
    // 和日报同一口径
    for (const d of all) {
      const t = await f.get(`/v1/reports/today?date=${d.date}`);
      expect([t.count, t.sold_fen], d.date).toEqual([d.count, d.amount_fen]);
    }
    // 默认 before = 今天（不含）
    expect((await f.get("/v1/entries/days")).days.map((d: any) => d.date)).toEqual(all.slice(1).map((d: any) => d.date));
    for (const size of [1, 2, 3, 6, 7]) {
      const got: any[] = [];
      let before = "2026-11-21";
      for (;;) {
        const page = (await f.get(`/v1/entries/days?before=${before}&limit=${size}`)).days;
        expect(page.length).toBeLessThanOrEqual(size);
        got.push(...page);
        if (page.length < size) break;
        before = page[page.length - 1].date;
      }
      expect(got, `每页 ${size}`).toEqual(all);
    }
    // 「列不列」按加上换购以后的数判：13 日撤销 12 日的卖出（−300），当天又记一笔换购 300 → 金额相抵为 0、笔数 1，照列
    const sale = saleOp([{ pid: f.a, n: 1, price: 300 }], SH("2026-11-12T10:00:00"));
    await f.send(sale.op, voidOp({ batch_id: sale.batch_id }, SH("2026-11-13T10:00:00")), redeemOp(300, SH("2026-11-13T11:00:00")).op);
    expect((await f.get("/v1/entries/days?before=2026-11-14&limit=2")).days).toEqual([
      { date: "2026-11-13", count: 1, amount_fen: 0 },
      { date: "2026-11-12", count: 1, amount_fen: 300 },
    ]);
    await f.app.close();
  });

  it("07c 列不列的边界：只撤销了别天进货的日子（0 笔 ¥0）照旧不列；只有换购冲销行的日子金额非零照列", async () => {
    const s = await setup();
    const a = await s.product({ price: 300, name: "a" });
    await s.send(stockInOp(a, 5, 100, SH("2026-11-10T09:00:00")));
    const si = stockInOp(a, 5, 100, SH("2026-11-11T09:00:00"));
    await s.send(si, voidOp({ entry_id: si.payload.entry_id as string }, SH("2026-11-12T09:00:00")));
    const r = redeemOp(300, SH("2026-11-13T10:00:00"));
    await s.send(r.op, voidOp({ redeem_id: r.redeemId }, SH("2026-11-14T10:00:00")));
    expect((await s.get("/v1/entries/days?before=2026-11-20&limit=31")).days).toEqual([
      { date: "2026-11-14", count: 0, amount_fen: -300 },
      { date: "2026-11-13", count: 1, amount_fen: 300 },
      { date: "2026-11-11", count: 1, amount_fen: 0 },
      { date: "2026-11-10", count: 1, amount_fen: 0 },
    ]);
    await s.app.close();
  });

  it("GET /v1/entries?date= 带 redeems[]：那一天的换购原行（含已撤销的），不含冲销行、不含别的日子，形状同同步下发的 Redeem；收银员照旧 403", async () => {
    const f = await redeemBooks();
    const d18 = await f.get("/v1/entries?date=2026-11-18");
    expect(Object.keys(d18).sort()).toEqual(["batches", "date", "entries", "redeems"]);
    expect(d18.redeems.map((r: any) => [r.id, r.amount_fen, r.reverses_id, r.voided_at])).toEqual([
      [f.r1.redeemId, 100, null, null],
      [f.r2.redeemId, 800, null, "2026-11-19T01:00:00.000Z"],
    ]);
    expect(d18.entries).toHaveLength(1);
    // 19 日只有冲销行：列表为空；20 日两笔（R4 已撤销）
    expect((await f.get("/v1/entries?date=2026-11-19")).redeems).toEqual([]);
    const d20 = await f.get("/v1/entries?date=2026-11-20");
    expect(d20.redeems.map((r: any) => [r.id, r.voided_at !== null])).toEqual([[f.r3.redeemId, false], [f.r4.redeemId, true]]);
    expect(d20.entries).toEqual([]);
    // 和同步拉到的同一行逐键相同（同一个 projection），并符合契约
    const pulled = new Map((await pullAll(f.app, f.boss.token, f.shop.epoch, new Replica())).redeems);
    for (const r of [...d18.redeems, ...d20.redeems]) {
      await expectContract("Redeem", r);
      expect(r.device_label).toBeDefined();
      expect(r).toEqual(pulled.get(r.id));
    }
    // 收银员（哪怕是自己记的换购）不能查
    const cas = await pair(f.app, f.boss.token, "cashier", "小王");
    const mine = redeemOp(100, SH("2026-11-20T11:00:00"));
    const io = shopIO(f.app, cas.token, f.shop.epoch);
    await io.send(mine.op);
    for (const url of ["/v1/entries?date=2026-11-20", "/v1/entries/days", "/v1/reports/today", "/v1/reports/month"]) {
      const res = await f.app.inject({ method: "GET", url, headers: bearer(cas.token) });
      expect([res.statusCode, res.json()], url).toEqual([403, { code: "forbidden" }]);
    }
    // 家用看得到收银员记的那一笔
    expect((await f.get("/v1/entries?date=2026-11-20")).redeems.map((r: any) => r.id)).toEqual([f.r3.redeemId, f.r4.redeemId, mine.redeemId]);
    await f.app.close();
  });

  it("超出手机本地 35 天的换购：按日期查得到，家用凭查到的 id 撤得了，撤销算在撤销那天", async () => {
    const s = await setup();
    const old = redeemOp(800, SH("2026-09-01T10:00:00"));
    await s.send(old.op);
    // 同步拉不到（35 天以外）
    expect((await pullAll(s.app, s.boss.token, s.shop.epoch, new Replica())).redeems.size).toBe(0);
    const got = (await s.get("/v1/entries?date=2026-09-01")).redeems;
    expect(got.map((r: any) => [r.id, r.amount_fen, r.voided_at])).toEqual([[old.redeemId, 800, null]]);
    await s.send(voidOp({ redeem_id: got[0].id }, SH("2026-11-20T10:00:00")));
    expect((await s.get("/v1/entries?date=2026-09-01")).redeems[0].voided_at).toBe("2026-11-20T02:00:00.000Z");
    expect([(await s.get("/v1/reports/month?month=2026-09")).redeem_fen, (await s.get("/v1/reports/today")).redeem_fen]).toEqual([800, -800]);
    await s.app.close();
  });

  it("串店：别的店的换购不进本店的日报、月报、07c、按天流水", async () => {
    const s = await setup();
    const other = await redeemBooks();
    const t = await s.get("/v1/reports/today", "ReportToday");
    expect([t.sold_fen, t.profit_fen, t.redeem_fen, t.count]).toEqual([0, 0, 0, 0]);
    const m = await s.get("/v1/reports/month", "ReportMonth");
    expect([m.sold_fen, m.profit_fen, m.redeem_fen, m.daily.every((d: any) => d.sold_fen === 0 && d.profit_fen === 0)]).toEqual([0, 0, 0, true]);
    expect((await s.get("/v1/entries/days?before=2026-11-21&limit=31")).days).toEqual([]);
    expect((await s.get("/v1/entries?date=2026-11-18")).redeems).toEqual([]);
    // 本店记一笔，别的店的数不变
    await s.send(redeemOp(100, SH("2026-11-20T09:00:00")).op);
    expect((await other.get("/v1/reports/today")).redeem_fen).toBe(1500);
    expect((await s.get("/v1/reports/today")).redeem_fen).toBe(100);
    await s.app.close();
    await other.app.close();
  });

  it("契约：redeem_fen、redeems[] 是纯增量；对账行的 key 枚举没有加（0.1.0 的手机按封闭枚举解码）", async () => {
    const { loadOpenApi } = await import("./helpers/contract.ts");
    const api: any = await loadOpenApi();
    const sc = api.components.schemas;
    expect(sc.ReconRow.properties.key.enum).toEqual(RECON_KEYS);
    for (const name of ["ReportToday", "ReportMonth"]) {
      expect(sc[name].properties.redeem_fen, name).toBeDefined();
      // 不进 required：H10 之前的服务器没有这个键（回退时新版手机不能因此解不出来）
      expect(sc[name].required, name).not.toContain("redeem_fen");
    }
    expect(Object.keys(sc.ReportMonth.properties.daily.items.properties).sort()).toEqual(["date", "profit_fen", "sold_fen"]);
    const day = api.paths["/v1/entries"].get.responses["200"].content["application/json"].schema;
    expect(day.required).toEqual(["date", "entries", "batches"]);
    expect(day.properties.redeems.items).toEqual(sc.Redeem);
  });
});

describe("改进价（H11，§5.2、§5.3）", () => {
  it("上月进货、上月卖出、本月改价：上月的月报、日报、07c 逐字不变；本月多出进货差额、调整和补记，赚了少 162 元；两个月对账等式都成立，月末货值 = 商品投影", async () => {
    const s = await setup();
    const a = await s.product({ price: 10000, name: "酒" });
    const other = await s.product({ price: 300, name: "别的" });
    const si = stockInOp(a, 10, 5800, SH("2026-10-20T09:00:00"));
    await s.send(si, stockInOp(other, 5, 100, SH("2026-10-21T09:00:00")));
    await s.send(saleOp([{ pid: a, n: 6, price: 10000 }, { pid: other, n: 1, price: 300 }], SH("2026-10-25T15:00:00"), 50).op);
    await s.send(saleOp([{ pid: other, n: 1, price: 300 }], SH("2026-11-03T15:00:00")).op);
    const urls = ["/v1/reports/month?month=2026-10", "/v1/reports/today?date=2026-10-20", "/v1/reports/today?date=2026-10-25", "/v1/reports/today?date=2026-11-03", "/v1/entries/days?before=2026-11-20&limit=31"];
    const snap = async () => Promise.all(urls.map((u) => s.get(u)));
    const before = await snap();
    const novBefore = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    const todayBefore = await s.get("/v1/reports/today?date=2026-11-20", "ReportToday");
    expect([before[0].sold_fen, before[0].profit_fen, before[0].stock_value_end_fen]).toEqual([60250, 60250 - 34800 - 100, 23200 + 400]);

    const p = await prod(s.shop.storeId, a);
    const r = op("reprice", { entry_id: randomUUID(), target_entry_id: si.payload.entry_id, product_id: a, unit_cost_fen: 8500, base_ver: Number(p.stock_ver) }, { at: SH("2026-11-20T19:47:00") });
    await s.send(r);

    // 上月：逐字不变
    expect(await snap()).toEqual(before);
    // 本月：卖了不变；赚了少 6 × 27.00；进货行多 270.00（新行 850 − 冲销 580）；期初与调整 −162.00；笔数 + 1
    const nov = await s.get("/v1/reports/month?month=2026-11", "ReportMonth");
    const oct = await s.get("/v1/reports/month?month=2026-10", "ReportMonth");
    expect([nov.sold_fen, nov.profit_fen - novBefore.profit_fen, nov.discount_fen, nov.cost_missing_count]).toEqual([novBefore.sold_fen, -16200, 0, 0]);
    const rows = (m: any) => Object.fromEntries(m.reconciliation.rows.map((x: any) => [x.key, x.amount_fen]));
    expect([rows(nov).stock_in - rows(novBefore).stock_in, rows(nov).opening_and_adjust, rows(novBefore).opening_and_adjust, rows(nov).sale]).toEqual([27000, -16200, undefined, rows(novBefore).sale]);
    expect(nov.reconciliation.stock_value_start_fen).toBe(oct.stock_value_end_fen);
    expect(nov.stock_value_end_fen - novBefore.stock_value_end_fen).toBe(27000 - 16200);
    expect(nov.stock_value_end_fen).toBe(await storeValue(s.shop.storeId));
    for (const m of [oct, nov]) {
      const rec = m.reconciliation;
      expect(rec.stock_value_start_fen + rec.rows.reduce((x: number, y: any) => x + y.amount_fen, 0)).toBe(rec.stock_value_end_fen);
      for (const x of rec.rows) expect(RECON_KEYS).toContain(x.key);
    }
    // 和从流水按定义重算的一致
    const es = await allEntries(tdb, s.shop.storeId);
    expectMonthMatches(oct, recompute(es, "2026-10"));
    expectMonthMatches(nov, recompute(es, "2026-11"));
    expect(nov.daily.reduce((x: number, d: any) => x + d.profit_fen, 0)).toBe(nov.profit_fen);
    // 今天的账：补记算在今天（赚了 −162.00），笔数 + 1，卖了不变；07c 列出今天
    const today = await s.get("/v1/reports/today?date=2026-11-20", "ReportToday");
    expect([today.sold_fen, today.profit_fen - todayBefore.profit_fen, today.count - todayBefore.count]).toEqual([todayBefore.sold_fen, -16200, 1]);
    expect((await s.get("/v1/entries/days?before=2026-11-21&limit=1")).days).toEqual([{ date: "2026-11-20", count: 1, amount_fen: 0 }]);
    // 记的账（07a）：原来那天的进货还在、带 voided_at；今天列出新行
    const d1020 = (await s.get("/v1/entries?date=2026-10-20")).entries;
    expect(d1020.map((e: any) => [e.id, e.type, e.voided_at !== null, e.unit_cost_fen])).toEqual([[si.payload.entry_id, "stock_in", true, 5800]]);
    const d1120 = (await s.get("/v1/entries?date=2026-11-20")).entries;
    expect(d1120.find((e: any) => e.id === r.payload.entry_id)).toMatchObject({ type: "stock_in", unit_cost_fen: 8500, amount_fen: 85000, voided_at: null });
    expect(d1120.every((e: any) => e.reverses_entry_id === null)).toBe(true);
    await s.app.close();
  });
});

describe("性能", () => {
  it("redeems 上有 (store_id, occurred_at) 的索引（0008 的 redeems_occurred_idx）：报表、07c、按天流水对换购的查询都按店和时间筛", async () => {
    const r = await sql<{ indexname: string; indexdef: string }>`SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = ${tdb.schema} AND tablename = 'redeems'`.execute(tdb.kysely);
    expect(r.rows.find((x) => x.indexname === "redeems_occurred_idx")?.indexdef).toMatch(/\(store_id, occurred_at\)$/);
  });

  it("一个月 1 万条流水时月报 < 300 ms", async () => {
    const s = await setup();
    const ps: string[] = [];
    for (let i = 0; i < 10; i++) ps.push(await s.product({ price: 300, name: `p${i}` }));
    await s.send(...ps.map((p) => stockInOp(p, 99_999, 100, SH("2026-10-31T08:00:00"))));
    // 50 批 × 200 行 = 10,000 条卖出流水，散在 11 月 1–20 日
    for (let b = 0; b < 50; b++) {
      const day = String((b % 20) + 1).padStart(2, "0");
      const lines = Array.from({ length: 200 }, (_, i) => ({ pid: ps[i % 10]!, n: 1, price: 300 }));
      await s.send(saleOp(lines, SH(`2026-11-${day}T${String(8 + (b % 12)).padStart(2, "0")}:00:00`), 10).op);
    }
    const n = await tdb.kysely.selectFrom("entries").select((eb) => eb.fn.countAll<string>().as("n")).where("store_id", "=", s.shop.storeId).executeTakeFirstOrThrow();
    expect(Number(n.n)).toBe(10_010);
    await s.get("/v1/reports/month?month=2026-11"); // 预热
    const times: number[] = [];
    for (let i = 0; i < 5; i++) {
      const t0 = performance.now();
      const m = await s.get("/v1/reports/month?month=2026-11");
      times.push(performance.now() - t0);
      expect(m.sold_fen).toBe(10_000 * 300 - 50 * 10);
    }
    times.sort((x, y) => x - y);
    console.log(`月报耗时（ms）：${times.map((x) => x.toFixed(1)).join(", ")}`);
    expect(times[2]!).toBeLessThan(300);
  }, 120_000);
});
