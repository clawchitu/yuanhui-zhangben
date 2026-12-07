// 报表公共部分（§5.3）：上海时区的日 / 月界线、按时间段对流水求和的那一条 SQL。
// 所有数字都只由 entries 和 redeems（换购，H10）求和得出（不读商品投影），因此「报表 = 从流水按定义重算」是逐分成立的。
import { sql, type Kysely, type RawBuilder, type Transaction } from "kysely";
import type { Database } from "../db.ts";
import { shanghaiDay } from "../auth/guard.ts";
import { int } from "../sync/projection.ts";

export type Q = Kysely<Database> | Transaction<Database>;

export const DAY_MS = 86_400_000;

/**
 * 合法的日历日 YYYY-MM-DD（2026-02-30 这种不合法）。年份 0001–9999：入账只按「存不存得下」判，
 * 1970 年、公元 1 年的流水都照收（§14 S05-4），查询要覆盖全部能入账的日子（§14 S07-8，Codex 第一轮 1）。
 */
export function isValidDay(s: string): boolean {
  const m = /^([0-9]{4})-([0-9]{2})-([0-9]{2})$/.exec(s);
  if (!m || m[1] === "0000") return false;
  const d = new Date(`${s}T00:00:00Z`);
  return !Number.isNaN(d.getTime()) && d.toISOString().slice(0, 10) === s;
}

export function isValidMonth(s: string): boolean {
  return /^[0-9]{4}-(0[1-9]|1[0-2])$/.test(s) && isValidDay(`${s}-01`);
}

/**
 * 上海时间某一天 00:00 的时刻，由 Postgres 按 Asia/Shanghai 换算（SQL 片段，直接放进 WHERE）。
 * 与归日用的 `occurred_at AT TIME ZONE 'Asia/Shanghai'` 是同一份时区数据，所以「列表里的日期」和「按日期查」恒一致：
 * 1986–1991 年上海有夏令时、1901 年以前是地方平时，固定 +08:00 在那些年份会和归日对不上。
 * day 可以是 10000-01-01（9999-12-31 的下一天），Postgres 收得下。
 */
export function dayStart(day: string): RawBuilder<Date> {
  return sql<Date>`((${day}::date)::timestamp AT TIME ZONE 'Asia/Shanghai')`;
}
export type Bound = RawBuilder<Date>;

/** 归日：流水的 occurred_at 在上海是哪一天（与 dayStart 同一口径） */
export const DAY_OF_SQL = sql`to_char((occurred_at AT TIME ZONE 'Asia/Shanghai')::date, 'YYYY-MM-DD')`;

/** day + n 天（日历日）；年份补足 4 位，9999-12-31 的下一天写成 10000-01-01 */
export function addDay(day: string, n: number): string {
  const d = new Date(Date.parse(`${day}T00:00:00Z`) + n * DAY_MS);
  return `${String(d.getUTCFullYear()).padStart(4, "0")}-${String(d.getUTCMonth() + 1).padStart(2, "0")}-${String(d.getUTCDate()).padStart(2, "0")}`;
}

export function nextMonth(month: string): string {
  const [y, m] = month.split("-").map(Number) as [number, number];
  return m === 12 ? `${String(y + 1).padStart(4, "0")}-01` : `${month.slice(0, 4)}-${String(m + 1).padStart(2, "0")}`;
}

export const today = shanghaiDay;
export const monthOf = (d: Date) => shanghaiDay(d).slice(0, 7);

/** 一个时间段 [from, to) 内的流水合计（§5.3 的全部口径） */
export interface Totals {
  /** 卖了 = Σ 卖出行 amount_fen（含冲销行；cost_fix 不算）+ 换购 */
  sold: number;
  /** 赚了 = Σ 进价已知卖出行 (amount − cogs) + Σ cost_fix 行 (amount − cogs) + 换购（成本算 0） */
  profit: number;
  /** 换购 = Σ redeems.amount_fen（含冲销行，按各自的 occurred_at 归日；H10）。已经算在 sold 和 profit 里 */
  redeem: number;
  /** 换购原行（非冲销行）的 op 个数：「记了 N 笔」里换购的那一部分 */
  redeemRecords: number;
  /** 优惠 = Σ 卖出行 (list_amount − amount)；只算卖出行，cost_fix 的 list_amount 是 0，算进去会变成负优惠 */
  discount: number;
  /** 过期损耗 = Σ expire_loss 行 cogs_fen */
  expireLoss: number;
  /** 各类型 value_delta_fen 之和 */
  value: Record<"sale" | "stock_in" | "opening" | "count" | "cost_adjust" | "cost_fix" | "expire_loss" | "supplier_return", number>;
  /** 尚未补记的 cost_missing 卖出（未撤销的原行、cost_fix_entry_id 为空）：涉及的商品种数 / 笔数 */
  costMissingProducts: number;
  costMissingSales: number;
  /** 标了 cost_missing 的损耗行（未撤销的原行）笔数，按类型 */
  lossMissing: Record<"count" | "expire_loss" | "supplier_return", number>;
}

const TOTALS_SELECT = sql`
  COALESCE(SUM(amount_fen) FILTER (WHERE type = 'sale'), 0)::text AS sold,
  COALESCE(SUM(amount_fen - cogs_fen) FILTER (WHERE (type = 'sale' AND NOT cost_missing) OR type = 'cost_fix'), 0)::text AS profit,
  COALESCE(SUM(list_amount_fen - amount_fen) FILTER (WHERE type = 'sale'), 0)::text AS discount,
  COALESCE(SUM(cogs_fen) FILTER (WHERE type = 'expire_loss'), 0)::text AS expire_loss,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'sale'), 0)::text AS v_sale,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'stock_in'), 0)::text AS v_stock_in,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'opening'), 0)::text AS v_opening,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'count'), 0)::text AS v_count,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'cost_adjust'), 0)::text AS v_cost_adjust,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'cost_fix'), 0)::text AS v_cost_fix,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'expire_loss'), 0)::text AS v_expire_loss,
  COALESCE(SUM(value_delta_fen) FILTER (WHERE type = 'supplier_return'), 0)::text AS v_supplier_return,
  COUNT(DISTINCT product_id) FILTER (WHERE type = 'sale' AND cost_missing AND reverses_entry_id IS NULL AND voided_at IS NULL AND cost_fix_entry_id IS NULL)::int AS cm_products,
  COUNT(*) FILTER (WHERE type = 'sale' AND cost_missing AND reverses_entry_id IS NULL AND voided_at IS NULL AND cost_fix_entry_id IS NULL)::int AS cm_sales,
  COUNT(*) FILTER (WHERE type = 'count' AND cost_missing AND reverses_entry_id IS NULL AND voided_at IS NULL)::int AS lm_count,
  COUNT(*) FILTER (WHERE type = 'expire_loss' AND cost_missing AND reverses_entry_id IS NULL AND voided_at IS NULL)::int AS lm_expire_loss,
  COUNT(*) FILTER (WHERE type = 'supplier_return' AND cost_missing AND reverses_entry_id IS NULL AND voided_at IS NULL)::int AS lm_supplier_return`;

type TotalsRow = Record<string, string | number>;

/** r 为空 = 这段时间没有流水（只有换购的日子），流水各项全 0 */
function toTotals(r: TotalsRow | undefined, rd: RedeemSum = NO_REDEEM): Totals {
  const n = (k: string) => (r ? int(r[k] as string) : 0);
  const c = (k: string) => (r ? Number(r[k]) : 0);
  return {
    sold: int(n("sold") + rd.fen),
    profit: int(n("profit") + rd.fen),
    redeem: rd.fen,
    redeemRecords: rd.records,
    discount: n("discount"),
    expireLoss: n("expire_loss"),
    value: {
      sale: n("v_sale"),
      stock_in: n("v_stock_in"),
      opening: n("v_opening"),
      count: n("v_count"),
      cost_adjust: n("v_cost_adjust"),
      cost_fix: n("v_cost_fix"),
      expire_loss: n("v_expire_loss"),
      supplier_return: n("v_supplier_return"),
    },
    costMissingProducts: c("cm_products"),
    costMissingSales: c("cm_sales"),
    lossMissing: { count: c("lm_count"), expire_loss: c("lm_expire_loss"), supplier_return: c("lm_supplier_return") },
  };
}

/** 一段时间里的换购合计和笔数 */
interface RedeemSum {
  fen: number;
  records: number;
}
const NO_REDEEM: RedeemSum = { fen: 0, records: 0 };

/**
 * 换购的求和（§5.3，H10）：金额含冲销行，各按自己的 occurred_at 归日；笔数只数原行（撤销本身不算一笔，记了又撤的仍算）。
 * 换购的 op 只写 redeems、不写 entries，所以和 RECORD_COUNT_SQL 数出来的 op 不会重复。走 redeems_occurred_idx (store_id, occurred_at)。
 */
export const REDEEM_SELECT = sql`
  COALESCE(SUM(amount_fen), 0)::text AS redeem,
  COUNT(DISTINCT op_id) FILTER (WHERE reverses_id IS NULL)::int AS redeem_n`;
const toRedeem = (r: { redeem: string; redeem_n: number }): RedeemSum => ({ fen: int(r.redeem), records: Number(r.redeem_n) });

/**
 * 报表选项。withoutRedeems：不查 redeems 表，换购一律算 0。只给恢复备份时用：0008 之前拍的备份恢复出来没有这张表
 *（backup/manifest.ts），那时候也不可能有换购。
 */
export interface ReportOptions {
  withoutRedeems?: boolean;
}

export async function totals(db: Q, storeId: string, from: Bound, to: Bound, o: ReportOptions = {}): Promise<Totals> {
  const r = await sql<TotalsRow>`SELECT ${TOTALS_SELECT} FROM entries
    WHERE store_id = ${storeId} AND occurred_at >= ${from} AND occurred_at < ${to}`.execute(db);
  if (o.withoutRedeems) return toTotals(r.rows[0]!);
  const rd = await sql<{ redeem: string; redeem_n: number }>`SELECT ${REDEEM_SELECT} FROM redeems
    WHERE store_id = ${storeId} AND occurred_at >= ${from} AND occurred_at < ${to}`.execute(db);
  return toTotals(r.rows[0]!, toRedeem(rd.rows[0]!));
}

/** 按上海日期分组的合计（只返回有流水或有换购的日子） */
export async function totalsByDay(db: Q, storeId: string, from: Bound, to: Bound, o: ReportOptions = {}): Promise<Map<string, Totals>> {
  const r = await sql<TotalsRow & { day: string }>`SELECT ${DAY_OF_SQL} AS day, ${TOTALS_SELECT}
    FROM entries WHERE store_id = ${storeId} AND occurred_at >= ${from} AND occurred_at < ${to}
    GROUP BY 1`.execute(db);
  const rd = o.withoutRedeems
    ? []
    : (await sql<{ day: string; redeem: string; redeem_n: number }>`SELECT ${DAY_OF_SQL} AS day, ${REDEEM_SELECT}
        FROM redeems WHERE store_id = ${storeId} AND occurred_at >= ${from} AND occurred_at < ${to}
        GROUP BY 1`.execute(db)).rows;
  const redeemOf = new Map(rd.map((x) => [x.day, toRedeem(x)]));
  const out = new Map(r.rows.map((row) => [row.day, toTotals(row, redeemOf.get(row.day))]));
  for (const [day, x] of redeemOf) if (!out.has(day)) out.set(day, toTotals(undefined, x));
  return out;
}

/** 某一时刻之前（不含）全部流水的 value_delta 之和 = 那一刻的店里货值（I2 对全部商品求和） */
export async function stockValueBefore(db: Q, storeId: string, t: Bound): Promise<number> {
  const r = await sql<{ v: string }>`SELECT COALESCE(SUM(value_delta_fen), 0)::text AS v FROM entries
    WHERE store_id = ${storeId} AND occurred_at < ${t}`.execute(db);
  return int(r.rows[0]!.v);
}

/**
 * 「笔数」：一次记账操作算一笔 = 这段时间里原行（非冲销行）的不同 op 个数，不算系统生成的 cost_adjust。
 * 一笔卖出（一个 sale_batch）算一笔；撤销本身只产生冲销行和 cost_adjust，不算一笔；补全产生的 opening + cost_fix 同属一个 op，算一笔。
 * 这里只数 entries；换购（H10）在 redeems 表，另加 REDEEM_SELECT 的 redeem_n（Totals.redeemRecords）。
 */
export const RECORD_COUNT_SQL = sql`COUNT(DISTINCT op_id) FILTER (WHERE reverses_entry_id IS NULL AND type <> 'cost_adjust')::int`;

/** 报表的读一律在一个可重复读的只读事务里：月初货值、各行、月末货值看到同一份快照，等式不会被并发写入打破 */
export function readSnapshot<T>(db: Kysely<Database>, fn: (trx: Transaction<Database>) => Promise<T>): Promise<T> {
  return db.transaction().setIsolationLevel("repeatable read").setAccessMode("read only").execute(fn);
}
