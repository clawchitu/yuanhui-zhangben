// H10 换购（§3.3 redeems、§4.2、§4.3 redeem / void.target.redeem_id、§6.1、§14 H10）：服务端写路径、拉取、权限、清除。
// 报表 / 导出不在这里（PR2）。
import { readFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { resolve } from "node:path";
import fc from "fast-check";
import { sql } from "kysely";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createTestDb, type TestDb } from "./helpers/db.ts";
import { bearer, errorLog, login, makeApp, makeLoginShop, pair, TestClock } from "./helpers/auth.ts";
import { CONTRACTS_DIR, loadOpenApi, validatorFor } from "./helpers/contract.ts";
import { allKeys, expectContract, op, pullAll, sync, syncOk, upsertFull } from "./helpers/sync.ts";
import { assertDbLedger, makeFastShop, makeTokenDevice } from "./helpers/ledger.ts";
import { derivedId } from "../src/ledger/ids.ts";
import { withStoreLock } from "../src/sync/lock.ts";
import { wipeStoreData } from "../src/demo/wipe.ts";

let tdb: TestDb;
beforeAll(async () => {
  tdb = await createTestDb();
});
afterAll(() => tdb.drop());

type Op = ReturnType<typeof op>;
const AT = "2026-11-20T01:59:00Z"; // 服务器时钟（TestClock）是 02:00Z = 上海 11-20 10:00
const redeemOp = (amount_fen: unknown, o: { id?: string; redeemId?: string; at?: string } = {}) =>
  op("redeem", { redeem_id: o.redeemId ?? randomUUID(), amount_fen }, { id: o.id, at: o.at ?? AT });
const rid = (o: Op) => o.payload.redeem_id as string;
const voidRedeem = (redeemId: string, at = "2026-11-20T01:59:30Z", id?: string) => op("void", { target: { redeem_id: redeemId } }, { at, id });

async function setup() {
  const shop = await makeLoginShop(tdb);
  const clock = new TestClock();
  const log = errorLog();
  const app = makeApp(tdb, { clock, logStream: log.stream });
  const boss = await login(app, shop.username);
  const sendAs = async (token: string, ...ops: Op[]) => (await syncOk(app, token, { epoch: shop.epoch, ops, pull: false })).results;
  const send = (...ops: Op[]) => sendAs(boss.token, ...ops);
  return { shop, clock, app, boss, send, sendAs, log };
}
const redeemsOf = (storeId: string) => tdb.kysely.selectFrom("redeems").selectAll().where("store_id", "=", storeId).orderBy("rev").execute();
const opRow = (storeId: string, id: string) => tdb.kysely.selectFrom("ops").selectAll().where("store_id", "=", storeId).where("id", "=", id).executeTakeFirst();
/** entries 和 products 的全量快照：换购不许碰这两张表 */
async function booksOf(storeId: string) {
  const q = async (t: "entries" | "products" | "sale_batches" | "stock_lots") =>
    (await sql<{ j: unknown }>`SELECT to_jsonb(x) AS j FROM ${sql.table(t)} x WHERE store_id = ${storeId} ORDER BY id`.execute(tdb.kysely)).rows;
  return { entries: await q("entries"), products: await q("products"), batches: await q("sale_batches"), lots: await q("stock_lots") };
}

describe("换购入账", () => {
  it("写一行 redeems（金额、设备、时间、op_id、rev 取自本店的号），不碰 entries / products / 批次；幂等重放返回第一次的结果（I5、I8）", async () => {
    const { shop, app, boss, send } = await setup();
    const u = upsertFull();
    await send(u, op("opening", { entry_id: randomUUID(), product_id: u.payload.product_id, counted_qty: 5, unit_cost_fen: 100 }, { at: AT }));
    const before = await booksOf(shop.storeId);
    const revBefore = Number((await tdb.kysely.selectFrom("stores").select("rev").where("id", "=", shop.storeId).executeTakeFirstOrThrow()).rev);
    const r = redeemOp(800);
    expect(await send(r)).toEqual([{ id: r.id, status: "applied" }]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ id: rid(r), op_id: r.id, reverses_id: null, amount_fen: "800", device_id: boss.deviceId, voided_at: null, voided_by_device: null, flags: {} });
    expect(rows[0]!.occurred_at.toISOString()).toBe("2026-11-20T01:59:00.000Z");
    expect(rows[0]!.received_at.toISOString()).toBe("2026-11-20T02:00:00.000Z");
    expect(Number(rows[0]!.rev)).toBe(revBefore + 1);
    expect(await booksOf(shop.storeId)).toEqual(before);
    // 重放：同 id 同内容，三次都返回第一次的结果，库里还是一行
    for (let i = 0; i < 3; i++) expect(await send(r)).toEqual([{ id: r.id, status: "applied", replayed: true }]);
    expect(await redeemsOf(shop.storeId)).toHaveLength(1);
    expect((await opRow(shop.storeId, r.id))!.type).toBe("redeem");
    await app.close();
  });

  it("同一个 op id 内容不同 → id_conflict，不应用；redeem_id 已被占用（另一个 op）→ rejected invalid 并留档，不是 500，原来那笔不变", async () => {
    const { shop, app, send, log } = await setup();
    const r = redeemOp(800);
    await send(r);
    const conflict = { ...r, payload: { ...r.payload, amount_fen: 900 } };
    expect(await send(conflict)).toEqual([{ id: r.id, status: "rejected", code: "id_conflict" }]);
    const dup = redeemOp(100, { redeemId: rid(r) });
    const dupUpper = redeemOp(100, { redeemId: rid(r).toUpperCase() });
    expect(await send(dup, dupUpper)).toEqual([dup, dupUpper].map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    expect((await opRow(shop.storeId, dup.id))!).toMatchObject({ status: "rejected", reject_code: "invalid" });
    expect(await send(dup)).toEqual([{ id: dup.id, status: "rejected", code: "invalid", replayed: true }]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows.map((x) => [x.id, x.amount_fen])).toEqual([[rid(r), "800"]]);
    expect(log.lines).toEqual([]);
    await app.close();
  });

  it("金额 0、负数、超限、小数、字符串、缺字段、带商品字段 → rejected invalid 并留档，不写行；1 分和 99,999,999 分能记", async () => {
    const { shop, app, send } = await setup();
    const bad = [
      redeemOp(0),
      redeemOp(-100),
      redeemOp(100_000_000),
      redeemOp(8.5),
      redeemOp("800"),
      op("redeem", { redeem_id: randomUUID() }, { at: AT }),
      op("redeem", { amount_fen: 800 }, { at: AT }),
      op("redeem", { redeem_id: randomUUID(), amount_fen: 800, product_id: randomUUID() }, { at: AT }),
      op("redeem", { redeem_id: "not-a-uuid", amount_fen: 800 }, { at: AT }),
    ];
    expect(await send(...bad)).toEqual(bad.map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    expect(await redeemsOf(shop.storeId)).toHaveLength(0);
    for (const o of bad) expect((await opRow(shop.storeId, o.id))!.reject_code).toBe("invalid");
    const ok = [redeemOp(1), redeemOp(99_999_999)];
    expect(await send(...ok)).toEqual(ok.map((o) => ({ id: o.id, status: "applied" })));
    expect((await redeemsOf(shop.storeId)).map((x) => x.amount_fen)).toEqual(["1", "99999999"]);
    await app.close();
  });

  it("limits.json 的 redeem 向量（0、1、上限、超限）：服务器逐条按 expected 收 / 拒", async () => {
    const { app, send } = await setup();
    const vectors = JSON.parse(readFileSync(resolve(CONTRACTS_DIR, "vectors/limits.json"), "utf8")) as {
      cases: Array<{ id: string; op_type: string; fields: { amount_fen: number }; expected: "ok" | "invalid" }>;
    };
    const cases = vectors.cases.filter((c) => c.op_type === "redeem");
    expect(cases.map((c) => [c.fields.amount_fen, c.expected])).toEqual([[0, "invalid"], [1, "ok"], [99_999_999, "ok"], [100_000_000, "invalid"]]);
    for (const c of cases) {
      const o = redeemOp(c.fields.amount_fen);
      expect(await send(o), c.id).toEqual([c.expected === "ok" ? { id: o.id, status: "applied" } : { id: o.id, status: "rejected", code: "invalid" }]);
    }
    await app.close();
  });

  it("手机时钟超前 5 分钟以上：occurred_at 改成服务器收到的时间，flags.clock_adjusted（同流水，§4.4）", async () => {
    const { shop, app, send } = await setup();
    await send(redeemOp(500, { at: "2026-11-20T03:00:00Z" }));
    const [row] = await redeemsOf(shop.storeId);
    expect(row!.occurred_at.toISOString()).toBe("2026-11-20T02:00:00.000Z");
    expect(row!.flags).toMatchObject({ clock_adjusted: true });
    await app.close();
  });
});

describe("撤销换购（void.target.redeem_id）", () => {
  it("原行打 voided_at / voided_by_device、rev 变大；加一行冲销（派生 id、金额取反、reverses_id 指向原行、occurred_at = 撤销时间）；不碰 entries / products", async () => {
    const { shop, app, boss, send } = await setup();
    const u = upsertFull();
    await send(u, op("opening", { entry_id: randomUUID(), product_id: u.payload.product_id, counted_qty: 5, unit_cost_fen: 100 }, { at: AT }));
    const r = redeemOp(800);
    const keep = redeemOp(100);
    await send(r, keep);
    const before = await booksOf(shop.storeId);
    const [orig0] = await redeemsOf(shop.storeId);
    const v = voidRedeem(rid(r));
    expect(await send(v)).toEqual([{ id: v.id, status: "applied" }]);
    const rows = await redeemsOf(shop.storeId);
    const orig = rows.find((x) => x.id === rid(r))!;
    const rev = rows.find((x) => x.reverses_id !== null)!;
    expect(rows).toHaveLength(3);
    expect(orig.voided_at!.toISOString()).toBe("2026-11-20T01:59:30.000Z");
    expect(orig.voided_by_device).toBe(boss.deviceId);
    expect(Number(orig.rev)).toBeGreaterThan(Number(orig0!.rev));
    expect(orig.amount_fen).toBe("800");
    expect(rev).toMatchObject({ id: derivedId(shop.storeId, "redeem", v.id), reverses_id: rid(r), amount_fen: "-800", op_id: v.id, device_id: boss.deviceId, voided_at: null });
    expect(rev.occurred_at.toISOString()).toBe("2026-11-20T01:59:30.000Z");
    expect(rows.find((x) => x.id === rid(keep))!.voided_at).toBeNull();
    expect(await booksOf(shop.storeId)).toEqual(before);
    // 重放：返回第一次的结果，不多写行
    expect(await send(v)).toEqual([{ id: v.id, status: "applied", replayed: true }]);
    expect(await redeemsOf(shop.storeId)).toHaveLength(3);
    await app.close();
  });

  it("撤销两次（另一个 void op）：第二次 applied、无操作，仍然只有一行冲销（同卖出的撤销两次，§4.4）", async () => {
    const { shop, app, send } = await setup();
    const r = redeemOp(800);
    await send(r, voidRedeem(rid(r)));
    const snap = await redeemsOf(shop.storeId);
    const again = voidRedeem(rid(r), "2026-11-20T01:59:45Z");
    expect(await send(again)).toEqual([{ id: again.id, status: "applied" }]);
    expect(await redeemsOf(shop.storeId)).toEqual(snap);
    expect(snap.reduce((s, x) => s + Number(x.amount_fen), 0)).toBe(0);
    await app.close();
  });

  it("跨天撤销：冲销行的 occurred_at 是撤销时间（算在撤销那天），原行的 occurred_at 不变", async () => {
    const { shop, app, clock, send } = await setup();
    const r = redeemOp(800, { at: "2026-11-19T10:00:00Z" }); // 上海 11-19 18:00
    await send(r);
    clock.advance(2 * 86_400_000); // 服务器到了上海 11-22 10:00
    const v = voidRedeem(rid(r), "2026-11-22T01:30:00Z");
    expect(await send(v)).toEqual([{ id: v.id, status: "applied" }]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows.map((x) => [x.reverses_id, x.amount_fen, x.occurred_at.toISOString()]).sort()).toEqual([
      [null, "800", "2026-11-19T10:00:00.000Z"],
      [rid(r), "-800", "2026-11-22T01:30:00.000Z"],
    ].sort());
    await app.close();
  });

  it("找不到的 redeem_id、目标是冲销行、冲销行的派生 id 已被占用 → rejected invalid 并留档，不是 500，什么都不改", async () => {
    const { shop, app, send, log } = await setup();
    const r = redeemOp(800);
    const v = voidRedeem(rid(r));
    await send(r, v);
    const reversalId = derivedId(shop.storeId, "redeem", v.id);
    const bad = [voidRedeem(randomUUID()), voidRedeem(reversalId)];
    expect(await send(...bad)).toEqual(bad.map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    // 手机事先算好「某个 void op 的冲销行 id」并先占住它：那次撤销拒 invalid，原行不变（不许主键冲突变 500）
    const target = redeemOp(300);
    const voidId = randomUUID();
    const squat = redeemOp(1, { redeemId: derivedId(shop.storeId, "redeem", voidId) });
    const blocked = voidRedeem(rid(target), undefined, voidId);
    expect(await send(target, squat, blocked)).toEqual([
      { id: target.id, status: "applied" },
      { id: squat.id, status: "applied" },
      { id: blocked.id, status: "rejected", code: "invalid" },
    ]);
    expect((await redeemsOf(shop.storeId)).find((x) => x.id === rid(target))!.voided_at).toBeNull();
    for (const o of [...bad, blocked]) expect((await opRow(shop.storeId, o.id))!.reject_code).toBe("invalid");
    // target 同时带两个键、redeem_id 不是 uuid：schema 拒
    const malformed = [op("void", { target: { redeem_id: rid(target), entry_id: randomUUID() } }, { at: AT }), op("void", { target: { redeem_id: "x" } }, { at: AT })];
    expect(await send(...malformed)).toEqual(malformed.map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    expect(log.lines).toEqual([]);
    await app.close();
  });

  it("redeem_id 和流水 / 卖出单的 id 各管各的：拿 entry_id、batch_id 当 redeem_id 撤（反过来也一样）→ invalid，不会撤错东西", async () => {
    const { shop, app, send } = await setup();
    const u = upsertFull();
    const pid = u.payload.product_id as string;
    const entryId = randomUUID();
    const batchId = randomUUID();
    const r = redeemOp(800);
    await send(
      u,
      op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 5, unit_cost_fen: 100 }, { at: AT }),
      op("sale_batch", { batch_id: batchId, paid_total_fen: 300, lines: [{ entry_id: entryId, product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: 1, unit_price_fen: 300 }] }, { at: AT }),
      r,
    );
    const before = { books: await booksOf(shop.storeId), redeems: await redeemsOf(shop.storeId) };
    const bad = [voidRedeem(entryId), voidRedeem(batchId), op("void", { target: { entry_id: rid(r) } }, { at: AT }), op("void", { target: { batch_id: rid(r) } }, { at: AT })];
    expect(await send(...bad)).toEqual(bad.map((o) => ({ id: o.id, status: "rejected", code: "invalid" })));
    expect({ books: await booksOf(shop.storeId), redeems: await redeemsOf(shop.storeId) }).toEqual(before);
    await assertDbLedger(tdb.kysely, shop.storeId, pid);
    await app.close();
  });
});

describe("收银员（§6.1：同卖出）", () => {
  async function withCashier() {
    const s = await setup();
    const cas = await pair(s.app, s.boss.token, "cashier", "小王");
    const cas2 = await pair(s.app, s.boss.token, "cashier", "小李");
    return { ...s, cas, cas2 };
  }

  it("能记换购；只拉到本机最近 2 天的换购，别的手机的、更早的都没有；行里没有成本键，和家用同形；家用拉到全店 35 天内的", async () => {
    const { shop, app, boss, cas, cas2, sendAs } = await withCashier();
    const mine = { today: redeemOp(800), yesterday: redeemOp(500, { at: "2026-11-18T16:00:00Z" }), old: redeemOp(300, { at: "2026-11-18T15:00:00Z" }) };
    expect(await sendAs(cas.token, mine.today, mine.yesterday, mine.old)).toEqual(Object.values(mine).map((o) => ({ id: o.id, status: "applied" })));
    const other = redeemOp(100);
    await sendAs(cas2.token, other);
    const bossOps = { today: redeemOp(1500), d30: redeemOp(200, { at: "2026-10-21T02:00:00Z" }), d40: redeemOp(200, { at: "2026-10-11T02:00:00Z" }) };
    await sendAs(boss.token, ...Object.values(bossOps));

    const c = await pullAll(app, cas.token, shop.epoch);
    expect([...c.redeems.keys()].sort()).toEqual([rid(mine.today), rid(mine.yesterday)].sort());
    const f = await pullAll(app, boss.token, shop.epoch);
    expect([...f.redeems.keys()].sort()).toEqual([mine.today, mine.yesterday, mine.old, other, bossOps.today, bossOps.d30].map(rid).sort());
    // 同形：同一行家用和收银员拿到的一模一样；键只有契约 Redeem 的那些，没有任何成本 / 货值相关的键
    expect(c.redeems.get(rid(mine.today))).toEqual(f.redeems.get(rid(mine.today)));
    expect(c.redeems.get(rid(mine.today))).toEqual({
      id: rid(mine.today), op_id: mine.today.id, reverses_id: null, amount_fen: 800, device_id: cas.deviceId, device_label: "小王",
      occurred_at: "2026-11-20T01:59:00.000Z", received_at: "2026-11-20T02:00:00.000Z", voided_at: null, flags: {}, rev: expect.any(Number),
    });
    const keys = [...allKeys([...c.redeems.values()])];
    expect(keys.filter((k) => /cost|cogs|value|stock|private/.test(k))).toEqual([]);
    await app.close();
  });

  it("撤本机当天的换购可以；撤别的手机的 → forbidden；隔天（按服务器收到撤销的时间，不信手机）→ forbidden；家用都能撤", async () => {
    const { shop, app, boss, clock, cas, cas2, sendAs } = await withCashier();
    const mine = redeemOp(800);
    const mine2 = redeemOp(600);
    const others = redeemOp(100);
    const bossR = redeemOp(1500);
    await sendAs(cas.token, mine, mine2);
    await sendAs(cas2.token, others);
    await sendAs(boss.token, bossR);
    const denied = [voidRedeem(rid(others)), voidRedeem(rid(bossR)), voidRedeem(randomUUID())];
    expect(await sendAs(cas.token, ...denied)).toEqual(denied.map((o) => ({ id: o.id, status: "rejected", code: "forbidden" })));
    const ok = voidRedeem(rid(mine));
    expect(await sendAs(cas.token, ok)).toEqual([{ id: ok.id, status: "applied" }]);
    // 第二天：手机把撤销的 occurred_at 写成昨天也没用
    clock.advance(86_400_000);
    const late = voidRedeem(rid(mine2), "2026-11-20T02:30:00Z");
    expect(await sendAs(cas.token, late)).toEqual([{ id: late.id, status: "rejected", code: "forbidden" }]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows.filter((x) => x.voided_at !== null).map((x) => x.id)).toEqual([rid(mine)]);
    // 家用不受这两个条件限制
    const byBoss = [voidRedeem(rid(mine2), "2026-11-21T01:00:00Z"), voidRedeem(rid(others), "2026-11-21T01:00:00Z")];
    expect(await sendAs(boss.token, ...byBoss)).toEqual(byBoss.map((o) => ({ id: o.id, status: "applied" })));
    // 收银员本机的换购被家用手机撤销：收银员下次拉取收到原行的 voided_at（冲销行是家用那台记的，不发给收银员）
    const c = await pullAll(app, cas.token, shop.epoch);
    expect(c.redeems.get(rid(mine2))).toMatchObject({ voided_at: "2026-11-21T01:00:00.000Z", amount_fen: 600 });
    expect([...c.redeems.values()].filter((x) => x.reverses_id !== null).map((x) => x.reverses_id)).toEqual([rid(mine)]);
    await app.close();
  });
});

describe("被踢设备（§4.5：换购同卖出，撤销暂存）", () => {
  async function kicked(role: "family" | "cashier") {
    const s = await setup();
    const phone = await pair(s.app, s.boss.token, role, "旧手机");
    const before = redeemOp(800, { at: "2026-11-20T01:00:00Z" });
    await s.sendAs(phone.token, before);
    const bossR = redeemOp(1500, { at: "2026-11-20T01:00:00Z" });
    await s.send(bossR);
    const k = await s.app.inject({ method: "POST", url: `/v1/devices/${phone.deviceId}/revoke`, headers: bearer(s.boss.token) });
    expect(k.statusCode).toBe(204);
    s.clock.advance(3600_000);
    const held = async () => (await s.app.inject({ method: "GET", url: "/v1/held-ops", headers: bearer(s.boss.token) })).json().held as Array<Record<string, unknown>>;
    const resolve_ = (id: string, action: "accept" | "discard") =>
      s.app.inject({ method: "POST", url: `/v1/held-ops/${id}/resolve`, headers: bearer(s.boss.token), payload: { action } });
    return { ...s, phone, before, bossR, held, resolve: resolve_ };
  }

  it("补传被踢前的换购：直接入账、打 late_from_revoked；被踢后的 → forbidden，不写行；超过 30 天 → forbidden", async () => {
    const { shop, app, clock, phone, sendAs } = await kicked("cashier");
    const early = redeemOp(500, { at: "2026-11-20T01:30:00Z" });
    const after = redeemOp(700, { at: "2026-11-20T02:30:00Z" });
    expect(await sendAs(phone.token, early, after)).toEqual([{ id: early.id, status: "applied" }, { id: after.id, status: "rejected", code: "forbidden" }]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows.find((x) => x.id === rid(early))).toMatchObject({ amount_fen: "500", device_id: phone.deviceId, flags: { late_from_revoked: true } });
    expect(rows.find((x) => x.id === rid(after))).toBeUndefined();
    clock.advance(31 * 86_400_000);
    const tooLate = redeemOp(900, { at: "2026-11-20T01:40:00Z" });
    expect(await sendAs(phone.token, tooLate)).toEqual([{ id: tooLate.id, status: "rejected", code: "forbidden" }]);
    await app.close();
  });

  it("补传的撤销换购是 held、不入账；held-ops 列出（符合契约，旧版家用机能解）；「记上」才撤销，冲销行记在被踢的那台上；重发拿到 applied", async () => {
    const { shop, app, phone, before, sendAs, held, resolve: res } = await kicked("family");
    const v = voidRedeem(rid(before), "2026-11-20T01:30:00Z");
    expect(await sendAs(phone.token, v)).toEqual([{ id: v.id, status: "held" }]);
    expect((await redeemsOf(shop.storeId)).find((x) => x.id === rid(before))!.voided_at).toBeNull();
    const list = await held();
    expect(list).toHaveLength(1);
    await expectContract("HeldOp", list[0]);
    expect(list[0]).toMatchObject({ id: v.id, type: "void", device_id: phone.deviceId, can_accept: true, payload: { target: { redeem_id: rid(before) } } });
    // 0.1.0 的 HeldOp 解码（ios HeldAPI.swift）：这些键都在、类型没变；type 是它认识的 "void"；payload 只当原样 JSON 存，
    // 里面只有字符串（RawJSON 解得了）。它不认识 target.redeem_id，面板上显示成一行「撤销」，能点「记上 / 不要」
    const h = list[0]!;
    expect(Object.keys(h).sort()).toEqual(["can_accept", "device_id", "device_label", "device_role", "id", "occurred_at", "payload", "type"]);
    expect([typeof h.id, typeof h.device_id, typeof h.device_label, typeof h.type, typeof h.occurred_at, typeof h.can_accept]).toEqual(["string", "string", "string", "string", "string", "boolean"]);
    expect(OLD_OP_TYPES).toContain(h.type);
    const r = await res(v.id, "accept");
    expect([r.statusCode, r.json().status]).toEqual([200, "applied"]);
    const rows = await redeemsOf(shop.storeId);
    expect(rows.find((x) => x.id === rid(before))!.voided_at!.toISOString()).toBe("2026-11-20T01:30:00.000Z");
    expect(rows.find((x) => x.reverses_id === rid(before))).toMatchObject({ amount_fen: "-800", device_id: phone.deviceId, flags: { late_from_revoked: true } });
    expect(await held()).toEqual([]);
    expect((await sendAs(phone.token, v))[0]).toMatchObject({ id: v.id, status: "applied", replayed: true });
    await app.close();
  });

  it("「不要」：rejected / discarded，换购不动；暂存期间换购已被别人撤了，再「记上」是无操作（撤销两次）", async () => {
    const { shop, app, phone, before, send, sendAs, held, resolve: res } = await kicked("family");
    const v1 = voidRedeem(rid(before), "2026-11-20T01:30:00Z");
    await sendAs(phone.token, v1);
    expect((await res(v1.id, "discard")).json()).toMatchObject({ status: "rejected", code: "discarded" });
    expect((await redeemsOf(shop.storeId)).find((x) => x.id === rid(before))!.voided_at).toBeNull();
    const v2 = voidRedeem(rid(before), "2026-11-20T01:31:00Z");
    await sendAs(phone.token, v2);
    await send(voidRedeem(rid(before), "2026-11-20T02:50:00Z"));
    const snap = await redeemsOf(shop.storeId);
    expect((await res(v2.id, "accept")).json()).toMatchObject({ status: "applied" });
    expect(await redeemsOf(shop.storeId)).toEqual(snap);
    expect(await held()).toEqual([]);
    await app.close();
  });

  it("被踢的收银员补传「撤别的手机的换购」：被踢前的身份做不了（T37）→ forbidden，不进暂存；撤本机的 → held，能记上", async () => {
    const { app, phone, before, bossR, sendAs, held } = await kicked("cashier");
    const notMine = voidRedeem(rid(bossR), "2026-11-20T01:30:00Z");
    const mine = voidRedeem(rid(before), "2026-11-20T01:30:00Z");
    expect(await sendAs(phone.token, notMine, mine)).toEqual([{ id: notMine.id, status: "rejected", code: "forbidden" }, { id: mine.id, status: "held" }]);
    expect((await held()).map((h) => [h.id, h.can_accept, h.device_role])).toEqual([[mine.id, true, "cashier"]]);
    await app.close();
  });
});

/** TestFlight 上 0.1.0 认识的 op 类型（ios OpType，H10 之前） */
const OLD_OP_TYPES = ["sale_batch", "void", "product_upsert", "product_edit", "barcode_link", "barcode_unlink", "stock_in", "opening", "product_review_complete", "count", "expiry_dispose", "lot_snooze"];

describe("旧版 App（0.1.0，不认识换购）", () => {
  it("旧版形状的请求（不带任何新东西）：响应比 H10 之前只多 changes.redeems 一个键；去掉它以后整个响应符合 H10 之前的契约；流水、批次里没有新类型、新键", async () => {
    const { shop, app, boss, send } = await setup();
    const u = upsertFull();
    const pid = u.payload.product_id as string;
    const r = redeemOp(800);
    await send(
      u,
      op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 5, unit_cost_fen: 100 }, { at: AT }),
      op("sale_batch", { batch_id: randomUUID(), paid_total_fen: 300, lines: [{ entry_id: randomUUID(), product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: 1, unit_price_fen: 300 }] }, { at: AT }),
      r,
      redeemOp(500),
      voidRedeem(rid(r)),
    );
    // H10 之前的 SyncResponse：现在的契约去掉 changes.redeems（required 和 properties 都去掉），additionalProperties 仍是 false
    const api = await loadOpenApi();
    const old = structuredClone(api.components.schemas.SyncResponse);
    delete old.properties.changes.properties.redeems;
    old.properties.changes.required = old.properties.changes.required.filter((k: string) => k !== "redeems");
    expect(old.properties.changes.required).toEqual(["products", "barcodes", "removed", "entries", "batches", "lots"]);
    expect(old.properties.changes.additionalProperties).toBe(false);
    const validOld = validatorFor(old);

    for (const pull of [true, false]) {
      // 0.1.0 的请求体：epoch、cursors、ops、app_build（、pull）
      const res = await sync(app, boss.token, { epoch: shop.epoch, cursors: { catalog: 0, ledger: 0 }, ops: [], app_build: 1, pull });
      expect(res.status).toBe(200);
      const body = res.body;
      // 原样（带 redeems）按旧契约校验：唯一的错是 changes 多了 redeems 这一个键
      expect(validOld(body)).toBe(false);
      expect(validOld.errors!.map((e) => [e.instancePath, e.keyword, (e.params as { additionalProperty?: string }).additionalProperty])).toEqual([["/changes", "additionalProperties", "redeems"]]);
      // 旧版解码器忽略不认识的键（Swift Decodable）：去掉以后完全符合旧契约
      const { redeems, ...changes } = body.changes;
      expect(validOld({ ...body, changes }), JSON.stringify(validOld.errors)).toBe(true);
      expect(redeems).toHaveLength(pull ? 3 : 0);
      if (pull) {
        // 换购没有混进旧版会严格解码的数组：流水还是那两行、类型都是旧枚举里的，批次一个
        expect(body.changes.entries.map((e: { type: string }) => e.type).sort()).toEqual(["opening", "sale"]);
        expect(body.changes.batches).toHaveLength(1);
        expect(body.changes.removed).toEqual([]);
      }
    }
    await app.close();
  });
});

describe("拉取分页（I7）", () => {
  it("换购和流水、批次共用 ledger 游标和 rev：页大小 1、2、3、7 逐页拉取 = 一次拉完，不漏不重；每页不超过页大小；撤销后的新版本覆盖旧版本", async () => {
    const { shop, app, boss, send } = await setup();
    const u = upsertFull();
    const pid = u.payload.product_id as string;
    await send(u, op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 50, unit_cost_fen: 100 }, { at: AT }));
    const rs: Op[] = [];
    for (let i = 0; i < 9; i++) {
      const r = redeemOp(100 + i);
      rs.push(r);
      await send(
        r,
        op("sale_batch", { batch_id: randomUUID(), paid_total_fen: 300, lines: [{ entry_id: randomUUID(), product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: 1, unit_price_fen: 300 }] }, { at: AT }),
        ...(i % 3 === 0 ? [voidRedeem(rid(r))] : []),
      );
    }
    const once = await pullAll(app, boss.token, shop.epoch);
    expect(once.redeems.size).toBe(12);
    expect([...once.redeems.values()].filter((x) => x.voided_at !== null)).toHaveLength(3);
    for (const size of [1, 2, 3, 7]) {
      const small = makeApp(tdb, { clock: new TestClock(), syncPageSize: size });
      let cursors = { catalog: 0, ledger: 0 };
      const replica = new (await import("./helpers/sync.ts")).Replica();
      for (;;) {
        const b = await syncOk(small, boss.token, { epoch: shop.epoch, cursors });
        expect(b.changes.entries.length + b.changes.batches.length + b.changes.lots.length + b.changes.redeems.length).toBeLessThanOrEqual(size);
        replica.apply(b);
        cursors = b.cursors;
        if (!b.has_more.catalog && !b.has_more.ledger) break;
      }
      await small.close();
      expect(replica.snapshot(), `页大小 ${size}`).toEqual(once.snapshot());
      expect(replica.duplicates()).toEqual([]);
    }
    // 增量：拉完以后再撤一笔，只收到原行的新版本和冲销行
    await send(voidRedeem(rid(rs[1]!)));
    const inc = await syncOk(app, boss.token, { epoch: shop.epoch, cursors: once.cursors });
    expect(inc.changes.redeems.map((x: { id: string; reverses_id: string | null }) => x.reverses_id ?? x.id).sort()).toEqual([rid(rs[1]!), rid(rs[1]!)]);
    expect(inc.changes.entries).toEqual([]);
    await app.close();
  });
});

describe("串店（§6.1、12.3 第 3 条）", () => {
  it("B 店撤 A 店的 redeem_id → invalid，A 店不变；B 店用同一个 redeem_id 记自己的 → 各是各的行；B 店拉不到 A 店的换购", async () => {
    const a = await setup();
    const b = await setup();
    const ra = redeemOp(800);
    await a.send(ra);
    const beforeA = await redeemsOf(a.shop.storeId);
    const attack = voidRedeem(rid(ra));
    expect(await b.send(attack)).toEqual([{ id: attack.id, status: "rejected", code: "invalid" }]);
    // B 店的收银员也一样（权限判断只在本店里找那笔换购：找不到 → forbidden）
    const casB = await pair(b.app, b.boss.token, "cashier", "小王");
    const attack2 = voidRedeem(rid(ra));
    expect(await b.sendAs(casB.token, attack2)).toEqual([{ id: attack2.id, status: "rejected", code: "forbidden" }]);
    // 同一个 redeem_id、同一个 op id 在 B 店是新行
    const rb = redeemOp(100, { redeemId: rid(ra), id: ra.id });
    expect(await b.send(rb)).toEqual([{ id: rb.id, status: "applied" }]);
    const vb = voidRedeem(rid(ra));
    expect(await b.send(vb)).toEqual([{ id: vb.id, status: "applied" }]);
    expect(await redeemsOf(a.shop.storeId)).toEqual(beforeA);
    expect((await redeemsOf(b.shop.storeId)).map((x) => x.amount_fen).sort()).toEqual(["-100", "100"]);
    const pulledB = await pullAll(b.app, b.boss.token, b.shop.epoch);
    expect([...pulledB.redeems.values()].every((x) => Math.abs(x.amount_fen) === 100)).toBe(true);
    const pulledA = await pullAll(a.app, a.boss.token, a.shop.epoch);
    expect([...pulledA.redeems.values()].map((x) => [x.amount_fen, x.voided_at])).toEqual([[800, null]]);
    await a.app.close();
    await b.app.close();
  });
});

describe("urn:uuid: 前缀（ajv 的 format: uuid 放行，Postgres 的 uuid 列不认）", () => {
  it("redeem_id 带 urn:uuid: 前缀的 redeem、void → rejected invalid 并留档，不是 500；同批其他 op 照常；收银员发也一样（权限事实那一步当找不到 → forbidden）", async () => {
    const { shop, app, boss, log } = await setup();
    const cas = await pair(app, boss.token, "cashier", "小王");
    const good = redeemOp(800);
    const urn = `urn:uuid:${randomUUID()}`;
    const bad = [redeemOp(100, { redeemId: urn }), voidRedeem(urn), voidRedeem(`urn:uuid:${rid(good)}`)];
    const res = await sync(app, boss.token, { epoch: shop.epoch, ops: [good, ...bad], pull: false });
    expect(res.status, JSON.stringify(res.body) + log.toString()).toBe(200);
    expect(res.body.results).toEqual([{ id: good.id, status: "applied" }, ...bad.map((o) => ({ id: o.id, status: "rejected", code: "invalid" }))]);
    for (const o of bad) expect((await opRow(shop.storeId, o.id))!.reject_code).toBe("invalid");
    expect((await redeemsOf(shop.storeId)).map((x) => [x.id, x.voided_at])).toEqual([[rid(good), null]]);
    const c = [redeemOp(100, { redeemId: urn }), voidRedeem(urn)];
    const rc = await sync(app, cas.token, { epoch: shop.epoch, ops: c, pull: false });
    expect(rc.status, JSON.stringify(rc.body) + log.toString()).toBe(200);
    expect(rc.body.results).toEqual([{ id: c[0]!.id, status: "rejected", code: "invalid" }, { id: c[1]!.id, status: "rejected", code: "forbidden" }]);
    expect(log.lines).toEqual([]);
    await app.close();
  });
});

describe("并发（店铺锁串行化）", () => {
  it("两台设备同时撤同一笔换购：都 applied、只有一条冲销行；同时用同一个 redeem_id 记：一条 applied、一条 invalid、只有一条原行；没有 500", async () => {
    const { shop, app, boss, log } = await setup();
    const phone = await pair(app, boss.token, "family", "儿子");
    const push = (token: string, o: Op) => sync(app, token, { epoch: shop.epoch, ops: [o], pull: false });
    for (let round = 0; round < 5; round++) {
      const r = redeemOp(800 + round);
      expect((await push(boss.token, r)).status).toBe(200);
      const [v1, v2] = [voidRedeem(rid(r)), voidRedeem(rid(r))];
      const voids = await Promise.all([push(boss.token, v1), push(phone.token, v2)]);
      expect(voids.map((x) => [x.status, x.body.results?.[0]?.status])).toEqual([[200, "applied"], [200, "applied"]]);
      const rows = (await redeemsOf(shop.storeId)).filter((x) => x.id === rid(r) || x.reverses_id === rid(r));
      expect(rows.map((x) => Number(x.amount_fen)).sort((a, b) => a - b)).toEqual([-(800 + round), 800 + round]);
      expect(rows.find((x) => x.id === rid(r))!.voided_at).not.toBeNull();

      const sameId = randomUUID();
      const [a, b] = [redeemOp(100, { redeemId: sameId }), redeemOp(200, { redeemId: sameId })];
      const both = await Promise.all([push(boss.token, a), push(phone.token, b)]);
      expect(both.map((x) => x.status)).toEqual([200, 200]);
      expect(both.map((x) => x.body.results[0].status).sort()).toEqual(["applied", "rejected"]);
      expect(both.map((x) => x.body.results[0].code).filter(Boolean)).toEqual(["invalid"]);
      const winner = both[0]!.body.results[0].status === "applied" ? 100 : 200;
      expect((await redeemsOf(shop.storeId)).filter((x) => x.id === sameId).map((x) => Number(x.amount_fen))).toEqual([winner]);
    }
    expect(log.lines).toEqual([]);
    await app.close();
  });
});

describe("清除（demo/wipe.ts，注销到期清除和演示重置共用）", () => {
  it("wipeStoreData 把换购（含自引用的冲销行）删干净、不被外键挡住；别的店的换购不动", async () => {
    const a = await setup();
    const b = await setup();
    const r = redeemOp(800);
    await a.send(r, redeemOp(100), voidRedeem(rid(r)));
    await b.send(redeemOp(300));
    expect(await redeemsOf(a.shop.storeId)).toHaveLength(3);
    await withStoreLock(tdb.kysely, a.shop.storeId, (tx) => wipeStoreData(tx));
    expect(await redeemsOf(a.shop.storeId)).toHaveLength(0);
    expect(await tdb.kysely.selectFrom("ops").select("id").where("store_id", "=", a.shop.storeId).execute()).toHaveLength(0);
    expect((await redeemsOf(b.shop.storeId)).map((x) => x.amount_fen)).toEqual(["300"]);
    await a.app.close();
    await b.app.close();
  });
});

describe("不变式（性质测试）", () => {
  it("随机的换购 / 撤销 / 卖出 / 撤卖出序列：Σ redeems.amount_fen = 未撤销原行之和；每个已撤销原行正好一条金额相反的冲销行；换购不改 entries / products（I1–I3 照过）", async () => {
    const app = makeApp(tdb, { clock: new TestClock() });
    const stepArb = fc.oneof(
      { weight: 4, arbitrary: fc.record({ kind: fc.constant("redeem" as const), amount: fc.oneof(fc.integer({ min: 1, max: 20_000 }), fc.constantFrom(0, 1, 99_999_999, 100_000_000)), dev: fc.nat(1) }) },
      { weight: 3, arbitrary: fc.record({ kind: fc.constant("void_redeem" as const), pick: fc.nat(30), dev: fc.nat(1) }) },
      { weight: 1, arbitrary: fc.record({ kind: fc.constant("dup_redeem" as const), pick: fc.nat(30) }) },
      { weight: 2, arbitrary: fc.record({ kind: fc.constant("sale" as const), count: fc.integer({ min: 1, max: 3 }) }) },
      { weight: 1, arbitrary: fc.record({ kind: fc.constant("void_sale" as const), pick: fc.nat(30) }) },
    );
    try {
      const details = await fc.check(
        fc.asyncProperty(fc.array(stepArb, { minLength: 1, maxLength: 30 }), async (steps) => {
          const shop = await makeFastShop(tdb.kysely);
          const devs = [shop.family, await makeTokenDevice(tdb.kysely, shop.storeId, shop.accountId, "cashier")];
          const send = async (token: string, ...ops: Op[]) => (await syncOk(app, token, { epoch: shop.epoch, ops, pull: false })).results as Array<{ status: string }>;
          const u = upsertFull();
          const pid = u.payload.product_id as string;
          await send(shop.family.token, u, op("opening", { entry_id: randomUUID(), product_id: pid, counted_qty: 1000, unit_cost_fen: 100 }, { at: AT }));
          const model = new Map<string, { amount: number; voided: boolean; dev: number }>();
          const batches: string[] = [];
          let expectEntries = 1;
          for (const s of steps) {
            const ids = [...model.keys()];
            if (s.kind === "redeem") {
              const o = redeemOp(s.amount);
              const [res] = await send(devs[s.dev]!.token, o);
              const ok = s.amount >= 1 && s.amount <= 99_999_999;
              expect(res!.status).toBe(ok ? "applied" : "rejected");
              if (ok) model.set(rid(o), { amount: s.amount, voided: false, dev: s.dev });
            } else if (s.kind === "dup_redeem") {
              if (ids.length === 0) continue;
              const [res] = await send(shop.family.token, redeemOp(5, { redeemId: ids[s.pick % ids.length]! }));
              expect(res!.status).toBe("rejected");
            } else if (s.kind === "void_redeem") {
              if (ids.length === 0) continue;
              const id = ids[s.pick % ids.length]!;
              const m = model.get(id)!;
              const [res] = await send(devs[s.dev]!.token, voidRedeem(id));
              // 收银员（dev 1）只能撤本机的；家用（dev 0）都能撤。时间都是同一天
              const allowed = s.dev === 0 || m.dev === 1;
              expect(res!.status).toBe(allowed ? "applied" : "rejected");
              if (allowed) m.voided = true;
            } else if (s.kind === "sale") {
              const b = randomUUID();
              batches.push(b);
              await send(shop.family.token, op("sale_batch", { batch_id: b, paid_total_fen: 300 * s.count, lines: [{ entry_id: randomUUID(), product_id: pid, barcode: "6900000000001", name: "x", unit_name: "个", pack_qty: 1, pack_count: s.count, unit_price_fen: 300 }] }, { at: AT }));
              expectEntries += 1;
            } else {
              if (batches.length === 0) continue;
              const b = batches.splice(s.pick % batches.length, 1)[0]!;
              await send(shop.family.token, op("void", { target: { batch_id: b } }, { at: AT }));
              expectEntries += 1;
            }
          }
          const rows = await redeemsOf(shop.storeId);
          const originals = rows.filter((x) => x.reverses_id === null);
          const reversals = rows.filter((x) => x.reverses_id !== null);
          expect(new Map(originals.map((x) => [x.id, { amount: Number(x.amount_fen), voided: x.voided_at !== null }]))).toEqual(
            new Map([...model].map(([id, m]) => [id, { amount: m.amount, voided: m.voided }])),
          );
          const live = [...model.values()].filter((m) => !m.voided).reduce((t, m) => t + m.amount, 0);
          expect(rows.reduce((t, x) => t + Number(x.amount_fen), 0)).toBe(live);
          expect(reversals.map((x) => [x.reverses_id, Number(x.amount_fen)]).sort()).toEqual(
            [...model].filter(([, m]) => m.voided).map(([id, m]) => [id, -m.amount]).sort(),
          );
          // rev 店内不重复；换购没有往 entries 里写任何东西，商品的账照样自洽
          const revs = rows.map((x) => x.rev);
          expect(new Set(revs).size).toBe(revs.length);
          const { es } = await assertDbLedger(tdb.kysely, shop.storeId, pid);
          expect(es).toHaveLength(expectEntries);
        }),
        { numRuns: 25, interruptAfterTimeLimit: 20_000, markInterruptAsFailure: false },
      );
      if (details.failed) throw new Error(fc.defaultReportMessage(details));
      expect(details.numRuns).toBeGreaterThanOrEqual(details.interrupted ? 5 : 25);
    } finally {
      await app.close();
    }
  });
});
