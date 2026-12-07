// 清空一家店的业务数据（演示店每日重置、注销到期清除共用）。只按 store_id 删，一条 SQL 只碰这一家店。
// 顺序照外键：批次移动 → 批次 → 流水（自引用的冲销行在同一条 DELETE 里一起删，外键在语句结束时才检查）→ 卖出单 → 换购 →
// 图片任务（先于商品，§14 T12）→ 别名、条码 → 商品 → 墓碑 → 留档 → 开通码。设备、账号、店由调用方处理。
// 必须在 withStoreLock 里调（同一店的同步写入都在等这把锁，删到一半的状态没人看得见）。
import { sql } from "kysely";
import type { StoreTx } from "../sync/lock.ts";

export const STORE_DATA_TABLES = [
  "lot_moves",
  "stock_lots",
  "entries",
  "sale_batches",
  // 换购（H10）：redeems.op_id 指向 ops，必须在 ops 之前删；自引用的冲销行同一条 DELETE 里一起删
  "redeems",
  "image_jobs",
  "product_aliases",
  "product_barcodes",
  "products",
  "removed",
  "ops",
  "pairing_tokens",
] as const;

/**
 * skipMissingTables：只给「从备份恢复后重放删除记录」用（jobs/account-purge.ts 的 replayDeletion）。恢复出来的库停在备份那一刻的迁移上，
 * 比它新的表（比如 0008 之前的备份没有 redeems）还不存在；先查一遍当前 schema 里有哪些表，不存在的跳过，别的错误照常抛。
 * 平时（演示重置、注销清除）不传：少了表就该报错。
 */
export async function wipeStoreData(tx: StoreTx, o: { skipMissingTables?: boolean } = {}): Promise<void> {
  let present: Set<string> | null = null;
  if (o.skipMissingTables) {
    const r = await sql<{ t: string }>`SELECT table_name AS t FROM information_schema.tables
      WHERE table_schema = current_schema() AND table_type = 'BASE TABLE'`.execute(tx.trx);
    present = new Set(r.rows.map((x) => x.t));
  }
  for (const t of STORE_DATA_TABLES) {
    if (present && !present.has(t)) continue;
    await tx.trx.deleteFrom(t).where("store_id", "=", tx.storeId).execute();
  }
}
