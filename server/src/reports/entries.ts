// 记的账（设计稿 07a、07c）：某一天的流水；更早的日子每天一行。
// 列表不含冲销行（§3.3：冲销行只用于报表求和），原行带 voided_at；「撤销算在哪天」只用 voided_at = 冲销行 occurred_at 这一个口径（§14 S05-13）。
import { sql, type Kysely } from "kysely";
import type { Database } from "../db.ts";
import { batchOut, entryOut, int, redeemOut } from "../sync/projection.ts";
import { DAY_OF_SQL, RECORD_COUNT_SQL, REDEEM_SELECT, addDay, dayStart, readSnapshot } from "./common.ts";

export async function entriesOfDay(db: Kysely<Database>, storeId: string, date: string) {
  const from = dayStart(date);
  const to = dayStart(addDay(date, 1));
  return readSnapshot(db, async (trx) => {
    const rows = await trx
      .selectFrom("entries as e")
      .leftJoin("devices as d", (j) => j.onRef("d.store_id", "=", "e.store_id").onRef("d.id", "=", "e.device_id"))
      .selectAll("e")
      .select("d.label as device_label")
      .where("e.store_id", "=", storeId)
      .where("e.reverses_entry_id", "is", null)
      .where("e.occurred_at", ">=", from)
      .where("e.occurred_at", "<", to)
      .orderBy("e.occurred_at")
      .orderBy("e.seq")
      .execute();
    const batches = await trx
      .selectFrom("sale_batches")
      .selectAll()
      .where("store_id", "=", storeId)
      .where("occurred_at", ">=", from)
      .where("occurred_at", "<", to)
      .orderBy("occurred_at")
      .orderBy("id")
      .execute();
    // 那一天的换购原行（含已撤销的，不含冲销行），形状同同步下发的 Redeem（H10）：超出手机本地 35 天的换购也查得到、家用撤得了
    const redeems = await trx
      .selectFrom("redeems as r")
      .leftJoin("devices as d", (j) => j.onRef("d.store_id", "=", "r.store_id").onRef("d.id", "=", "r.device_id"))
      .selectAll("r")
      .select("d.label as device_label")
      .where("r.store_id", "=", storeId)
      .where("r.reverses_id", "is", null)
      .where("r.occurred_at", ">=", from)
      .where("r.occurred_at", "<", to)
      .orderBy("r.occurred_at")
      .orderBy("r.id")
      .execute();
    return { date, entries: rows.map((e) => entryOut(e, "full_store")), batches: batches.map(batchOut), redeems: redeems.map(redeemOut) };
  });
}

/**
 * 07c：before（不含）之前有流水或换购的日子，从近到远，最多 limit 天。
 * count = 笔数（RECORD_COUNT_SQL + 换购原行），amount_fen = 那天的「卖了」（卖出行含冲销行的 amount 之和 + 换购含冲销行，与日报 sold_fen 同一口径）。
 * 只列笔数 > 0 或金额非零的日子（§14 S07-7），按加上换购以后的数判（H10）：只有冲销行的日子（比如那天只撤销了前一天的卖出或换购）
 * 金额非零才列出，count 为 0，免得那天的钱在列表里消失；笔数 0、金额 0 的日子（比如只撤销了别天的进货）点进去是空的，也没有钱要交代，不列。
 * 翻页：下一页的 before = 本页最后一天。
 */
export async function entryDays(db: Kysely<Database>, storeId: string, before: string, limit: number) {
  const to = dayStart(before);
  const r = await sql<{ day: string; n: number; amount: string }>`
    SELECT day, SUM(n)::int AS n, SUM(amount)::text AS amount FROM (
      SELECT ${DAY_OF_SQL} AS day,
             ${RECORD_COUNT_SQL} AS n,
             COALESCE(SUM(amount_fen) FILTER (WHERE type = 'sale'), 0) AS amount
      FROM entries WHERE store_id = ${storeId} AND occurred_at < ${to}
      GROUP BY 1
      UNION ALL
      SELECT day, redeem_n, redeem::numeric FROM (
        SELECT ${DAY_OF_SQL} AS day, ${REDEEM_SELECT}
        FROM redeems WHERE store_id = ${storeId} AND occurred_at < ${to}
        GROUP BY 1) rd
    ) x
    GROUP BY day
    HAVING SUM(n) > 0 OR SUM(amount) <> 0
    ORDER BY day DESC LIMIT ${limit}`.execute(db);
  return { days: r.rows.map((x) => ({ date: x.day, count: Number(x.n), amount_fen: int(x.amount) })) };
}
