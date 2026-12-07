// 移动加权平均与成本（§5.2，规则，不许改口径）。纯函数，不查库：输入商品的四个量 (q, v, c, k) 和一个动作，
// 输出新的四个量和要写的流水草稿（按产生顺序）。S05b 的 apply.ts / void.ts 在店铺锁内读出商品、调这里、把草稿写进 entries。
// 向量：contracts/vectors/cost.json（每一组逐步、逐分对照）。全部整数分 BigInt，除法一律 roundDiv（§5.0）。
//
// 本文件也给 cost.json 里 S06 的动作（盘点、过期扔掉、退货）实现了纯算法，因为向量是同一份；op 处理函数在 S06。
import { roundDiv } from "./rounddiv.ts";

export type EntryType = "sale" | "stock_in" | "opening" | "count" | "cost_adjust" | "cost_fix" | "expire_loss" | "supplier_return";

/** 一个商品的成本状态（§5.2）：q = stock_qty，v = stock_value_fen，c = last_cost_fen，k = cost_known */
export interface CostState {
  q: bigint;
  v: bigint;
  c: bigint | null;
  k: boolean;
}

/** 流水草稿：数量和金额字段同 entries 表（§3.3） */
export interface Draft {
  type: EntryType;
  qty_delta: bigint;
  amount_fen: bigint;
  list_amount_fen: bigint;
  cogs_fen: bigint;
  value_delta_fen: bigint;
  cost_missing: boolean;
  /** stock_in：每件单价；cost_fix：补记用的单位成本 b；opening 填了进价时存 b；冲销行照抄原行、不取反 */
  unit_cost_fen: bigint | null;
}

/** 冲销草稿：指向被冲的那一行（调用方的引用，库里是 entry id） */
export interface ReversalDraft<R> extends Draft {
  reverses: R;
}

/** cost_fix 草稿：补记了哪些卖出行（这些行要写 cost_fix_entry_id，本身的 cogs / value_delta 不改） */
export interface CostFixDraft<R> extends Draft {
  type: "cost_fix";
  covers: R[];
}

/** 等待成本补记的卖出行：cost_missing、未撤销、未补记过、不是冲销行 */
export interface MissingSale<R> {
  ref: R;
  /** 卖出的基本单位数（正数，= −qty_delta） */
  qty: bigint;
  amount_fen: bigint;
}

export class CostError extends Error {
  readonly code = "invalid";
}

/**
 * 落库、下发的取值范围。数量（products.stock_qty、entries.qty_delta）是 integer；
 * 金额、货值、成本（stock_value_fen、last_cost_fen、amount_fen、list_amount_fen、cogs_fen、value_delta_fen、unit_cost_fen）
 * 既要存得进 bigint 列（0001_init.sql，±2^63），又要能经契约下发（openapi.yaml 的 SignedFen / Fen：JSON 安全整数 ±(2^53−1)），取两者更严，即 FEN。
 * 数量的 INT32 本身比安全整数严，不用再合并。
 * BigInt 只保证中间计算精确，结果还得落得进这些范围（§14 S05-4 第二层：超界拒 invalid 并留档，在写库之前判）。
 */
export const INT32 = { min: -(2n ** 31n), max: 2n ** 31n - 1n } as const;
export const INT64 = { min: -(2n ** 63n), max: 2n ** 63n - 1n } as const;
/** 契约 SignedFen：JSON 安全整数 ±9007199254740991 */
export const SAFE = { min: -(2n ** 53n - 1n), max: 2n ** 53n - 1n } as const;
const stricter = (a: { min: bigint; max: bigint }, b: { min: bigint; max: bigint }) => ({ min: a.min > b.min ? a.min : b.min, max: a.max < b.max ? a.max : b.max }) as const;
/** 金额类列的有效范围 = INT64 ∩ SAFE */
export const FEN = stricter(INT64, SAFE);

function inRange(x: bigint, r: { min: bigint; max: bigint }, what: string) {
  if (x < r.min || x > r.max) throw new CostError(`${what} = ${x} 超出列范围（bigint / integer 与契约 SignedFen 取更严）[${r.min}, ${r.max}]`);
}

/** 返回前统一检查新状态和每条流水草稿都存得进库；越界整步拒绝（纯函数，抛出时调用方什么都没改） */
function storable<S extends Step<unknown>>(step: S): S {
  const { state: s, entries } = step;
  inRange(s.q, INT32, "stock_qty");
  inRange(s.v, FEN, "stock_value_fen");
  if (s.c !== null) inRange(s.c, FEN, "last_cost_fen");
  for (const e of entries) {
    inRange(e.qty_delta, INT32, `${e.type}.qty_delta`);
    for (const k of ["amount_fen", "list_amount_fen", "cogs_fen", "value_delta_fen"] as const) inRange(e[k], FEN, `${e.type}.${k}`);
    if (e.unit_cost_fen !== null) inRange(e.unit_cost_fen, FEN, `${e.type}.unit_cost_fen`);
  }
  return step;
}

/** 改进价的补记行（§5.2「改进价」，§14 H11）：类型借用 cost_fix，但不挂任何卖出行；写库时 flags 加 reprice_fix */
export type RepriceFixDraft = Draft & { type: "cost_fix"; repriceFix: true };

export interface Step<R> {
  state: CostState;
  entries: Array<Draft | ReversalDraft<R> | CostFixDraft<R> | RepriceFixDraft>;
}

const zero = (type: EntryType): Draft => ({
  type,
  qty_delta: 0n,
  amount_fen: 0n,
  list_amount_fen: 0n,
  cogs_fen: 0n,
  value_delta_fen: 0n,
  cost_missing: false,
  unit_cost_fen: null,
});

/** 当前单位成本 u：k 真且 q > 0 时 roundDiv(v, q)，否则 c */
export function unitCost(s: CostState): bigint | null {
  return s.k && s.q > 0n ? roundDiv(s.v, s.q) : s.c;
}

function known(s: CostState): bigint {
  if (s.c === null) throw new Error("cost_known 为真时 last_cost_fen 不能为空");
  return s.c;
}

/** 调整：金额为 0 的不记（§5.2 通则，§14 Q2） */
function adjust(entries: Draft[], s: CostState, target: bigint): CostState {
  const d = target - s.v;
  if (d !== 0n) entries.push({ ...zero("cost_adjust"), value_delta_fen: d });
  return { ...s, v: target };
}

/** 成本补记（§5.2）：没有可补记的行不记 */
function costFix<R>(missing: MissingSale<R>[], b: bigint): CostFixDraft<R>[] {
  if (missing.length === 0) return [];
  const amount = missing.reduce((x, m) => x + m.amount_fen, 0n);
  const qty = missing.reduce((x, m) => x + m.qty, 0n);
  return [{ ...zero("cost_fix"), type: "cost_fix", amount_fen: amount, cogs_fen: qty * b, unit_cost_fen: b, covers: missing.map((m) => m.ref) }];
}

/**
 * 按卖出的取法算 n 个的成本（卖出、过期扔掉、退货共用，§5.2）。只在 k 为真时调用。
 * q > 0：take = min(n, q)；cogs = (take = q ? v : roundDiv(v × take, q)) + (n − take) × u；n ≥ q 时 c = u。
 * q ≤ 0：cogs = n × c。
 */
function takeCost(s: CostState, n: bigint): { cogs: bigint; c: bigint } {
  const c = known(s);
  if (s.q > 0n) {
    const u = roundDiv(s.v, s.q);
    const take = n < s.q ? n : s.q;
    const cogs = (take === s.q ? s.v : roundDiv(s.v * take, s.q)) + (n - take) * u;
    return { cogs, c: n >= s.q ? u : c };
  }
  return { cogs: n * c, c };
}

function nonNegative(x: bigint, what: string) {
  if (x < 0n) throw new CostError(`${what}不能为负：${x}`);
}

/** 进货 n 个基本单位、总价 T（unitCostFen = 录入的每件单价，只存档） */
function stockInRaw<R>(s: CostState, n: bigint, T: bigint, unitCostFen: bigint, missing: MissingSale<R>[]): Step<R> {
  if (n <= 0n) throw new CostError(`进货数量必须为正：${n}`);
  nonNegative(T, "进货总价");
  const b = roundDiv(T, n);
  const line: Draft = { ...zero("stock_in"), qty_delta: n, amount_fen: T, list_amount_fen: T, value_delta_fen: T, unit_cost_fen: unitCostFen };
  if (s.k && s.q > 0n) return { state: { q: s.q + n, v: s.v + T, c: b, k: true }, entries: [line] };
  const entries: Array<Draft | CostFixDraft<R>> = [line];
  const q = s.q + n;
  const target = q > 0n ? roundDiv(T * q, n) : q * b;
  const after = adjust(entries, { ...s, q, v: s.v + T }, target);
  if (!s.k) entries.push(...costFix(missing, b));
  return { state: { ...after, c: b, k: true }, entries };
}

/** 卖出 n 个基本单位，实收 amount（已分摊）、原价 list */
function saleRaw<R>(s: CostState, n: bigint, amount: bigint, list: bigint): Step<R> {
  nonNegative(n, "卖出数量");
  const line: Draft = { ...zero("sale"), qty_delta: -n, amount_fen: amount, list_amount_fen: list };
  if (!s.k) return { state: { ...s, q: s.q - n }, entries: [{ ...line, cost_missing: true }] };
  const { cogs, c } = takeCost(s, n);
  return { state: { q: s.q - n, v: s.v - cogs, c, k: true }, entries: [{ ...line, cogs_fen: cogs, value_delta_fen: -cogs }] };
}

/** 盘点数到 N（§5.2；版本校验在 §5.6，不在这里）。d = 0 也记一条全 0 的 count */
function countRaw<R>(s: CostState, N: bigint): Step<R> {
  nonNegative(N, "盘点数");
  const d = N - s.q;
  if (d === 0n) return { state: s, entries: [zero("count")] };
  let vd = 0n;
  if (s.k && s.q > 0n) vd = d < 0n ? -(N === 0n ? s.v : roundDiv(s.v * -d, s.q)) : d * roundDiv(s.v, s.q);
  else if (s.k) vd = N * known(s) - s.v;
  const e: Draft = { ...zero("count"), qty_delta: d, cogs_fen: -vd, value_delta_fen: vd, cost_missing: !s.k };
  return { state: { ...s, q: N, v: s.v + vd }, entries: [e] };
}

/**
 * 期初 / 待确认补全，数到 N，进价 b（null = 没填）。按期初记，不算进货（§5.2）：
 * - 填了（含 0）：k = 真、c = b、v = N × b、q = N；k 原来为假时成本补记。
 * - 没填且 k 为真：就是一次盘点，流水记 count。
 * - 没填且 k 为假：只把数量设为 N。
 */
function openingRaw<R>(s: CostState, N: bigint, b: bigint | null, missing: MissingSale<R>[]): Step<R> {
  nonNegative(N, "期初数");
  if (b === null) {
    if (s.k) return countRaw(s, N);
    return { state: { ...s, q: N }, entries: [{ ...zero("opening"), qty_delta: N - s.q }] };
  }
  nonNegative(b, "期初进价");
  const v = N * b;
  const entries: Array<Draft | CostFixDraft<R>> = [{ ...zero("opening"), qty_delta: N - s.q, value_delta_fen: v - s.v, unit_cost_fen: b }];
  if (!s.k) entries.push(...costFix(missing, b));
  return { state: { q: N, v, c: b, k: true }, entries };
}

/** 过期扔掉 / 退给供货商 n 个：成本取法与卖出相同；扔掉记损耗，退货不计盈亏；k 为假时金额 0、标 cost_missing */
function removeStockRaw<R>(s: CostState, n: bigint, kind: "expire_loss" | "supplier_return"): Step<R> {
  nonNegative(n, "数量");
  const line: Draft = { ...zero(kind), qty_delta: -n };
  if (!s.k) return { state: { ...s, q: s.q - n }, entries: [{ ...line, cost_missing: true }] };
  const { cogs, c } = takeCost(s, n);
  return {
    state: { q: s.q - n, v: s.v - cogs, c, k: true },
    entries: [{ ...line, cogs_fen: kind === "expire_loss" ? cogs : 0n, value_delta_fen: -cogs }],
  };
}

/** 能被 void op 撤销的流水类型（cost_adjust、cost_fix 是自动生成的，跟着主流水走） */
export const VOIDABLE: ReadonlySet<EntryType> = new Set(["sale", "stock_in", "opening", "count", "expire_loss", "supplier_return"]);

/**
 * 撤销一行流水（§3.3 撤销的记法、§5.2 撤销 / 成本补记）：
 * 1. 冲销行：类型相同，数量和金额全部取反，unit_cost_fen、cost_missing 照抄。
 * 2. 被补记过的卖出（fixedBy 非空）：再冲一条 cost_fix（−实收、−数量 × b，b 取自那条 cost_fix 的 unit_cost_fen）
 *    和一条 cost_adjust（+数量 × b），让回到货架的货按补记的进价计入货值。
 * 3. k 只增不减：c、k 不回退，已经记的 cost_fix 不冲。
 * 4. 归位：k 为真，且（q ≤ 0 而 v ≠ q × c，或 q > 0 而 v < 0）时，一条 cost_adjust 归位到 v = q × c。
 */
/** 冲销行（§3.3 撤销的记法）：类型相同，数量和金额全部取反，unit_cost_fen、cost_missing 照抄 */
function reversalOf<R>(target: Draft & { ref: R }): ReversalDraft<R> {
  return {
    type: target.type,
    qty_delta: -target.qty_delta,
    amount_fen: -target.amount_fen,
    list_amount_fen: -target.list_amount_fen,
    cogs_fen: -target.cogs_fen,
    value_delta_fen: -target.value_delta_fen,
    cost_missing: target.cost_missing,
    unit_cost_fen: target.unit_cost_fen,
    reverses: target.ref,
  };
}

function voidEntryRaw<R>(s: CostState, target: Draft & { ref: R }, fixedBy?: { ref: R; b: bigint }): Step<R> {
  if (!VOIDABLE.has(target.type)) throw new CostError(`${target.type} 流水不能直接撤销`);
  const rev = reversalOf(target);
  const entries: Array<Draft | ReversalDraft<R>> = [rev];
  let st: CostState = { ...s, q: s.q + rev.qty_delta, v: s.v + rev.value_delta_fen };
  if (fixedBy) {
    if (target.type !== "sale") throw new Error("只有卖出行会被成本补记");
    const n = -target.qty_delta;
    entries.push({ ...zero("cost_fix"), amount_fen: -target.amount_fen, cogs_fen: -(n * fixedBy.b), unit_cost_fen: fixedBy.b, reverses: fixedBy.ref });
    st = adjust(entries, st, st.v + n * fixedBy.b);
  }
  if (st.k) {
    const c = known(st);
    if ((st.q <= 0n && st.v !== st.q * c) || (st.q > 0n && st.v < 0n)) st = adjust(entries, st, st.q * c);
  }
  return { state: st, entries };
}

/**
 * 改进价要的事实（§5.2「改进价」）。纯函数不查库，这几个数由调用方从流水里数出来（库：reprice.ts；内存参考实现：invariants.ts 的 MemLedger）。
 * 「最初那一行」O：目标行没被改过价就是它自己，改过的是最早那一次进货 / 期初。
 */
export interface RepriceFacts {
  /** 新单价：目标行是进货 → 每件（箱）的单价；是期初 → 每个基本单位的进价 */
  unitCostFen: bigint;
  /** 目标行是进货 → 件数 pack_count；是期初 → 数到的数 N（O 入账前的库存 + O 的 qty_delta） */
  units: bigint;
  /** Q0，只有进货用：这批的价当时摊给了多少个货。O 入账前进价已知且库存 > 0 → 入账前库存 + n；否则 n */
  poolQty: bigint;
  /** 封顶用的 Q，只有进货用：这批的价当时实际给多少个货定了价 = n + max(O 入账前库存, 0)。进价未知时入账前的货也是按这批的价定的，所以不一定等于 poolQty */
  capQty: bigint;
  /** S：O 之后未撤销的卖出原行的基本单位数之和 */
  soldAfter: bigint;
  /** F：O 那个 op 当场成本补记过、现在仍未撤销的卖出的基本单位数之和 */
  fixedQty: bigint;
}

/**
 * 改进价（§5.2「改进价」，§14 H11）：把目标行（最近一次带进价的进货 / 期初）的单价改成 f.unitCostFen。
 * 每个货摊到的差价 δ = num / den（进货：ΔT / Q0；期初：b_new − b_old），只在乘完之后 roundDiv 一次：
 * 封顶：Q = 进货当时定了价的货数 n + max(入账前库存, 0)（进价已知时就是 Q0）/ 期初数到的数 N。q + S > Q 时（库存里混进了别的货）q、S 按比例缩到合计 Q：
 * q' = Q × q / (q + S)，S' = Q × S / (q + S)（q ≤ 0 时 S' = Q − q）；否则 q' = q，S' = S。
 * - 货值：q > 0 → max(0, v + roundDiv(num × q', den))；q ≤ 0 → q × b_new（I3）。c = b_new，q、k 不变。
 * - 补记 P = [roundDiv(num × (q' + S'), den) − roundDiv(num × q', den)] + F × (b_new − b_old)（q ≤ 0 时方括号里是 roundDiv(num × S', den)），记在一条 cost_fix 的 cogs_fen 上（amount、value_delta 为 0）。
 * 流水：新行（类型、数量同目标行，金额按新价）→ 目标行的冲销行 → cost_adjust（对到目标货值，为 0 不记）→ 补记（为 0 不记）。
 * 目标行是不是「最近一次」、35 天、迟到补偿等由调用方判；这里只拒算法本身不成立的输入（类型不对、没带单价、和原价相同、负数）。
 */
function repriceRaw<R>(s: CostState, target: Draft & { ref: R }, f: RepriceFacts): Step<R> {
  if ((target.type !== "stock_in" && target.type !== "opening") || target.unit_cost_fen === null) throw new CostError(`${target.type} 流水没有可改的进价`);
  if (!s.k) throw new Error("有带进价的进货 / 期初时 cost_known 必为真");
  nonNegative(f.unitCostFen, "新进价");
  if (f.unitCostFen === target.unit_cost_fen) throw new CostError("新进价和原来一样");
  let num: bigint;
  let den: bigint;
  let bOld: bigint;
  let bNew: bigint;
  let line: Draft;
  if (target.type === "stock_in") {
    const n = target.qty_delta;
    if (n <= 0n || f.units <= 0n || f.poolQty < n || f.capQty < f.poolQty) throw new CostError(`进货行的数量不对：n=${n} 件数=${f.units} Q0=${f.poolQty}`);
    const tOld = target.amount_fen;
    const tNew = f.units * f.unitCostFen;
    num = tNew - tOld;
    den = f.poolQty;
    bOld = roundDiv(tOld, n);
    bNew = roundDiv(tNew, n);
    line = { ...zero("stock_in"), qty_delta: n, amount_fen: tNew, list_amount_fen: tNew, value_delta_fen: tNew, unit_cost_fen: f.unitCostFen };
  } else {
    nonNegative(f.units, "期初数");
    bOld = target.unit_cost_fen;
    bNew = f.unitCostFen;
    num = bNew - bOld;
    den = 1n;
    line = { ...zero("opening"), qty_delta: target.qty_delta, value_delta_fen: target.value_delta_fen + f.units * num, unit_cost_fen: bNew };
  }
  nonNegative(f.soldAfter, "之后卖出的数量");
  nonNegative(f.fixedQty, "当场补记的数量");
  const rev = reversalOf(target);
  const entries: Array<Draft | ReversalDraft<R> | RepriceFixDraft> = [line, rev];
  // 封顶（§5.2）：差价最多摊给这批的价当时摊到的那么多个货 Q（进货 Q0；期初是数到的数 N）。
  // 现有库存 q 加上之后卖掉的 S 超过 Q，说明混进了别的货（撤销了更早的卖出、盘盈）：q、S 按比例缩到合计 Q，
  // 这次改价动的钱（货值变动 + 补记）不超过 |ΔT|。库存 ≤ 0 时货值另有归位规则，S 最多算 Q − q（超卖的也是按这批的价卖的）
  const cap = target.type === "stock_in" ? f.capQty : f.units;
  const over = s.q + f.soldAfter > cap;
  const scaled = (x: bigint) => (over && s.q > 0n ? roundDiv(num * cap * x, den * (s.q + f.soldAfter)) : roundDiv(num * x, den));
  const shift = scaled(s.q);
  // 已卖出的份额：库存为正时取「合计 − 库存那份」，两份不各自舍入（否则各进 0.5 分，合计会比 ΔT 多 1 分）；
  // 封顶生效时合计正好是 num × Q / den（进价已知的进货就是 ΔT）
  const soldPart = s.q > 0n ? (over ? roundDiv(num * cap, den) : roundDiv(num * (s.q + f.soldAfter), den)) - shift : roundDiv(num * (over ? cap - s.q : f.soldAfter), den);
  const shifted = s.v + shift;
  const goal = s.q > 0n ? (shifted > 0n ? shifted : 0n) : s.q * bNew;
  const st = adjust(entries, { ...s, v: s.v + line.value_delta_fen + rev.value_delta_fen, c: bNew }, goal);
  const p = soldPart + f.fixedQty * (bNew - bOld);
  if (p !== 0n) entries.push({ ...zero("cost_fix"), type: "cost_fix", cogs_fen: p, repriceFix: true });
  return { state: st, entries };
}

/** 迟到补偿产生的流水（§5.6 第 4 条），写库时 flags 加 late_before_count */
export type LateDraft = Draft & { late: true };

/**
 * 迟到流水补偿（§5.6 第 4 条）：op 的 occurred_at 早于这个商品的 last_count_at，盘点时这些货已经算进数到的数里了。
 * 原流水照记（step 不改），再追加一条 count 补偿行，数量和货值正好抵消这一步全部流水（含 cost_adjust）对库存的影响：
 * qty_delta = −Σ qty_delta，value_delta = −Σ value_delta，按盘点的记法 cogs = −value_delta；k 为假且数量有变化时标 cost_missing。
 * 库存回到这一步之前的 q、v；c、k 用这一步之后的（k 只增不减，c 是最近一次的进价）。
 * 之后若违反 I3，或这一步让 k 由假变真（不论库存正负，§14 S06-8），补一条 cost_adjust 到 v = q × c（同样标 late；
 * 金额为 0 不记）。这一步对库存没有净影响时原样返回。
 */
function lateCompensateRaw<R>(before: CostState, step: Step<R>): Step<R> {
  const dq = step.entries.reduce((x, e) => x + e.qty_delta, 0n);
  const dv = step.entries.reduce((x, e) => x + e.value_delta_fen, 0n);
  if (dq === 0n && dv === 0n) return step;
  const after = step.state;
  const comp: LateDraft = { ...zero("count"), qty_delta: -dq, value_delta_fen: -dv, cogs_fen: dv, cost_missing: !after.k && dq !== 0n, late: true };
  const entries: Step<R>["entries"] = [...step.entries, comp];
  let st: CostState = { ...after, q: before.q, v: before.v };
  if (st.k) {
    const c = known(st);
    // 这一步让 k 由假变真：之前的 v 只是因为进价未知才是 0，不论库存正负都归位到 q × c（裁定 S06-8）
    if (!before.k || (st.q <= 0n && st.v !== st.q * c) || (st.q > 0n && st.v < 0n)) {
      const adj: Draft[] = [];
      st = adjust(adj, st, st.q * c);
      entries.push(...adj.map((a) => ({ ...a, late: true as const })));
    }
  }
  return { state: st, entries };
}

/**
 * 写库前的最后一步（apply.ts 的 writeStep 用）：迟到的先把原流水、补偿行、I3 归位组合好，再对组合后的最终状态和每条流水检查范围。
 * 范围检查不能放在补偿之前：未补偿的中间状态可能越界（库存已在 INT32 边上时迟到卖出 / 进货 1 个），
 * 而补偿后的结果和每条流水都存得下，提前检查会把合法流水终局拒收（PR #16 Codex 1，§14 S05-4）。
 */
export function settle<R>(before: CostState, step: Step<R>, late: boolean): Step<R> {
  return storable(late ? lateCompensateRaw(before, step) : step);
}

/** 不做范围检查的算法，给 writeStep 先组合再经 settle 检查；不经 writeStep 写库的调用方不许用 */
export const raw = { stockIn: stockInRaw, sale: saleRaw, removeStock: removeStockRaw, voidEntry: voidEntryRaw, reprice: repriceRaw } as const;

// 对外的入口：每一步都过 storable（§14 S05-4）
export const stockIn = <R>(...a: Parameters<typeof stockInRaw<R>>): Step<R> => storable(stockInRaw<R>(...a));
export const sale = <R>(...a: Parameters<typeof saleRaw<R>>): Step<R> => storable(saleRaw<R>(...a));
export const count = <R>(...a: Parameters<typeof countRaw<R>>): Step<R> => storable(countRaw<R>(...a));
export const opening = <R>(...a: Parameters<typeof openingRaw<R>>): Step<R> => storable(openingRaw<R>(...a));
export const removeStock = <R>(...a: Parameters<typeof removeStockRaw<R>>): Step<R> => storable(removeStockRaw<R>(...a));
export const voidEntry = <R>(...a: Parameters<typeof voidEntryRaw<R>>): Step<R> => storable(voidEntryRaw<R>(...a));
export const reprice = <R>(...a: Parameters<typeof repriceRaw<R>>): Step<R> => storable(repriceRaw<R>(...a));
