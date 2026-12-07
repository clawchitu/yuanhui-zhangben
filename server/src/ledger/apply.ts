// 记账 op 写库（§5.1、§5.2、§5.6 第 2、3 条，§14 S05-1…S05-4）：sale_batch / stock_in / opening。
// 调用方（push.ts）已拿店铺锁、判过权限和 schema，并先写好 ops 这一行（entries.op_id 外键指向它）。
// 每个 op 在自己的 savepoint「ledger」里写：能在写库前判定的问题（0 件进货、乘积上限、列范围、年份 0000 的 expiry_date、
// entry_id / batch_id 已被占用，含服务器派生的冲销行、补偿行 id）抛 LedgerInvalid / CostError / AllocationError → 回滚这个 op 写过的行，rejected invalid 并留档。
// 之后写库时再出 22xxx 不在这里接，由 push.ts 让整个请求 500（§14 S04-14）。
// 每改一行取一个新号；每次库存变动 stock_ver + 1；期初写 last_count_at。同一个 op 产生的流水 seq 连续递增（cost_fix 冲销相邻依赖它）。
import { derivedId } from "./ids.ts";
import { sql, type Selectable } from "kysely";
import type { Database } from "../db.ts";
import type { StoreTx } from "../sync/lock.ts";
import { Remap, resolveProductId } from "../sync/aliases.ts";
import { DEFAULT_BASE_UNIT, type ApplyContext, type Outcome } from "../sync/catalog.ts";
import { allocate, AllocationError, LIMITS } from "./allocation.ts";
import { CostError, opening, raw, settle, type CostState, type MissingSale, type Step } from "./cost.ts";
import { createLot, deductLots } from "./lots.ts";

export interface LedgerContext extends ApplyContext {
  opId: string;
  /** op 的 flags（clock_adjusted、late_from_revoked…），照抄到流水上 */
  flags: Record<string, unknown>;
}

export class LedgerInvalid extends Error {
  /** 给手机看的拒绝原因（契约 OpResult.reason）。只有 guarded 的调用方要了才带进结果（现在只有改进价，§4.3） */
  readonly reason?: string;
  constructor(msg: string, reason?: string) {
    super(msg);
    if (reason !== undefined) this.reason = reason;
  }
}
export function bad(msg: string, reason?: string): never {
  throw new LedgerInvalid(msg, reason);
}

type ProductRow = Selectable<Database["products"]>;

const withRemap = (remap: Remap) => {
  const m = remap.toJSON();
  return m ? { remap: m } : {};
};

/** 一个 op 一个内层 savepoint：可预检查的问题回滚这个 op 写过的行，返回 invalid（push.ts 留档） */
export async function guarded(tx: StoreTx, remap: Remap, fn: () => Promise<Outcome | void>, o: { reasons?: boolean } = {}): Promise<Outcome> {
  await sql`SAVEPOINT ledger`.execute(tx.trx);
  try {
    const out = await fn();
    await sql`RELEASE SAVEPOINT ledger`.execute(tx.trx);
    return out ?? { status: "applied", ...withRemap(remap) };
  } catch (e) {
    if (e instanceof LedgerInvalid || e instanceof CostError || e instanceof AllocationError) {
      await sql`ROLLBACK TO SAVEPOINT ledger`.execute(tx.trx);
      await sql`RELEASE SAVEPOINT ledger`.execute(tx.trx);
      // 原因只在调用方要的时候带（reasons）：别的 op 的结果形状不变
      const reason = o.reasons && e instanceof LedgerInvalid ? e.reason : undefined;
      return { status: "rejected", code: "invalid", ...(reason !== undefined ? { reason } : {}), ...withRemap(remap) };
    }
    throw e;
  }
}

export async function loadProduct(tx: StoreTx, id: string) {
  return tx.trx.selectFrom("products").selectAll().where("store_id", "=", tx.storeId).where("id", "=", id).executeTakeFirst();
}

/** 版本不一致（§5.6 第 2 条）：rejected stale，current 带回最新账面数和版本 */
export function staleOf(prod: ProductRow, remap: Remap): Outcome {
  return { status: "rejected", code: "stale", current: { stock_qty: prod.stock_qty, stock_ver: Number(prod.stock_ver) }, ...withRemap(remap) };
}

export function stateOf(p: ProductRow): CostState {
  return { q: BigInt(p.stock_qty), v: BigInt(p.stock_value_fen), c: p.last_cost_fen === null ? null : BigInt(p.last_cost_fen), k: p.cost_known };
}

/** 等待成本补记的卖出行（§5.2）：cost_missing、未撤销、未补记、不是冲销行，按应用顺序 */
export async function missingSales(tx: StoreTx, pid: string): Promise<MissingSale<string>[]> {
  const rows = await tx.trx
    .selectFrom("entries")
    .select(["id", "qty_delta", "amount_fen"])
    .where("store_id", "=", tx.storeId)
    .where("product_id", "=", pid)
    .where("type", "=", "sale")
    .where("cost_missing", "=", true)
    .where("voided_at", "is", null)
    .where("cost_fix_entry_id", "is", null)
    .where("reverses_entry_id", "is", null)
    .orderBy("seq")
    .execute();
  return rows.map((r) => ({ ref: r.id, qty: -BigInt(r.qty_delta), amount_fen: BigInt(r.amount_fen) }));
}

export async function entryFree(tx: StoreTx, id: string) {
  const e = await tx.trx.selectFrom("entries").select("id").where("store_id", "=", tx.storeId).where("id", "=", id.toLowerCase()).executeTakeFirst();
  if (e) bad(`entry_id ${id} 已被占用`, "id_taken");
}

/** 年份 0000：Postgres 的 date 存不下；op 本身存得下，按 payload 格式不对留档（§14 S05-4） */
export function checkExpiry(d: string | undefined) {
  if (d !== undefined && d.startsWith("0000")) bad("expiry_date 年份 0000");
}

async function nextSeq(tx: StoreTx): Promise<bigint> {
  const r = await tx.trx.selectFrom("entries").select((eb) => eb.fn.max("seq").as("m")).where("store_id", "=", tx.storeId).executeTakeFirst();
  return BigInt((r?.m as string | number | null) ?? 0) + 1n;
}

export interface MainRow {
  /** 主流水的 id（op 里给的）；冲销时不给，取新 uuid */
  id?: string;
  /** 冲销行照抄原行的商品名快照；不给就用商品现在的名字 */
  nameSnapshot?: string;
  batchId?: string;
  barcode?: string | null;
  unitName?: string | null;
  packQty?: number | null;
  packCount?: number | null;
  expiryDate?: string | null;
  /** 这一行自己的 flags（不给就用 op 的 flags）。改进价的新行在这里带 flags.reprice */
  flags?: Record<string, unknown>;
}

/** 补偿行的 flags：op 的标记照抄，处理批次用的 lot_id / qty_left_before 不带（补偿行不是处理；onVoid 只在 expire_loss / supplier_return 上读这两个键，这里去掉只为留档干净，不是防线） */
function lateFlags(f: Record<string, unknown>): Record<string, unknown> {
  const { lot_id: _l, qty_left_before: _q, ...rest } = f;
  return { ...rest, late_before_count: true };
}

/** 迟到（§5.6 第 4 条）：不是盘点 / 期初本身，且 occurred_at 早于这个商品最近一次盘点 / 期初 */
function isLate(ctx: LedgerContext, prod: ProductRow, counted: boolean): boolean {
  return !counted && prod.last_count_at !== null && ctx.occurredAt.getTime() < new Date(prod.last_count_at).getTime();
}

/**
 * 把 cost.ts 的一步写进 entries（第一条是主流水），再改商品投影。rawStep 可以是未做范围检查的（cost.ts 的 raw），这里统一检查。
 * 迟到的流水（isLate）在这里统一追加补偿行（cost.ts 的 settle → lateCompensateRaw），所以卖出、进货、撤销、扔掉 / 退货都走同一处；
 * 补偿行和主流水同一个 op、seq 相邻、occurred_at 相同，flags 多一个 late_before_count。
 * 返回这一步是否按迟到补偿了（卖出据此不扣批次，§14 S06-10），和主流水的 id（冲销行是派生 id，T6 记 lot_moves 用）。
 * o.noLate：不参加迟到补偿、也不写 last_count_at（改进价：它依赖服务器现状，手机时钟偏慢时不能被补偿行抵消，§5.2、§5.6 第 4 条）。
 * o.extra[i]：第 i 条（i ≥ 1）的展示字段；不给的照旧全空（改进价的冲销行要照抄目标行的件数、条码等，§3.3）。
 */
export async function writeStep(
  tx: StoreTx,
  ctx: LedgerContext,
  prod: ProductRow,
  main: MainRow,
  rawStep: Step<string>,
  o: { counted?: boolean; noLate?: boolean; extra?: Array<Omit<MainRow, "id" | "batchId"> | undefined> } = {},
): Promise<{ late: boolean; mainId: string }> {
  const late = !o.noLate && isLate(ctx, prod, o.counted === true);
  // 范围检查在组合补偿之后（cost.ts 的 settle）：检查的是补偿后的最终状态和全部流水；越界抛 CostError → guarded 回滚并拒 invalid
  const step = settle(stateOf(prod), rawStep, late);
  let seq = await nextSeq(tx);
  let mainId = "";
  for (const [i, d] of step.entries.entries()) {
    const derived = !(i === 0 && main.id !== undefined);
    const id = derived ? derivedId(tx.storeId, "entry", ctx.opId.toLowerCase(), String(seq)) : main.id!.toLowerCase();
    // 派生 id 可以事先算出来（同一台手机、或以后确认入账的被踢设备选的 op id）：撞上已有流水和主流水一样 rejected invalid，不让主键冲突变成 500
    if (derived) await entryFree(tx, id);
    if (i === 0) mainId = id;
    const x = i === 0 ? main : o.extra?.[i];
    await tx.trx
      .insertInto("entries")
      .values({
        id,
        store_id: tx.storeId,
        seq: String(seq++),
        op_id: ctx.opId,
        batch_id: i === 0 ? (main.batchId ?? null) : null,
        type: d.type,
        reverses_entry_id: "reverses" in d ? (d.reverses as string) : null,
        product_id: prod.id,
        barcode: x?.barcode ?? null,
        name_snapshot: x?.nameSnapshot ?? prod.name,
        unit_name: x?.unitName ?? null,
        pack_qty: x?.packQty ?? null,
        pack_count: x?.packCount ?? null,
        qty_delta: Number(d.qty_delta),
        list_amount_fen: String(d.list_amount_fen),
        amount_fen: String(d.amount_fen),
        unit_cost_fen: d.unit_cost_fen === null ? null : String(d.unit_cost_fen),
        cogs_fen: String(d.cogs_fen),
        value_delta_fen: String(d.value_delta_fen),
        cost_missing: d.cost_missing,
        expiry_date: x?.expiryDate ?? null,
        device_id: ctx.deviceId,
        occurred_at: ctx.occurredAt,
        received_at: ctx.now,
        // 改进价的补记行（cost.ts 的 RepriceFixDraft）打 reprice_fix，和普通的成本补记区分开（§3.3）
        flags: JSON.stringify("late" in d ? lateFlags(ctx.flags) : "repriceFix" in d ? { ...ctx.flags, reprice_fix: true } : (x?.flags ?? ctx.flags)),
        rev: await tx.nextRev(),
      } as never)
      .execute();
    if ("covers" in d) {
      for (const c of d.covers as string[]) {
        await tx.trx
          .updateTable("entries")
          .set({ cost_fix_entry_id: id, rev: await tx.nextRev() } as never)
          .where("store_id", "=", tx.storeId)
          .where("id", "=", c)
          .execute();
      }
    }
  }
  const s = step.state;
  await tx.trx
    .updateTable("products")
    .set({
      stock_qty: Number(s.q),
      stock_value_fen: String(s.v),
      last_cost_fen: s.c === null ? null : String(s.c),
      cost_known: s.k,
      stock_ver: sql`stock_ver + 1`,
      // last_count_at 只往后走：occurred_at 更早的期初 / 盘点（版本对得上才会进来）不把它拉回去
      ...(o.counted ? { last_count_at: sql`GREATEST(last_count_at, ${ctx.occurredAt})` } : {}),
      rev: await tx.nextRev(),
      updated_at: ctx.now,
    } as never)
    .where("store_id", "=", tx.storeId)
    .where("id", "=", prod.id)
    .execute();
  return { late, mainId };
}

async function unitNameOf(tx: StoreTx, prod: ProductRow, barcode: string): Promise<string> {
  const b = await tx.trx
    .selectFrom("product_barcodes")
    .select("unit_name")
    .where("store_id", "=", tx.storeId)
    .where("barcode", "=", barcode)
    .where("product_id", "=", prod.id)
    .where("deleted_at", "is", null)
    .executeTakeFirst();
  return b?.unit_name ?? prod.base_unit;
}

interface StockInPayload {
  entry_id: string;
  product_id: string;
  barcode: string;
  pack_qty: number;
  pack_count: number;
  unit_cost_fen: number;
  expiry_date?: string;
}

/** 进货（§5.2）：0 件、乘积超上限、商品不存在 → invalid 留档；进价从没填变已知时当场成本补记（§14 S05-1） */
export async function applyStockIn(tx: StoreTx, ctx: LedgerContext, p: StockInPayload): Promise<Outcome> {
  const remap = new Remap();
  return guarded(tx, remap, async () => {
    checkExpiry(p.expiry_date);
    const packQty = BigInt(p.pack_qty);
    const packCount = BigInt(p.pack_count);
    const unit = BigInt(p.unit_cost_fen);
    if (packCount < 1n) bad("进货 0 件（§14 S05-3）");
    const n = packQty * packCount;
    const T = packCount * unit;
    if (n > LIMITS.maxBaseQty) bad("基本单位数量超上限");
    if (T > LIMITS.maxLineAmountFen) bad("进货总价超上限");
    const prod = (await loadProduct(tx, await resolveProductId(tx, p.product_id, remap))) ?? bad("商品不存在");
    await entryFree(tx, p.entry_id);
    const step = raw.stockIn(stateOf(prod), n, T, unit, await missingSales(tx, prod.id));
    await writeStep(tx, ctx, prod, {
      id: p.entry_id,
      barcode: p.barcode,
      unitName: await unitNameOf(tx, prod, p.barcode),
      packQty: p.pack_qty,
      packCount: p.pack_count,
      expiryDate: p.expiry_date ?? null,
    }, step);
    await createLot(tx, prod, p.entry_id, Number(n), p.expiry_date ?? null);
  });
}

interface OpeningPayload {
  entry_id: string;
  product_id: string;
  counted_qty: number;
  unit_cost_fen?: number;
  expiry_date?: string;
  base_ver?: number;
  base_qty?: number;
}

/**
 * 期初（§5.2、§5.6 第 2、3 条，§14 S05-2）：带 base_ver 的比对 stock_ver；不带的只在 stock_ver = 0 时接受，
 * 否则 rejected stale，current 带回最新账面数和版本。没填进价且进价已知时记 count（Q4）。
 */
export async function applyOpening(tx: StoreTx, ctx: LedgerContext, p: OpeningPayload): Promise<Outcome> {
  const remap = new Remap();
  return guarded(tx, remap, async () => {
    checkExpiry(p.expiry_date);
    const prod = (await loadProduct(tx, await resolveProductId(tx, p.product_id, remap))) ?? bad("商品不存在");
    const ver = BigInt(prod.stock_ver);
    if (p.base_ver !== undefined ? ver !== BigInt(p.base_ver) : ver !== 0n) {
      return staleOf(prod, remap);
    }
    await entryFree(tx, p.entry_id);
    const b = p.unit_cost_fen === undefined ? null : BigInt(p.unit_cost_fen);
    const step = opening(stateOf(prod), BigInt(p.counted_qty), b, await missingSales(tx, prod.id));
    await writeStep(tx, ctx, prod, { id: p.entry_id, unitName: prod.base_unit, expiryDate: p.expiry_date ?? null }, step, { counted: true });
    // 期初生成一个批次（数量 = 数到的数），不扣已有批次（§5.4；批次之和不强求等于库存）
    await createLot(tx, prod, p.entry_id, p.counted_qty, p.expiry_date ?? null);
  });
}

interface SaleLine {
  entry_id: string;
  product_id: string;
  barcode: string;
  name: string;
  unit_name: string;
  pack_qty: number;
  pack_count: number;
  unit_price_fen: number;
}
interface SaleBatchPayload {
  batch_id: string;
  paid_total_fen: number;
  lines: SaleLine[];
}

/**
 * 卖出（§5.1 分摊、§5.2）：库存变负也照收；引用不存在的商品按名称和卖价自动建 needs_review 商品，绝不丢账（§4.4）。
 * 自动建的商品：pack_qty = 1 时卖价取行单价，整件行取 0（单件价未知，等家用补全）；不挂条码（条码可能属于别的商品）。
 */
export async function applySaleBatch(tx: StoreTx, ctx: LedgerContext, p: SaleBatchPayload): Promise<Outcome> {
  const remap = new Remap();
  return guarded(tx, remap, async () => {
    const batchId = p.batch_id.toLowerCase();
    const dup = await tx.trx.selectFrom("sale_batches").select("id").where("store_id", "=", tx.storeId).where("id", "=", batchId).executeTakeFirst();
    if (dup) bad("batch_id 已被占用");
    const ids = new Set(p.lines.map((l) => l.entry_id.toLowerCase()));
    if (ids.size !== p.lines.length) bad("同一笔里 entry_id 重复");
    for (const id of ids) await entryFree(tx, id);
    const alloc = allocate(
      p.lines.map((l) => ({ unitPriceFen: BigInt(l.unit_price_fen), packCount: BigInt(l.pack_count), packQty: BigInt(l.pack_qty) })),
      BigInt(p.paid_total_fen),
    );
    await tx.trx
      .insertInto("sale_batches")
      .values({
        id: batchId,
        store_id: tx.storeId,
        device_id: ctx.deviceId,
        list_total_fen: String(alloc.listTotalFen),
        paid_total_fen: String(p.paid_total_fen),
        occurred_at: ctx.occurredAt,
        received_at: ctx.now,
        rev: await tx.nextRev(),
      } as never)
      .execute();
    for (const [i, l] of p.lines.entries()) {
      const pid = await resolveProductId(tx, l.product_id, remap);
      let prod = await loadProduct(tx, pid);
      if (!prod) {
        await tx.trx
          .insertInto("products")
          .values({
            id: pid,
            store_id: tx.storeId,
            name: l.name,
            base_unit: DEFAULT_BASE_UNIT,
            price_fen: l.pack_qty === 1 ? l.unit_price_fen : 0,
            needs_review: true,
            created_by_device: ctx.deviceId,
            rev: await tx.nextRev(),
            updated_at: ctx.now,
          } as never)
          .execute();
        prod = (await loadProduct(tx, pid))!;
      }
      const step = raw.sale(stateOf(prod), BigInt(l.pack_qty) * BigInt(l.pack_count), alloc.amountFen[i]!, alloc.listFen[i]!);
      const { late } = await writeStep(tx, ctx, prod, {
        id: l.entry_id,
        batchId,
        barcode: l.barcode,
        nameSnapshot: l.name,
        unitName: l.unit_name,
        packQty: l.pack_qty,
        packCount: l.pack_count,
      }, step);
      // 被补偿的迟到卖出不扣批次、不写 lot_moves：盘点的盘亏已经扣过一次，再扣会让提醒提前消失（§5.4、§14 S06-10）
      if (!late) await deductLots(tx, prod.id, l.entry_id, l.pack_qty * l.pack_count);
    }
  });
}
