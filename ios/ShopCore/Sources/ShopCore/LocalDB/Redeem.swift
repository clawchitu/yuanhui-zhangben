import Foundation
import GRDB

// H10 换购（§3.3 `redeems`、§3.4 `redeem`、§4.3、§14 H10）：不带商品、不动库存和货值的一笔收入。
//
// 照「卖出」的做法一一对应：
// - 记一笔 = 本地 `redeem` 行 + outbox 的 `redeem` op，同一个事务；不写 `outbox_effect`（不动库存）。
// - 撤销（`LocalDB.void(.redeem(id))`）= 原行打 `voided_at`、追加本机临时冲销行（`rev` 为空、`op_id` = 这次撤销的 op、
//   金额取反、`occurred_at` = 撤销时间）、排一条 `void` op，同一个事务。服务器的冲销行 id 是它自己派生的，拉到以后
//   按 `op_id` 换掉本机这一行（同流水，§14 S09-2）。
// - 合计：**按「未撤销的原行」算**（`reverses_id` 为空且 `voided_at` 为空），不按 Σ amount_fen：收银员收不到别的手机
//   撤销产生的冲销行，只收到原行的 `voided_at`（契约 Redeem）。07c 的每日金额是另一回事，见 `ledgerDays`。
//
// 线程：这里的读接口和 `recordCards` / `lastRecord` 同一类（单次读、走索引、行数有上限），`recordRedeem` 和 `recordSale`
// 同一类（一个短的写事务，不压缩）；不属于 §8 S22a 点名不许在主线程调的那几个（`beginSession` / `recordResults` / 压缩）。

/// 一笔换购（原行）。07a / 07b 的换购卡、首页「刚记的」都读它；只有金额，没有件数
public struct RedeemRecord: Hashable, Sendable, Identifiable {
    /// 换购 id（撤销撤的就是它：`VoidTarget.redeem(id)`）
    public let id: UUID
    public let opId: UUID?
    /// 金额（分），恒为正
    public let amountFen: Int64
    public let occurredAt: String
    public let deviceId: UUID
    /// 手机名（不是人名）
    public let deviceLabel: String
    public let voided: Bool
    /// 服务器拒收了这笔（没记上），合计不算它
    public let rejected: Bool

    public var day: String { String(occurredAt.prefix(10)) }
    /// 「19:32」
    public var time: String { String(occurredAt.dropFirst(11).prefix(5)) }
    public var voidTarget: VoidTarget { .redeem(id) }
}

/// 「记的账」里的一项：一张流水卡（卖出、进货……），或一笔换购。按时间混排
public enum RecordItem: Hashable, Sendable, Identifiable {
    case card(RecordCard)
    case redeem(RedeemRecord)

    /// 列表里的稳定标识（卡是 op id，换购是换购 id；两者不会撞）
    public var id: String {
        switch self {
        case .card(let c): c.id
        case .redeem(let r): r.id.uuidString
        }
    }

    public var occurredAt: String {
        switch self {
        case .card(let c): c.occurredAt
        case .redeem(let r): r.occurredAt
        }
    }

    public var day: String { String(occurredAt.prefix(10)) }
    public var time: String { String(occurredAt.dropFirst(11).prefix(5)) }

    public var kindText: String {
        switch self {
        case .card(let c): c.kindText
        case .redeem: "换购"
        }
    }

    /// 卡片上的大数（换购就是它的金额）
    public var amountFen: Int64? {
        switch self {
        case .card(let c): c.amountFen
        case .redeem(let r): r.amountFen
        }
    }

    public var rejected: Bool {
        switch self {
        case .card(let c): c.rejected
        case .redeem(let r): r.rejected
        }
    }

    /// 整笔都撤了（卡片划掉）
    public var voided: Bool {
        switch self {
        case .card(let c): c.allVoided
        case .redeem(let r): r.voided
        }
    }
}

extension LocalDB {
    /// 记一笔换购：写本地 `redeem` 行 + `redeem` op，**同一个事务**，不动库存。金额 1…99,999,999 分（0 元拒，§5.0）。
    /// 家用、收银员都能记（权限同卖出）。返回刚记的这一笔，首页「刚记的」直接用。
    @discardableResult
    public func recordRedeem(amountFen: Fen, redeemId: UUID = UUID(), opId: UUID = UUID(), at now: Date = Date()) throws -> RedeemRecord {
        let payload = try RedeemPayload(redeemId: redeemId, amountFen: amountFen)
        let op = Op(id: opId, occurredAt: now, payload: payload)
        let ts = Op.formatTimestamp(now)
        return try writer.write { db in
            let s = try Self.requireSession(db)
            try Self.checkCanQueue(db, op, session: s)
            try db.execute(sql: "INSERT INTO redeem (id, op_id, amount_fen, device_id, occurred_at) VALUES (?, ?, ?, ?, ?)",
                           arguments: [redeemId.uuidString, opId.uuidString, amountFen.raw, s.deviceId.uuidString, ts])
            try faultHook?(.afterEntriesBeforeOutbox)
            try Self.enqueue(db, op, session: s, effects: [])
            return RedeemRecord(id: redeemId, opId: opId, amountFen: amountFen.raw, occurredAt: ts, deviceId: s.deviceId,
                                deviceLabel: s.deviceLabel, voided: false, rejected: false)
        }
    }

    /// 撤一笔换购（在 `void` 的写事务里调）。规则同卖出：家用任意；收银员只能本机、今天的（服务器按收到那天再判一次）。
    func voidRedeem(_ db: Database, _ id: UUID, op: Op, session s: LocalSession, ts: String, today: String) throws -> VoidOutcome {
        guard let r = try Row.fetchOne(db, sql: "SELECT * FROM redeem WHERE id = ?", arguments: [id.uuidString])
        else { throw invalid("要撤销的换购不在本机") }
        guard (r["reverses_id"] as String?) == nil else { throw invalid("换购的冲销行不能撤销") }
        guard !Self.isRejectedFlag(r["flags"]) else { throw invalid("这笔换购没记上，不用撤销") }
        if !s.holdsPrivateData {
            guard (r["device_id"] as String) == s.deviceId.uuidString, (r["occurred_at"] as String).hasPrefix(today)
            else { throw invalid("只能撤这台手机今天记的换购，昨天的找家里人") }
        }
        guard (r["voided_at"] as String?) == nil else { return .alreadyVoided }
        let amount: Int64 = r["amount_fen"]
        let (reversed, overflow) = Int64(0).subtractingReportingOverflow(amount)
        guard !overflow else { throw invalid("金额超出范围") }
        try db.execute(sql: """
            INSERT INTO redeem (id, op_id, reverses_id, amount_fen, device_id, occurred_at) VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [UUID().uuidString, op.id.uuidString, id.uuidString, reversed, s.deviceId.uuidString, ts])
        try db.execute(sql: "UPDATE redeem SET voided_at = ? WHERE id = ?", arguments: [ts, id.uuidString])
        try faultHook?(.afterEntriesBeforeOutbox)
        try Self.enqueue(db, op, session: s, effects: [])
        return .voided(opId: op.id, lines: 1)
    }

    /// 换购卡的取数条件：原行（非冲销）；收银员只看本机的（§3.4、§6.2 07b）
    static func redeemFilter(_ s: LocalSession) -> (String, [DatabaseValueConvertible]) {
        s.holdsPrivateData ? ("reverses_id IS NULL", []) : ("reverses_id IS NULL AND device_id = ?", [s.deviceId.uuidString])
    }

    static func redeemRecords(_ db: Database, _ s: LocalSession, where cond: String, args: [DatabaseValueConvertible],
                              limitRows: Int = 5000) throws -> [RedeemRecord] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT r.*, d.label AS d_label, o.status AS o_status
            FROM (SELECT *, rowid AS rid FROM redeem WHERE \(cond) ORDER BY occurred_at DESC, rowid DESC LIMIT ?) r
            LEFT JOIN device_label d ON d.device_id = r.device_id
            LEFT JOIN outbox o ON o.id = r.op_id AND o.store_id = ?
            ORDER BY r.occurred_at DESC, r.rid DESC
            """, arguments: StatementArguments(args + [limitRows, s.storeId.uuidString]))
        return try rows.map { r in
            let device = try parseUUID(r["device_id"])
            return RedeemRecord(id: try parseUUID(r["id"]), opId: try (r["op_id"] as String?).map(parseUUID),
                                amountFen: r["amount_fen"], occurredAt: r["occurred_at"], deviceId: device,
                                deviceLabel: device == s.deviceId ? s.deviceLabel : (r["d_label"] ?? "别的手机"),
                                voided: (r["voided_at"] as String?) != nil,
                                rejected: (r["o_status"] as String?) == OutboxItem.Status.rejected.rawValue
                                    || Self.isRejectedFlag(r["flags"]))
        }
    }

    /// 某一天（上海）的换购，新的在前（含已撤销的；收银员只有本机的）
    public func redeems(on day: CalendarDate) throws -> [RedeemRecord] {
        let (from, to) = Self.dayBounds(day)
        return try writer.read { db in
            guard let s = try Self.currentSession(db) else { return [] }
            let (f, a) = Self.redeemFilter(s)
            return try Self.redeemRecords(db, s, where: "\(f) AND occurred_at BETWEEN ? AND ?", args: a + [from, to])
        }
    }

    /// 「记的账」某一天（上海）的列表：流水卡和换购按时间混排，新的在前。同一个读事务里取，两边是同一份快照
    public func recordItems(on day: CalendarDate) throws -> [RecordItem] {
        let (from, to) = Self.dayBounds(day)
        return try writer.read { db in
            guard let s = try Self.currentSession(db) else { return [] }
            let (cf, ca) = Self.cardFilter(s)
            let cards = try Self.cards(db, s, where: "\(cf) AND occurred_at BETWEEN ? AND ?", args: ca + [from, to])
            let (rf, ra) = Self.redeemFilter(s)
            let redeems = try Self.redeemRecords(db, s, where: "\(rf) AND occurred_at BETWEEN ? AND ?", args: ra + [from, to])
            return Self.mergeByTime(cards, redeems)
        }
    }

    /// 两边都已按时间从新到旧排好；同一毫秒的流水卡排前面
    static func mergeByTime(_ cards: [RecordCard], _ redeems: [RedeemRecord]) -> [RecordItem] {
        var out: [RecordItem] = []
        out.reserveCapacity(cards.count + redeems.count)
        var i = 0, j = 0
        while i < cards.count || j < redeems.count {
            if j == redeems.count || (i < cards.count && cards[i].occurredAt >= redeems[j].occurredAt) {
                out.append(.card(cards[i])); i += 1
            } else {
                out.append(.redeem(redeems[j])); j += 1
            }
        }
        return out
    }

    /// 首页「刚记的」：最近一张还没全撤的流水卡和最近一笔没撤的换购里，较新的那个（本地有的范围内）。
    /// 换购只有金额，没有件数。和 `lastRecord` 一样不滤掉被拒的（调用方看 `rejected`）
    public func lastRecordItem() throws -> RecordItem? {
        try writer.read { db in
            guard let s = try Self.currentSession(db) else { return nil }
            let (cf, ca) = Self.cardFilter(s)
            let card = try Self.cards(db, s, where: "\(cf) AND voided_at IS NULL", args: ca, limitRows: 200).first
            let (rf, ra) = Self.redeemFilter(s)
            let redeem = try Self.redeemRecords(db, s, where: "\(rf) AND voided_at IS NULL", args: ra, limitRows: 1).first
            switch (card, redeem) {
            case (let c?, let r?): return c.occurredAt >= r.occurredAt ? .card(c) : .redeem(r)
            case (let c?, nil): return .card(c)
            case (nil, let r?): return .redeem(r)
            case (nil, nil): return nil
            }
        }
    }

    /// 某一天（上海）换购收了多少：**未撤销的原行**之和（不按 Σ amount_fen，见文件头），被拒的不算；收银员只算本机的。
    /// 给 07a / 07b 当天的合计用；07c 每天的金额（撤销算在撤销那天）用 `ledgerDays`
    ///
    /// **这是「未撤销原行之和」，不是服务器日报的 `redeem_fen`。** 家用跨天撤销时两个数不一样：昨天记 ¥5、今天撤掉，
    /// 服务器的 `redeem_fen` 是昨天 +5、今天 −5（冲销行算在撤销那天，§5.3）；这里是昨天 0、今天 0（撤掉的原行整笔不算）。
    /// 看账页（09 / 10）的「换购」一行取服务器的 `redeem_fen`（`ReportToday` / `ReportMonth`），不要拿这个函数去对账。
    public func redeemOpenTotalFen(on day: CalendarDate) throws -> Int64 {
        let (from, to) = Self.dayBounds(day)
        return try writer.read { db in
            guard let s = try Self.currentSession(db) else { return 0 }
            let (f, a) = Self.redeemFilter(s)
            return try Int64.fetchOne(db, sql: """
                SELECT COALESCE(SUM(amount_fen), 0) FROM redeem
                WHERE \(f) AND voided_at IS NULL AND occurred_at BETWEEN ? AND ?
                  AND (flags IS NULL OR COALESCE(json_extract(flags, '$.rejected'), 0) = 0)
                """, arguments: StatementArguments(a + [from, to])) ?? 0
        }
    }

    /// 这笔换购能不能撤：规则同卖出。家用 / 审核 = 还没撤；收银员另要本机记的、今天（上海）的（§6 第③条，最终以服务器收到
    /// 那天为准）。没记上的（被拒）不用撤
    public func canVoid(_ r: RedeemRecord, now: Date = Date()) throws -> Bool {
        guard let s = try currentSession(), Capabilities(role: s.role).canSend(.void), !r.voided, !r.rejected else { return false }
        if s.holdsPrivateData { return true }
        return r.deviceId == s.deviceId && r.day == Self.shanghaiDay(now).description
    }

    /// 列表里的一项能不能撤（流水卡走 `canVoid(_: RecordCard)`）
    public func canVoid(_ item: RecordItem, now: Date = Date()) throws -> Bool {
        switch item {
        case .card(let c): try canVoid(c, now: now)
        case .redeem(let r): try canVoid(r, now: now)
        }
    }

    // MARK: - 同步落库（在 `applySyncResponse` 的事务里调）

    /// 写入拉下来的换购（同 id 覆盖）。本机的临时冲销行（`rev` 为空）按 `op_id` 换成服务器的行；收银员只留本机的。
    /// 原行的 `voided_at` 合并不覆盖：本机在途的撤销（临时冲销行的 void op 还待传）优先，直到它确认（同流水，PR #36 必须修 3）
    static func applyPulledRedeems(_ db: Database, _ redeems: [SyncResponse.Redeem], session s: LocalSession,
                                   labels: inout [UUID: String]) throws {
        for op in Set(redeems.compactMap(\.opId)) {
            try db.execute(sql: "DELETE FROM redeem WHERE op_id = ? AND rev IS NULL AND reverses_id IS NOT NULL",
                           arguments: [op.uuidString])
        }
        for r in redeems {
            // 服务器不给收银员发别的手机的（§4.2）；万一发了也不落库
            if !s.holdsPrivateData && r.deviceId != s.deviceId { continue }
            let flags: String? = r.flags?.lateFromRevoked == true ? #"{"late_from_revoked":true}"# : nil
            try db.execute(sql: """
                INSERT INTO redeem (id, rev, op_id, reverses_id, amount_fen, device_id, occurred_at, voided_at, flags)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                ON CONFLICT(id) DO UPDATE SET rev = excluded.rev, op_id = excluded.op_id, reverses_id = excluded.reverses_id,
                  amount_fen = excluded.amount_fen, device_id = excluded.device_id, occurred_at = excluded.occurred_at,
                  flags = excluded.flags,
                  voided_at = CASE WHEN excluded.voided_at IS NULL AND redeem.voided_at IS NOT NULL AND EXISTS (
                      SELECT 1 FROM redeem x JOIN outbox o ON o.id = x.op_id AND o.store_id = ?10
                      WHERE x.reverses_id = redeem.id AND x.rev IS NULL AND o.status = 'pending')
                    THEN redeem.voided_at ELSE excluded.voided_at END
                """, arguments: [r.id.uuidString, r.rev, r.opId?.uuidString, r.reversesId?.uuidString, r.amountFen,
                                 r.deviceId.uuidString, try normalizeTimestamp(r.occurredAt),
                                 try r.voidedAt.map(normalizeTimestamp), flags, s.storeId.uuidString])
            if let l = r.deviceLabel, r.deviceId != s.deviceId { labels[r.deviceId] = l }
        }
    }

    /// 一个 op 被拒之后本机的换购行怎么办（同流水）：被拒的 void 把原行的撤销标记和临时冲销行退掉（服务器上这笔没撤；
    /// 已经有服务器冲销行的不退）；被拒的 redeem 的行留着给卡片标「没记上」，打 `rejected` 标记，合计不算它
    static func rollBackRejectedRedeem(_ db: Database, opId: UUID) throws {
        let op = opId.uuidString
        try db.execute(sql: """
            UPDATE redeem SET voided_at = NULL
            WHERE id IN (SELECT reverses_id FROM redeem WHERE op_id = ?1 AND rev IS NULL AND reverses_id IS NOT NULL)
              AND NOT EXISTS (SELECT 1 FROM redeem x WHERE x.reverses_id = redeem.id AND x.rev IS NOT NULL)
            """, arguments: [op])
        try db.execute(sql: "DELETE FROM redeem WHERE op_id = ? AND rev IS NULL AND reverses_id IS NOT NULL", arguments: [op])
        try db.execute(sql: """
            UPDATE redeem SET flags = json_set(COALESCE(flags, '{}'), '$.rejected', json('true')) WHERE op_id = ? AND rev IS NULL
            """, arguments: [op])
    }

    /// 流水流拉到底：已确认的 void 还剩着的本机临时冲销行，就是服务器没为它派生冲销（另一台手机先撤了，本机 void 照样
    /// applied），删掉，否则多算一次（同流水，PR #36 必须修 4）
    static func dropSettledRedeemReversals(_ db: Database, store: UUID) throws {
        try db.execute(sql: """
            DELETE FROM redeem WHERE rev IS NULL AND reverses_id IS NOT NULL
              AND op_id IN (SELECT id FROM outbox WHERE store_id = ? AND status = 'applied')
            """, arguments: [store.uuidString])
    }
}
