import Foundation
import GRDB

// 改进价（§5.2「改进价」、§4.3 reprice，§14 H11）：进货 / 期初的单价记错了，事后改最近那一次的。
// - 手机不自己算成本（§5 开头）：这里只找「要改的是哪一行」给页面显示，做出 `reprice` op；货值、平均进价、补记都由服务器算，
//   结果随同一次请求的拉取落库。
// - 只能联网提交（`OpType.onlineOnly`）：页面先 `SyncEngine.drainForOnline`，再 `repriceTarget` 读本机基线，`repriceOp` 做出 op，
//   `SyncEngine.submitOnline` 交。服务器在店铺锁里重新找一遍目标行，对不上就拒，手机这边找错了不会改错账。
// - 没进价的商品（`cost_known = false`）不走这里，照旧「补进价」。

/// 最近一次带进价的进货 / 期初（22 改商品页「最近一次进货：12月1日，5 箱，每箱 ¥58.00」）
public struct RepriceTarget: Hashable, Sendable {
    public enum Kind: String, Sendable { case stockIn = "stock_in", opening }
    /// 为什么这一行改不了（服务器也会拒，这里提前说）
    public enum Blocked: String, Sendable {
        /// 最初那次已经不在手机本地的 35 天里（服务器 `too_old`）
        case tooOld
        /// 那次进货被迟到补偿过，价没进货值（服务器 `late_compensated`）
        case lateCompensated
    }
    public let entryId: UUID
    public let productId: UUID
    public let kind: Kind
    /// 最初那次的时间（改过价的是最早那一次进货 / 期初的时间，不是改价那天）
    public let firstOccurredAt: String
    /// 进货：每件多少个基本单位、进了几件、件的叫法（「箱」）；期初：都为空
    public let packQty: Int64?
    public let packCount: Int64?
    public let unitName: String?
    /// 这一行的基本单位数（进货 = 件数 × 每件个数；期初 = 当时数量的变化，可能是 0 或负）
    public let qtyDelta: Int64
    /// 当时记的单价：进货是每件（箱）的，期初是每个基本单位的
    public let unitCostFen: Fen
    /// 以前改过价（这一行是改价产生的新行）
    public let repriced: Bool
    /// 商品现在的账面版本（交的时候带，别的手机又记了账会被拒 stale）
    public let stockVer: Int64
    public let blocked: Blocked?

    /// 「12-01」这样的日期（上海）
    public var firstDay: String { String(firstOccurredAt.prefix(10)) }
    /// 进货行的总价上限检查用的件数；期初不用
    var limitPackCount: Int64? { kind == .stockIn ? packCount : nil }
}

/// 服务器拒绝改进价的原因（契约 `OpResult.reason`）；不认识的值落到 `.other`，页面说通用的那句
public enum RepriceRejection: String, Sendable, CaseIterable {
    case noProduct = "no_product", noTarget = "no_target", targetVoided = "target_voided", notLatest = "not_latest"
    case lateCompensated = "late_compensated", tooOld = "too_old", samePrice = "same_price", overLimit = "over_limit", idTaken = "id_taken"
    case other

    public init(reason: String?) { self = reason.flatMap(RepriceRejection.init(rawValue:)) ?? .other }

    /// 账已经变了、重新看一眼「最近一次进货」再改就行的那几种（页面重读目标行）
    public var shouldReload: Bool { self == .targetVoided || self == .notLatest || self == .noTarget }
}

/// `repriceOp` 的结果
public enum RepricePrepared: Sendable {
    case submit(Op)
    /// 目标行变了（别的手机又进了货、撤销了、改过价），或账面版本变了：让人重新看一眼
    case changed
    /// 商品没了，或这台手机看不到进价
    case gone
}

extension LocalDB {
    /// 这个商品最近一次带进价的进货 / 期初（和服务器 `repriceTarget` 同一条规则：`seq` 最大的、未撤销、非冲销、带单价的原行）。
    /// 没有返回 nil：没进过带价的货、最近 35 天没进过（更早的流水手机上没有）、收银员手机。
    /// 读的是服务器基线，不看本机没传的账：页面进来先 `drainForOnline`。`now` 用来判 35 天
    public func repriceTarget(_ productId: UUID, now: Date = Date()) throws -> RepriceTarget? {
        try writer.read { db in try Self.repriceTarget(db, productId, now: now) }
    }

    static func repriceTarget(_ db: Database, _ productId: UUID, now: Date) throws -> RepriceTarget? {
        guard let s = try currentSession(db), s.holdsPrivateData else { return nil }
        let pid = try canonicalProductId(db, productId)
        guard let ver = try Int64.fetchOne(db, sql: "SELECT stock_ver FROM product_private WHERE product_id = ?", arguments: [pid.uuidString]) else { return nil }
        guard let r = try Row.fetchOne(db, sql: """
            SELECT * FROM entry
            WHERE product_id = ? AND type IN ('stock_in', 'opening') AND seq IS NOT NULL
              AND reverses_entry_id IS NULL AND voided_at IS NULL AND unit_cost_fen IS NOT NULL
              AND (flags IS NULL OR COALESCE(json_extract(flags, '$.rejected'), 0) = 0)
            ORDER BY seq DESC LIMIT 1
            """, arguments: [pid.uuidString]) else { return nil }
        let type: String = r["type"]
        guard let kind = RepriceTarget.Kind(rawValue: type) else { return nil }
        let flags: String? = r["flags"]
        var first: String = r["occurred_at"]
        var repriced = false
        if let flags, let d = flags.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let rp = obj["reprice"] as? [String: Any] {
            repriced = true
            if let f = rp["first_occurred_at"] as? String { first = f }
        }
        // 35 天：和本地修剪、服务器下发同一条界线（上海今天往前第 34 天的零点）
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var blocked: RepriceTarget.Blocked?
        if let cutoff = cal.date(byAdding: .day, value: -(familyLedgerDays - 1), to: cal.startOfDay(for: now)), first < Op.formatTimestamp(cutoff) {
            blocked = .tooOld
        }
        // 被迟到补偿过：同一个 op、同一个商品有补偿行
        if blocked == nil, let opId: String = r["op_id"],
           try Bool.fetchOne(db, sql: """
               SELECT EXISTS(SELECT 1 FROM entry WHERE op_id = ? AND product_id = ? AND reverses_entry_id IS NULL
                 AND COALESCE(json_extract(flags, '$.late_before_count'), 0) = 1)
               """, arguments: [opId, pid.uuidString]) == true {
            blocked = .lateCompensated
        }
        guard let cost: Int64 = r["unit_cost_fen"] else { return nil }
        return RepriceTarget(entryId: try parseUUID(r["id"]), productId: pid, kind: kind, firstOccurredAt: first,
                             packQty: kind == .stockIn ? r["pack_qty"] : nil, packCount: kind == .stockIn ? r["pack_count"] : nil,
                             unitName: kind == .stockIn ? r["unit_name"] : nil, qtyDelta: r["qty_delta"], unitCostFen: Fen(cost),
                             repriced: repriced, stockVer: ver, blocked: blocked)
    }

    /// 排空之后调：本机基线里的目标行还是人看到的那一行（`expected`：同一行、同一个账面版本）就做出 `reprice` op；
    /// 变了返回 `.changed` 让人重新看，不交。新单价超上限、和原价一样时抛 `ValidationError`（页面先自己挡）。
    /// 每次新 op、新 entry id；**没连上、不知道成没成时不要再调**，拿原来那个 op 原样重交（`submitOnline` 幂等）
    public func repriceOp(expected: RepriceTarget, unitCostFen: Fen, at now: Date = Date()) throws -> RepricePrepared {
        guard let t = try repriceTarget(expected.productId, now: now) else { return .gone }
        guard t.entryId == expected.entryId, t.stockVer == expected.stockVer, t.blocked == nil else { return .changed }
        guard unitCostFen != t.unitCostFen else { throw invalid("新进价和原来一样") }
        return .submit(Op(occurredAt: now, payload: try RepricePayload(entryId: UUID(), targetEntryId: t.entryId, productId: t.productId,
                                                                      unitCostFen: unitCostFen, baseVer: t.stockVer,
                                                                      targetPackCount: t.limitPackCount)))
    }
}
