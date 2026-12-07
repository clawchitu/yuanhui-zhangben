// 换购（§3.3 redeems、§4.3 redeem、§14 H10）：不带商品、不动库存和货值的一笔收入，写一行 redeems，不碰 entries / products。
// 调用方（push.ts、routes/held.ts）已拿店铺锁、判过权限和 schema，并先写好 ops 这一行（redeems.op_id 外键指向它）。
// redeem_id 已被占用（含服务器派生的冲销行 id）、金额不在 1…99,999,999 → rejected invalid 并留档，不让主键 / CHECK 冲突变成 500。
// 撤销走 void（target.redeem_id）：原行打 voided_at，加一行金额取反、reverses_id 指向原行、occurred_at = 撤销时间的冲销行。
import type { Kysely, Selectable } from "kysely";
import type { Database } from "../db.ts";
import type { StoreTx } from "../sync/lock.ts";
import { Remap } from "../sync/aliases.ts";
import type { Outcome } from "../sync/catalog.ts";
import { LIMITS } from "./allocation.ts";
import { bad, guarded, type LedgerContext } from "./apply.ts";
import { derivedId } from "./ids.ts";

export type RedeemRow = Selectable<Database["redeems"]>;

interface RedeemPayload {
  redeem_id: string;
  amount_fen: number;
}

/**
 * 库里 uuid 列认的写法。ops.schema.json 的 format: uuid（ajv-formats）还放行 `urn:uuid:` 前缀，Postgres 不认、查询报 22P02，
 * 记账类 op 出 22xxx 是整个请求 500（push.ts）。所以换购的两个入口先按这条判，不合 → rejected invalid 并留档。
 * 与 void.ts 的 UUID 同一条正则（那边用在权限事实上）。
 */
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
function checkRedeemId(id: unknown): asserts id is string {
  if (typeof id !== "string" || !UUID.test(id)) bad(`redeem_id 格式不对：${String(id)}`);
}

export async function loadRedeem(tx: { trx: Kysely<Database>; storeId: string }, id: string): Promise<RedeemRow | undefined> {
  return tx.trx.selectFrom("redeems").selectAll().where("store_id", "=", tx.storeId).where("id", "=", id.toLowerCase()).executeTakeFirst();
}

async function redeemFree(tx: StoreTx, id: string) {
  if (await loadRedeem(tx, id)) bad(`redeem_id ${id} 已被占用`);
}

export async function applyRedeem(tx: StoreTx, ctx: LedgerContext, p: RedeemPayload): Promise<Outcome> {
  return guarded(tx, new Remap(), async () => {
    // schema 已经判过；暂存后确认入账（held.ts）也走这里，再判一次，不靠调用方
    if (!Number.isSafeInteger(p.amount_fen) || p.amount_fen < 1 || BigInt(p.amount_fen) > LIMITS.maxLineAmountFen) bad(`换购金额超出范围：${p.amount_fen}`);
    checkRedeemId(p.redeem_id);
    const id = p.redeem_id.toLowerCase();
    await redeemFree(tx, id);
    await tx.trx
      .insertInto("redeems")
      .values({
        id,
        store_id: tx.storeId,
        op_id: ctx.opId,
        amount_fen: String(p.amount_fen),
        device_id: ctx.deviceId,
        occurred_at: ctx.occurredAt,
        received_at: ctx.now,
        flags: JSON.stringify(ctx.flags),
        rev: String(await tx.nextRev()),
      })
      .execute();
  });
}

/**
 * 撤销一笔换购（void.ts 在 guarded 里调）。找不到、目标是冲销行 → invalid；已撤销 → 无操作（撤销两次，§4.4）。
 * 冲销行的 id 由店和这次撤销的 op id 派生（一个 void 只撤一行），撞上已有的行 → invalid。
 */
export async function voidRedeem(tx: StoreTx, ctx: LedgerContext, redeemId: string): Promise<void> {
  checkRedeemId(redeemId);
  const r = await loadRedeem(tx, redeemId);
  if (!r) bad("要撤销的换购不存在");
  if (r.reverses_id !== null) bad("换购的冲销行不能撤销");
  if (r.voided_at !== null) return;
  const id = derivedId(tx.storeId, "redeem", ctx.opId.toLowerCase());
  await redeemFree(tx, id);
  await tx.trx
    .insertInto("redeems")
    .values({
      id,
      store_id: tx.storeId,
      op_id: ctx.opId,
      reverses_id: r.id,
      amount_fen: String(-BigInt(r.amount_fen)),
      device_id: ctx.deviceId,
      occurred_at: ctx.occurredAt,
      received_at: ctx.now,
      flags: JSON.stringify(ctx.flags),
      rev: String(await tx.nextRev()),
    })
    .execute();
  await tx.trx
    .updateTable("redeems")
    .set({ voided_at: ctx.occurredAt, voided_by_device: ctx.deviceId, rev: String(await tx.nextRev()) })
    .where("store_id", "=", tx.storeId)
    .where("id", "=", r.id)
    .execute();
}
