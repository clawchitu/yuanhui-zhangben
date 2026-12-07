// 改进价（§3.3「改进价的记法」、§4.3 reprice、§5.2「改进价」，§14 H11）：进货 / 期初的单价记错了，事后改最近那一次的。
// 调用方（push.ts、routes/held.ts）已拿店铺锁、判过权限和 schema，并先写好 ops 这一行。
// 算法全在 cost.ts 的 reprice（纯函数）；这里在锁内重新找目标行、从流水里数出它要的事实（RepriceFacts）、写库。
// 不新增流水类型：一个 op 写「新行 + 目标行的冲销行 + cost_adjust + 补记用的 cost_fix」，全是旧版手机认识的类型。
// 版本不一致 → rejected stale（带回最新账面数和版本）；其余拒绝都是 invalid 并带 reason（契约 OpResult.reason），留档，重发同结果。
import { sql, type Selectable } from "kysely";
import type { Database } from "../db.ts";
import type { StoreTx } from "../sync/lock.ts";
import { Remap, resolveProductId } from "../sync/aliases.ts";
import type { Outcome } from "../sync/catalog.ts";
import { LEDGER_DAYS } from "../sync/projection.ts";
import { ledgerWindowStart } from "../sync/pull.ts";
import { LIMITS } from "./allocation.ts";
import { CostError, reprice, type Draft, type EntryType, type RepriceFacts, type Step } from "./cost.ts";
import { wasLateCompensated } from "./lots.ts";
import { bad, entryFree, guarded, loadProduct, staleOf, stateOf, writeStep, type LedgerContext } from "./apply.ts";

type EntryRow = Selectable<Database["entries"]>;

interface RepricePayload {
  entry_id: string;
  target_entry_id: string;
  product_id: string;
  unit_cost_fen: number;
  base_ver: number;
}

/** 契约 OpResult.reason 的取值（§4.3）。手机按它说大白话 */
export const REPRICE_REASONS = ["no_product", "no_target", "target_voided", "not_latest", "late_compensated", "too_old", "same_price", "over_limit", "id_taken"] as const;
export type RepriceReason = (typeof REPRICE_REASONS)[number];
const no = (msg: string, reason: RepriceReason): never => bad(msg, reason);

/**
 * 库里 uuid 列认的写法。ops.schema.json 的 format: uuid（ajv-formats）还放行 `urn:uuid:` 前缀，Postgres 不认、查询报 22P02，
 * 记账类 op 出 22xxx 是整个请求 500（push.ts）。所以三个 id 都先按这条判（同 redeem.ts 的 checkRedeemId，§14 T48）。
 */
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const isUuid = (x: unknown): x is string => typeof x === "string" && UUID.test(x);

const PRICED = ["stock_in", "opening"] as const;

function draftOf(e: EntryRow): Draft & { ref: string } {
  return {
    ref: e.id,
    type: e.type as EntryType,
    qty_delta: BigInt(e.qty_delta),
    amount_fen: BigInt(e.amount_fen),
    list_amount_fen: BigInt(e.list_amount_fen),
    cogs_fen: BigInt(e.cogs_fen),
    value_delta_fen: BigInt(e.value_delta_fen),
    cost_missing: e.cost_missing,
    unit_cost_fen: e.unit_cost_fen === null ? null : BigInt(e.unit_cost_fen),
  };
}

const entriesOf = (tx: StoreTx, pid: string) => tx.trx.selectFrom("entries").where("store_id", "=", tx.storeId).where("product_id", "=", pid);

/** 目标行（§5.2）：这个商品 seq 最大的、未撤销、非冲销、带单价的进货 / 期初原行 */
export async function repriceTarget(tx: StoreTx, pid: string): Promise<EntryRow | undefined> {
  return entriesOf(tx, pid)
    .selectAll()
    .where("type", "in", PRICED)
    .where("reverses_entry_id", "is", null)
    .where("voided_at", "is", null)
    .where("unit_cost_fen", "is not", null)
    .orderBy("seq", "desc")
    .limit(1)
    .executeTakeFirst();
}

const big = (v: string | number | null | undefined) => BigInt(v ?? 0);

/**
 * 从流水里数出算法要的事实（cost.ts 的 RepriceFacts；内存参考实现是 invariants.ts 的 MemLedger.repriceFacts，两边口径必须一致）。
 * o 是最初那一行（没改过价就是目标行自己）。
 */
async function factsOf(tx: StoreTx, prod: Selectable<Database["products"]>, target: EntryRow, o: EntryRow, unitCostFen: bigint): Promise<RepriceFacts> {
  const sumQty = (q: ReturnType<typeof entriesOf>) => q.select((eb) => eb.fn.sum<string>("qty_delta").as("s")).executeTakeFirstOrThrow();
  // O 入账前的库存 = 现在的库存 − O 及之后全部流水的数量（I1）
  const qBefore = BigInt(prod.stock_qty) - big((await sumQty(entriesOf(tx, prod.id).where("seq", ">=", o.seq))).s);
  const n = BigInt(target.qty_delta);
  let units: bigint;
  let poolQty = n;
  // 封顶的 Q：这批的价当时给多少个货定了价（进价未知时入账前的货也在内）
  const capQty = n + (qBefore > 0n ? qBefore : 0n);
  if (target.type === "stock_in") {
    if (target.pack_count === null || target.pack_count < 1) no("进货行没有件数", "no_target");
    units = BigInt(target.pack_count!);
    if (units * unitCostFen > LIMITS.maxLineAmountFen) no("件数 × 新单价超上限", "over_limit");
    // 进价已知 = O 之前有过带单价的进货 / 期初原行（k 只增不减，撤销过的也算）
    const known = await entriesOf(tx, prod.id).select("id").where("seq", "<", o.seq).where("type", "in", PRICED).where("reverses_entry_id", "is", null).where("unit_cost_fen", "is not", null).limit(1).executeTakeFirst();
    if (known !== undefined && qBefore > 0n) poolQty = qBefore + n;
  } else {
    units = qBefore + BigInt(o.qty_delta);
  }
  const sold = await sumQty(entriesOf(tx, prod.id).where("seq", ">", o.seq).where("type", "=", "sale").where("reverses_entry_id", "is", null).where("voided_at", "is", null));
  // O 那个 op 当场记的成本补记（不是改进价的补记行）
  const fix = await entriesOf(tx, prod.id)
    .select("id")
    .where("op_id", "=", o.op_id)
    .where("type", "=", "cost_fix")
    .where("reverses_entry_id", "is", null)
    .where(sql<boolean>`(flags->>'reprice_fix') IS DISTINCT FROM 'true'`)
    .executeTakeFirst();
  const fixed = fix === undefined ? null : await sumQty(entriesOf(tx, prod.id).where("cost_fix_entry_id", "=", fix.id).where("voided_at", "is", null));
  return { unitCostFen, units, poolQty, capQty, soldAfter: -big(sold.s), fixedQty: -big(fixed?.s) };
}

export async function applyReprice(tx: StoreTx, ctx: LedgerContext, p: RepricePayload): Promise<Outcome> {
  const remap = new Remap();
  return guarded(
    tx,
    remap,
    async () => {
      // schema 已经判过；暂存后确认入账（held.ts）也走这里，再判一次，不靠调用方
      if (!Number.isSafeInteger(p.unit_cost_fen) || p.unit_cost_fen < 0 || BigInt(p.unit_cost_fen) > LIMITS.maxLineAmountFen) no(`新进价超出范围：${p.unit_cost_fen}`, "over_limit");
      if (!isUuid(p.product_id)) no(`product_id 格式不对：${String(p.product_id)}`, "no_product");
      if (!isUuid(p.target_entry_id)) no(`target_entry_id 格式不对：${String(p.target_entry_id)}`, "no_target");
      if (!isUuid(p.entry_id)) no(`entry_id 格式不对：${String(p.entry_id)}`, "id_taken");
      const unit = BigInt(p.unit_cost_fen);
      const prod = (await loadProduct(tx, await resolveProductId(tx, p.product_id, remap))) ?? no("商品不存在", "no_product");
      // 只比 base_ver（§5.6 第 2 条）：别的手机卖出、进货、盘点、撤销过，手机看到的「最近一次进货」和库存都可能过时了
      if (BigInt(prod.stock_ver) !== BigInt(p.base_ver)) return staleOf(prod, remap);

      const byId = (id: string) => tx.trx.selectFrom("entries").selectAll().where("store_id", "=", tx.storeId).where("id", "=", id.toLowerCase()).executeTakeFirst();
      const given = await byId(p.target_entry_id);
      if (!given || given.product_id !== prod.id || given.reverses_entry_id !== null || !(PRICED as readonly string[]).includes(given.type) || given.unit_cost_fen === null) {
        return no("要改的不是这个商品带进价的进货 / 期初", "no_target");
      }
      if (given.voided_at !== null) no("要改的这一行已经撤销（或已经被改过价）", "target_voided");
      // 锁内重新找一遍，不信手机
      const latest = await repriceTarget(tx, prod.id);
      if (latest?.id !== given.id) no("之后又进过货 / 登记过进价，只能改最近那一次", "not_latest");
      // 被迟到补偿过的进货：那次的价没进货值（§5.6 第 4 条）
      if (await wasLateCompensated(tx, given)) no("这次进货被迟到补偿过", "late_compensated");
      const f = ((given.flags ?? {}) as { reprice?: { origin?: unknown } }).reprice;
      const origin = f === undefined ? given : isUuid(f.origin) ? await byId(f.origin) : undefined;
      if (!origin || origin.product_id !== prod.id) throw new Error(`改进价的新行 ${given.id} 找不到最初那一行`);
      // 最初那次要在手机本地的 35 天窗口里（§3.4；和同步下发用同一条界线，按服务器时间）
      if (origin.occurred_at.getTime() < ledgerWindowStart(ctx.now, LEDGER_DAYS.full_store).getTime()) no("最初那次进货已超出 35 天", "too_old");
      if (BigInt(given.unit_cost_fen) === unit) no("新进价和原来一样", "same_price");

      const facts = await factsOf(tx, prod, given, origin, unit);
      let step: Step<string>;
      try {
        step = reprice(stateOf(prod), draftOf(given), facts);
      } catch (e) {
        // 算出来的货值、金额存不进列（§14 S05-4 第二层）
        if (e instanceof CostError) return no(e.message, "over_limit");
        throw e;
      }
      await entryFree(tx, p.entry_id);
      // 新行和冲销行都照抄目标行的展示字段；件数是数量，冲销行跟着取反（§3.3）
      const show = { nameSnapshot: given.name_snapshot, barcode: given.barcode, unitName: given.unit_name, packQty: given.pack_qty, expiryDate: given.expiry_date as string | null };
      const flags = {
        ...ctx.flags,
        reprice: { of: given.id, origin: origin.id, old_unit_cost_fen: Number(given.unit_cost_fen), first_occurred_at: origin.occurred_at.toISOString() },
      };
      // 这几行的时间一律用服务器的现在，不用手机报的 occurred_at：改进价只能联网提交，手机时钟偏慢（哪怕慢了一个月）
      // 也不能把补记落到过去的日子、改动已经看过的月报（§5.2「以前月份的数不动」）
      const at = { ...ctx, occurredAt: ctx.now };
      const { mainId } = await writeStep(
        tx,
        at,
        prod,
        { id: p.entry_id, ...show, packCount: given.pack_count, flags },
        step,
        { noLate: true, extra: [undefined, { ...show, packCount: given.pack_count === null ? null : -given.pack_count }] },
      );
      await tx.trx
        .updateTable("entries")
        .set({ voided_at: at.occurredAt, voided_by_device: ctx.deviceId, rev: await tx.nextRev() } as never)
        .where("store_id", "=", tx.storeId)
        .where("id", "=", given.id)
        .execute();
      // 保质期批次不关不建（批次只管提醒，§5.4）：来源改指到新行，以后撤销新行照常关批次、撤销扔掉 / 退货照常看来源有没有撤销（lots.ts 的 onVoid）
      const lots = await tx.trx.selectFrom("stock_lots").select("id").where("store_id", "=", tx.storeId).where("source_entry_id", "=", given.id).orderBy("id").execute();
      for (const l of lots) {
        await tx.trx
          .updateTable("stock_lots")
          .set({ source_entry_id: mainId, rev: await tx.nextRev() } as never)
          .where("store_id", "=", tx.storeId)
          .where("id", "=", l.id)
          .execute();
      }
      // 目标行扣过的批次（补进价的期初，costfix.ts）跟着改指：撤销新行时按它原样加回
      await tx.trx.updateTable("lot_moves").set({ entry_id: mainId }).where("store_id", "=", tx.storeId).where("entry_id", "=", given.id).execute();
    },
    { reasons: true },
  );
}
