import Foundation
import GRDB

// S22a 同步引擎一：正常同步、首次同步、本地原子提交（§4.1 第 6 条、§4.2）。
//
// - 推：outbox 里当前会话的 pending op 按 seq 取，≤200 个且按 `op_json` 字节累加不超过 `maxBatchBytes`（§14 S04-13），
//   单个 op 总放得下；字节原样拼进请求体，重发字节不变。
// - 拉：catalog、ledger（流水、批次头、保质期批次、换购）两条流各自分页（`has_more` 为真就继续）。首次同步 catalog 拉到底就记 `catalogDone`，
//   界面据此进首页开卖，ledger 在后台继续。
// - 原子提交：一次响应 = 记每个 op 的结果 + 改写 remap + 写变更 + 推进游标 + epoch，**同一个事务**；
//   压缩在提交之后做（PR #9 Fable 约束）。本类型的方法都是同步阻塞的，调用方不许在主线程调。

/// 服务器的同步响应（`SyncResponse`，只解码手机要用的字段）
public struct SyncResponse: Decodable, Sendable {
    public struct Result: Decodable, Sendable {
        public let id: UUID
        public let status: String
        public let code: String?
        public let remap: [String: String]?
        public let replayed: Bool?
        /// 只有改进价（`reprice`）被拒 `invalid` 时带：为什么不能改（契约 `OpResult.reason`，§4.3）
        public let reason: String?
        /// `rejected: stale` 时带回的最新状态（库存类 `{stock_qty, stock_ver}`，§14 S06-2）
        public let current: Current?
    }
    public struct Current: Decodable, Sendable, Equatable {
        public let stockQty: Int64?
        public let stockVer: Int64?
    }
    public struct Store: Decodable, Sendable {
        public let name: String
        public let lowStockDefault: Int64?
    }
    public struct Private: Decodable, Sendable {
        public let stockQty: Int64
        public let stockValueFen: Int64
        public let lastCostFen: Int64?
        public let costKnown: Bool
        public let stockVer: Int64
        public let lowAt: Int64?
        public let expiryWarnDays: Int64
        public let shelfLifeMonths: Int64?
    }
    public struct Product: Decodable, Sendable {
        public let id: UUID
        public let name: String
        public let baseUnit: String
        public let priceFen: Int64
        public let needsReview: Bool
        public let trackExpiry: Bool
        public let imageVer: Int64
        public let archived: Bool
        public let `private`: Private?
    }
    public struct Barcode: Decodable, Sendable {
        public let barcode: String
        public let productId: UUID
        public let packQty: Int64
        public let unitName: String
        public let packPriceFen: Int64?
    }
    public struct Removed: Decodable, Sendable {
        public let kind: String
        public let rowId: String
    }
    public struct Flags: Decodable, Sendable {
        public let lateBeforeCount: Bool?
        public let lateFromRevoked: Bool?
        public let clockAdjusted: Bool?
        public let recovered: Bool?
        /// 改进价的新行（H11）：改的是哪一行、最初那一行、原单价、最初那次的时间
        public let reprice: Reprice?
        /// 改进价的补记行（`cost_fix`，不挂卖出）
        public let repriceFix: Bool?
        public struct Reprice: Decodable, Sendable {
            public let of: UUID
            public let origin: UUID
            public let oldUnitCostFen: Int64
            public let firstOccurredAt: String
        }
    }
    public struct Entry: Decodable, Sendable {
        public let id: UUID
        public let seq: Int64
        public let opId: UUID?
        public let batchId: UUID?
        public let type: String
        public let reversesEntryId: UUID?
        public let productId: UUID
        public let barcode: String?
        public let nameSnapshot: String
        public let unitName: String?
        public let packQty: Int64?
        public let packCount: Int64?
        public let qtyDelta: Int64
        public let listAmountFen: Int64
        public let amountFen: Int64
        public let unitCostFen: Int64?
        public let cogsFen: Int64?
        public let valueDeltaFen: Int64?
        public let costMissing: Bool?
        public let expiryDate: String?
        public let deviceId: UUID
        public let deviceLabel: String?
        public let occurredAt: String
        public let voidedAt: String?
        public let flags: Flags?
    }
    public struct Batch: Decodable, Sendable {
        public let id: UUID
        public let deviceId: UUID
        public let listTotalFen: Int64
        public let paidTotalFen: Int64
        public let occurredAt: String
    }
    public struct Lot: Decodable, Sendable {
        public let id: UUID
        public let productId: UUID
        public let expiryDate: String?
        public let qtyIn: Int64
        public let qtyLeft: Int64
        public let snoozedUntil: String?
        public let closedAt: String?
        public let handleVer: Int64
    }
    /// 换购（H10，契约 `Redeem`）：两种角色同形，没有成本字段。原行 `amountFen > 0`、`reversesId` 为空；冲销行相反
    public struct Redeem: Decodable, Sendable {
        public let id: UUID
        public let opId: UUID?
        public let reversesId: UUID?
        public let amountFen: Int64
        public let deviceId: UUID
        public let deviceLabel: String?
        public let occurredAt: String
        public let voidedAt: String?
        public let flags: Flags?
        public let rev: Int64
    }
    public struct Changes: Decodable, Sendable {
        public let products: [Product]
        public let barcodes: [Barcode]
        public let removed: [Removed]
        public let entries: [Entry]
        public let batches: [Batch]
        public let lots: [Lot]
        /// 换购（H10）。H10 之前的服务器没有这个键，没有就当空
        public let redeems: [Redeem]

        enum CodingKeys: String, CodingKey { case products, barcodes, removed, entries, batches, lots, redeems }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            products = try c.decode([Product].self, forKey: .products)
            barcodes = try c.decode([Barcode].self, forKey: .barcodes)
            removed = try c.decode([Removed].self, forKey: .removed)
            entries = try c.decode([Entry].self, forKey: .entries)
            batches = try c.decode([Batch].self, forKey: .batches)
            lots = try c.decode([Lot].self, forKey: .lots)
            redeems = try c.decodeIfPresent([Redeem].self, forKey: .redeems) ?? []
        }
    }
    public struct Cursors: Codable, Sendable, Equatable {
        public var catalog: Int64
        public var ledger: Int64
        public init(catalog: Int64, ledger: Int64) { self.catalog = catalog; self.ledger = ledger }
    }
    public struct HasMore: Decodable, Sendable { public let catalog: Bool; public let ledger: Bool }
    public struct Device: Decodable, Sendable {
        public let role: String
        public let label: String
        public let revoked: Bool
        public let discardOutbox: Bool?
    }

    public let results: [Result]
    public let deletePendingUntil: String?
    public let changes: Changes
    public let cursors: Cursors
    public let hasMore: HasMore
    public let totalProducts: Int64
    public let serverTime: String
    public let epoch: UUID
    public let device: Device
    public let store: Store?

    public static func decode(_ data: Data) throws -> SyncResponse {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(SyncResponse.self, from: data)
    }
}

/// 一次要推上去的 op（outbox 原样字节）
public struct PushBatch: Sendable {
    public let storeId: UUID
    public let items: [OutboxItem]
    public var ids: [UUID] { items.map(\.id) }
}

/// 同步状态指示（首页右上角、设置页、25a 提醒条）
public struct SyncStatus: Equatable, Sendable {
    public let pendingCount: Int
    /// 当前会话最早一条待传 op 的 `occurred_at`
    public let oldestPendingAt: Date?
    public let lastSyncAt: Date?
    public let catalogDone: Bool
    public let deletePendingUntil: String?
    /// 上次同步响应里的服务器时间（和 `lastSyncAt` 同一刻，本机时钟）
    public var serverTimeAtSync: Date? = nil
    /// 超过一天的待传笔数（25a「N 笔待传，其中 M 笔超过一天」）。和 `totalPendingCount` 同口径：含恢复队列
    public var overdueCount: Int = 0
    /// 待传总数：当前会话 + 恢复队列（顶栏、面板、首页、退出登录提示都用这一个数，见 `PendingOverview`）
    public var totalPendingCount: Int = 0

    /// 「超过一天没传」（§4.2：outbox 里有超过 24 小时的 → 首页提醒条 25a）
    public func overdue(now: Date) -> Bool {
        guard let o = oldestPendingAt else { return false }
        // 用日历加一天比较（ShopCore 不出现浮点，NoFloatTests）
        guard let limit = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: o) else { return false }
        return now > limit
    }
}

/// `/v1/sync` 回了 200 / 409 以外的状态码（服务器忙、登录过期……）。「待传的账」面板据此说为什么没传上去
public struct SyncHTTPError: Error, Equatable, Sendable, CustomStringConvertible {
    public let status: Int
    public init(status: Int) { self.status = status }
    public var description: String { "同步失败：HTTP \(status)" }
}

public enum SyncError: Error, Equatable, Sendable {
    /// 409 `epoch_mismatch`：引擎已握手两次仍不一致（正常情况下握手后接着同步，不抛）
    case epochMismatch(UUID)
    /// 设备已被踢：结果已记、会话已退役（25b / 25f）；`discardOutbox` = 演示店重置，outbox 已丢
    case revoked(discardOutbox: Bool)
}

/// 只能联网的 op（补全、盘点，§5.6 第 1 条）交上去的结果
public enum OnlineOutcome: Equatable, Sendable {
    case applied
    /// 账面数变了（`rejected: stale`），带回服务器现在的库存和版本，让人重新确认（§5.6 第 2 条）
    case stale(stockQty: Int64, stockVer: Int64)
    /// 别的拒绝（`invalid`、`forbidden`……）；`reason` 只有改进价被拒 `invalid` 时有
    case rejected(code: String?, reason: String? = nil)
    /// 审核号的写入暂存，等家用确认（§4.5）
    case held
}

/// 只能联网的 op 交不上去的原因（都没有改服务器上的账；同一个 op 原样重交是幂等的）
public enum OnlineSubmitError: Error, Equatable, Sendable {
    /// 本机还有没传上去的账（先传完才能交，否则账面版本对不上）
    case outboxNotDrained(Int)
    /// 账号注销期间不能记账（§14 S04-2）
    case deletePending
    /// 刚跟服务器重新对过一次（epoch 换了），本机的账面数可能变了，要重新看一眼再交
    case resynced
    /// 响应里没有这个 op 的结果
    case noResult
}

/// 首次同步进度（「194 / 312 样」）
public struct SyncProgress: Equatable, Sendable {
    public let products: Int
    public let totalProducts: Int
    public let catalogDone: Bool
}

extension LocalDB {
    /// 请求体上限 1 MiB；留 64 KiB 给外壳
    public static let maxBatchBytes = 1_048_576 - 65_536
    public static let maxBatchOps = 200

    /// 取下一批要推的 op：当前会话、pending、按 seq；≤200 个，字节累加到快 1 MiB 就截断，第一条总放得下（§14 S04-13）
    public func nextPushBatch(maxOps: Int = LocalDB.maxBatchOps, maxBytes: Int = LocalDB.maxBatchBytes) throws -> PushBatch? {
        try writer.read { db in
            guard let s = try Self.currentSession(db) else { return nil }
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM outbox WHERE status = 'pending' AND device_id = ? AND store_id = ? ORDER BY seq LIMIT ?
                """, arguments: [s.deviceId.uuidString, s.storeId.uuidString, maxOps]).map(Self.outboxFrom)
            var out: [OutboxItem] = []
            var bytes = 0
            for o in rows {
                if !out.isEmpty && bytes + o.opJSON.count + 1 > maxBytes { break }
                bytes += o.opJSON.count + 1
                out.append(o)
            }
            return out.isEmpty ? nil : PushBatch(storeId: s.storeId, items: out)
        }
    }

    /// 请求体：外壳 + outbox 里的原样字节（重发字节不变）
    public func syncRequestBody(_ batch: PushBatch?, appBuild: Int, pull: Bool = true) throws -> Data {
        try syncRequestBody(opsJSON: (batch?.items ?? []).map(\.opJSON), appBuild: appBuild, pull: pull)
    }

    /// 请求体：外壳 + 给定的 op 字节（只能联网的 op 不进 outbox，单独发，`SyncEngine.submitOnline`）
    func syncRequestBody(opsJSON: [Data], appBuild: Int, pull: Bool = true) throws -> Data {
        let (cur, epoch) = try writer.read { db -> (SyncResponse.Cursors, String?) in
            let c = Int64(try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [MetaKey.catalogCursor.rawValue]) ?? "0") ?? 0
            let l = Int64(try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [MetaKey.ledgerCursor.rawValue]) ?? "0") ?? 0
            let e = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [MetaKey.serverEpoch.rawValue])
            return (SyncResponse.Cursors(catalog: c, ledger: l), e)
        }
        guard let epoch, UUID(uuidString: epoch) != nil else { throw invalid("还没有 epoch（登录响应里带）") }
        var body = Data("{\"epoch\":\"\(epoch)\",\"cursors\":{\"catalog\":\(cur.catalog),\"ledger\":\(cur.ledger)},\"app_build\":\(appBuild),\"pull\":\(pull),\"ops\":[".utf8)
        for (i, o) in opsJSON.enumerated() {
            if i > 0 { body.append(0x2C) }
            body.append(o)
        }
        body.append(contentsOf: Array("]}".utf8))
        return body
    }

    /// 把服务器时间换成本地统一格式（固定 +08:00、毫秒，按字符串比较就是按时间比较）
    static func normalizeTimestamp(_ s: String) throws -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return Op.formatTimestamp(d) }
        f.formatOptions = [.withInternetDateTime]
        guard let d = f.date(from: s) else { throw invalid("服务器时间格式不认识：\(s)") }
        return Op.formatTimestamp(d)
    }

    /// 处理一次同步响应（§4.1 第 6 条）：记结果 + 改写 remap + 写变更 + 推进游标 + epoch + 上次同步时间，**一个事务**。
    /// `sent` 是这次请求推上去的那批（结果带发送那批 op 的会话的店，op id 只在店内唯一）。压缩在提交之后。
    public func applySyncResponse(_ r: SyncResponse, sent: PushBatch?, at now: Date = Date()) throws {
        let ts = Op.formatTimestamp(now)
        try writer.write { db in
            let s = try Self.requireSession(db)
            let store = sent?.storeId ?? s.storeId
            // 1. 结果。注销期间 results 为空，op 原样留着（§14 S04-2）
            let enc = JSONEncoder()
            for res in r.results {
                guard let st = OutboxItem.Status(rawValue: res.status), st != .pending else { continue }
                let raw = try? enc.encode(["status": res.status, "code": res.code ?? ""])
                try db.execute(sql: """
                    UPDATE outbox SET status = ?, reject_code = ?, result_json = ?, confirmed_at = ?
                    WHERE store_id = ? AND id = ? AND status = 'pending'
                    """, arguments: [st.rawValue, res.code, raw, ts, store.uuidString, res.id.uuidString])
                // 被拒：本机临时流水行（seq 为空）不再当成正常的账（PR #36 Fable 可选 2）。被拒的 void 把原行的撤销标记和
                // 临时冲销行一并退掉（服务器上这笔没撤）；别的被拒 op 的行留着给卡片标「没记上」，打 rejected 标记，
                // 合计不算它，outbox 14 天清理后也认得出
                if st == .rejected, db.changesCount > 0 {
                    try db.execute(sql: """
                        UPDATE entry SET voided_at = NULL, voided_by_device = NULL
                        WHERE id IN (SELECT reverses_entry_id FROM entry WHERE op_id = ?1 AND seq IS NULL AND reverses_entry_id IS NOT NULL)
                          AND NOT EXISTS (SELECT 1 FROM entry r WHERE r.reverses_entry_id = entry.id AND r.seq IS NOT NULL)
                        """, arguments: [res.id.uuidString])
                    try db.execute(sql: "DELETE FROM entry WHERE op_id = ? AND seq IS NULL AND reverses_entry_id IS NOT NULL",
                                   arguments: [res.id.uuidString])
                    try db.execute(sql: """
                        UPDATE entry SET flags = json_set(COALESCE(flags, '{}'), '$.rejected', json('true'))
                        WHERE op_id = ? AND seq IS NULL
                        """, arguments: [res.id.uuidString])
                    // 换购同理（H10）：被拒的 void 退掉撤销标记和临时冲销行；被拒的 redeem 打 rejected 标记
                    try Self.rollBackRejectedRedeem(db, opId: res.id)
                }
                // 确认了、但商品流还没拉到底：增减先留着，等这些商品的新基线（见第 3 步之后）
                if st == .applied, db.changesCount > 0, r.hasMore.catalog {
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO effect_hold (store_id, op_id, product_id)
                        SELECT store_id, op_id, product_id FROM outbox_effect WHERE store_id = ? AND op_id = ?
                        """, arguments: [store.uuidString, res.id.uuidString])
                }
            }
            // 2. remap：投影里对旧商品 id 的引用改成赢家；outbox 的字节和增减不可改（服务器按 product_aliases 认旧 id），
            //    本机记进 product_remap，显示库存时把旧 id 上的待传增减并到赢家
            for res in r.results {
                for (o, n) in res.remap ?? [:] {
                    guard let ou = UUID(uuidString: o), let nu = UUID(uuidString: n) else { continue }
                    let old = ou.uuidString, new = nu.uuidString
                    // 记下别名（连锁的旧别名一并指到新赢家），待传 op 的增减按它并到赢家（product_remap）
                    try db.execute(sql: "UPDATE product_remap SET new_id = ? WHERE store_id = ? AND new_id = ?",
                                   arguments: [new, store.uuidString, old])
                    try db.execute(sql: """
                        INSERT INTO product_remap (store_id, old_id, new_id) VALUES (?, ?, ?)
                        ON CONFLICT(store_id, old_id) DO UPDATE SET new_id = excluded.new_id
                        """, arguments: [store.uuidString, old, new])
                    // 赢家可能还没拉到本机（本响应的 changes 在后面才写，或商品流还没拉到它）：先把旧商品行改名成赢家，
                    // 再改各处引用；外键检查推迟到提交时（否则改条码时赢家行还不存在就违反外键）
                    try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
                    let winner = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM product WHERE id = ?)", arguments: [new]) ?? false
                    if !winner {
                        try db.execute(sql: "UPDATE OR IGNORE product SET id = ? WHERE id = ?", arguments: [new, old])
                        if s.holdsPrivateData {
                            try db.execute(sql: "UPDATE OR IGNORE product_private SET product_id = ? WHERE product_id = ?", arguments: [new, old])
                        }
                    }
                    try db.execute(sql: "UPDATE OR REPLACE barcode SET product_id = ? WHERE product_id = ?", arguments: [new, old])
                    try db.execute(sql: "UPDATE barcode_pending SET product_id = ? WHERE product_id = ?", arguments: [new, old])
                    try db.execute(sql: "UPDATE entry SET product_id = ? WHERE product_id = ?", arguments: [new, old])
                    if s.holdsPrivateData {
                        try db.execute(sql: "UPDATE lot SET product_id = ? WHERE product_id = ?", arguments: [new, old])
                    }
                    try db.execute(sql: "DELETE FROM product WHERE id = ?", arguments: [old])
                }
            }
            // 3. 变更
            try Self.applyChanges(db, r.changes, session: s)
            // 放掉已确认增减：商品流拉到底就全放；否则只放本页带了新基线的商品（含经 remap 并到赢家的旧 id）
            if !r.hasMore.catalog {
                try db.execute(sql: "DELETE FROM effect_hold WHERE store_id = ?", arguments: [store.uuidString])
            } else {
                for p in r.changes.products where p.private != nil {
                    try db.execute(sql: """
                        DELETE FROM effect_hold WHERE store_id = ?1 AND (product_id = ?2
                          OR product_id IN (SELECT old_id FROM product_remap WHERE store_id = ?1 AND new_id = ?2))
                        """, arguments: [store.uuidString, p.id.uuidString])
                }
            }
            // 已确认的 void 的本机临时冲销行：流水流拉到底时服务器的冲销行该到的都到了（到了的已按 op_id 换掉），还剩的就是
            // 服务器没为它派生冲销（另一台手机先撤了，本机 void 照样 applied），删掉，否则多算一次（PR #36 评审必须修 4）
            if !r.hasMore.ledger {
                try db.execute(sql: """
                    DELETE FROM entry WHERE seq IS NULL AND reverses_entry_id IS NOT NULL
                      AND op_id IN (SELECT id FROM outbox WHERE store_id = ? AND status = 'applied')
                    """, arguments: [store.uuidString])
                try Self.dropSettledRedeemReversals(db, store: store)
            }
            try faultHook?(.midSyncCommit)
            // 4. 游标、epoch、状态
            func put(_ k: MetaKey, _ v: String?) throws {
                if let v {
                    try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                                   arguments: [k.rawValue, v])
                } else {
                    try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [k.rawValue])
                }
            }
            try put(.catalogCursor, String(r.cursors.catalog))
            try put(.ledgerCursor, String(r.cursors.ledger))
            try put(.serverEpoch, r.epoch.uuidString)
            try put(.lastSyncAt, ts)
            try put(.serverTimeAtSync, try Self.normalizeTimestamp(r.serverTime))
            try put(.deletePendingUntil, r.deletePendingUntil)
            // 收银员的响应里没有这个键（也用不着）；家用每次都带，跟着服务器变
            if let v = r.store?.lowStockDefault, s.holdsPrivateData { try put(.lowStockDefault, String(v)) }
            if !r.hasMore.catalog { try put(.catalogDone, "1") }
            try Self.deleteConfirmedForeignOps(db, current: s)
        }
        try faultHook?(.afterResultsBeforeCompact)
        try compactIfPossible()
    }

    static func applyChanges(_ db: Database, _ c: SyncResponse.Changes, session s: LocalSession) throws {
        for p in c.products {
            try db.execute(sql: """
                INSERT INTO product (id, name, base_unit, price_fen, needs_review, track_expiry, image_ver, archived)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, base_unit = excluded.base_unit, price_fen = excluded.price_fen,
                  needs_review = excluded.needs_review, track_expiry = excluded.track_expiry, image_ver = excluded.image_ver,
                  archived = excluded.archived
                """, arguments: [p.id.uuidString, p.name, p.baseUnit, p.priceFen, p.needsReview, p.trackExpiry, p.imageVer, p.archived])
            if let v = p.private, s.holdsPrivateData {
                try db.execute(sql: """
                    INSERT INTO product_private (product_id, stock_qty, stock_value_fen, last_cost_fen, cost_known, stock_ver,
                      low_at, expiry_warn_days, shelf_life_months) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(product_id) DO UPDATE SET stock_qty = excluded.stock_qty, stock_value_fen = excluded.stock_value_fen,
                      last_cost_fen = excluded.last_cost_fen, cost_known = excluded.cost_known, stock_ver = excluded.stock_ver,
                      low_at = excluded.low_at, expiry_warn_days = excluded.expiry_warn_days, shelf_life_months = excluded.shelf_life_months
                    """, arguments: [p.id.uuidString, v.stockQty, v.stockValueFen, v.lastCostFen, v.costKnown, v.stockVer,
                                     v.lowAt, v.expiryWarnDays, v.shelfLifeMonths])
            }
        }
        // 条码：商品已在本机就直接挂；还没到（商品流按 rev 分页，条码可能先到，PR #36 评审必须修 1）先放 barcode_pending，
        // 本函数末尾把商品已到的挂上。同一个码改指别的商品时，旧的那份一并去掉
        for b in c.barcodes {
            let args: StatementArguments = [b.barcode, b.productId.uuidString, b.packQty, b.unitName, b.packQty > 1 ? b.packPriceFen : nil]
            let have = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM product WHERE id = ?)", arguments: [b.productId.uuidString]) ?? false
            let (into, other) = have ? ("barcode", "barcode_pending") : ("barcode_pending", "barcode")
            try db.execute(sql: "DELETE FROM \(other) WHERE barcode = ?", arguments: [b.barcode])
            try db.execute(sql: """
                INSERT INTO \(into) (barcode, product_id, pack_qty, unit_name, pack_price_fen) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(barcode) DO UPDATE SET product_id = excluded.product_id, pack_qty = excluded.pack_qty,
                  unit_name = excluded.unit_name, pack_price_fen = excluded.pack_price_fen
                """, arguments: args)
        }
        for x in c.removed {
            switch x.kind {
            case "barcode":
                try db.execute(sql: "DELETE FROM barcode WHERE barcode = ?", arguments: [x.rowId])
                try db.execute(sql: "DELETE FROM barcode_pending WHERE barcode = ?", arguments: [x.rowId])
            case "product_alias": try db.execute(sql: "DELETE FROM product WHERE id = ?", arguments: [x.rowId.uppercased()])
            case "entry": try db.execute(sql: "DELETE FROM entry WHERE id = ?", arguments: [x.rowId.uppercased()])
            case "batch": try db.execute(sql: "DELETE FROM sale_batch WHERE id = ?", arguments: [x.rowId.uppercased()])
            case "lot": try db.execute(sql: "DELETE FROM lot WHERE id = ?", arguments: [x.rowId.uppercased()])
            default: continue
            }
        }
        // 先到的条码：商品已经到了的（本页或更早）挂进 barcode
        try db.execute(sql: """
            INSERT INTO barcode (barcode, product_id, pack_qty, unit_name, pack_price_fen)
            SELECT barcode, product_id, pack_qty, unit_name, pack_price_fen FROM barcode_pending
            WHERE product_id IN (SELECT id FROM product) AND true
            ON CONFLICT(barcode) DO UPDATE SET product_id = excluded.product_id, pack_qty = excluded.pack_qty,
              unit_name = excluded.unit_name, pack_price_fen = excluded.pack_price_fen
            """)
        try db.execute(sql: "DELETE FROM barcode_pending WHERE product_id IN (SELECT id FROM product)")
        // 批次头先于流水：冲突更新，不级联删已有明细；本机记的保留 op_id
        for b in c.batches {
            try db.execute(sql: """
                INSERT INTO sale_batch (id, device_id, list_total_fen, paid_total_fen, occurred_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET device_id = excluded.device_id, list_total_fen = excluded.list_total_fen,
                  paid_total_fen = excluded.paid_total_fen, occurred_at = excluded.occurred_at
                """, arguments: [b.id.uuidString, b.deviceId.uuidString, b.listTotalFen, b.paidTotalFen,
                                 try normalizeTimestamp(b.occurredAt)])
        }
        // 本机的临时冲销行（seq 为空）按 op_id 换成服务器的行（PR #34 已知偏差 1、§14 S09-2）
        let ops = Set(c.entries.compactMap(\.opId))
        for op in ops {
            try db.execute(sql: "DELETE FROM entry WHERE op_id = ? AND seq IS NULL AND reverses_entry_id IS NOT NULL",
                           arguments: [op.uuidString])
        }
        var labels: [UUID: String] = [:]
        for e in c.entries {
            if !s.holdsPrivateData && e.type != "sale" { continue }
            // 撤销指向的原行、或批次头不在本地（拉取窗口外，§14 S04-6）：不报错，批次挂空
            var batch = e.batchId?.uuidString
            if let b = batch, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sale_batch WHERE id = ?)", arguments: [b]) != true {
                batch = nil
            }
            var flags: String? = nil
            if e.flags?.lateBeforeCount == true { flags = #"{"late_before_count":true}"# }
            else if e.flags?.lateFromRevoked == true { flags = #"{"late_from_revoked":true}"# }
            // 改进价的标记（H11）：家用机才收得到。被踢设备暂存的改价经家用确认入账后，新行同时带 `late_from_revoked`，两个都留
            if let rp = e.flags?.reprice {
                var obj: [String: Any] = ["reprice": ["of": rp.of.uuidString, "origin": rp.origin.uuidString, "old_unit_cost_fen": rp.oldUnitCostFen,
                                                      "first_occurred_at": try normalizeTimestamp(rp.firstOccurredAt)]]
                if e.flags?.lateBeforeCount == true { obj["late_before_count"] = true }
                if e.flags?.lateFromRevoked == true { obj["late_from_revoked"] = true }
                flags = String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
            } else if e.flags?.repriceFix == true {
                flags = e.flags?.lateFromRevoked == true ? #"{"late_from_revoked":true,"reprice_fix":true}"# : #"{"reprice_fix":true}"#
            }
            let priv = s.holdsPrivateData
            try db.execute(sql: """
                INSERT INTO entry (id, seq, op_id, batch_id, type, reverses_entry_id, product_id, barcode, name_snapshot, unit_name,
                  pack_qty, pack_count, qty_delta, list_amount_fen, amount_fen, unit_cost_fen, cogs_fen, value_delta_fen,
                  cost_missing, expiry_date, device_id, occurred_at, voided_at, flags)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET seq = excluded.seq, op_id = excluded.op_id, batch_id = excluded.batch_id,
                  type = excluded.type, reverses_entry_id = excluded.reverses_entry_id, product_id = excluded.product_id,
                  barcode = excluded.barcode, name_snapshot = excluded.name_snapshot, unit_name = excluded.unit_name,
                  pack_qty = excluded.pack_qty, pack_count = excluded.pack_count, qty_delta = excluded.qty_delta,
                  list_amount_fen = excluded.list_amount_fen, amount_fen = excluded.amount_fen,
                  unit_cost_fen = excluded.unit_cost_fen, cogs_fen = excluded.cogs_fen, value_delta_fen = excluded.value_delta_fen,
                  cost_missing = excluded.cost_missing, expiry_date = excluded.expiry_date, device_id = excluded.device_id,
                  occurred_at = excluded.occurred_at, flags = excluded.flags,
                  -- 合并不覆盖（PR #36 评审必须修 3）：本机在途的撤销（临时冲销行的 void op 还待传）优先，直到它确认
                  voided_at = CASE WHEN excluded.voided_at IS NULL AND entry.voided_at IS NOT NULL AND EXISTS (
                      SELECT 1 FROM entry r JOIN outbox o ON o.id = r.op_id
                      WHERE r.reverses_entry_id = entry.id AND r.seq IS NULL AND o.status = 'pending')
                    THEN entry.voided_at ELSE excluded.voided_at END
                """, arguments: [e.id.uuidString, e.seq, e.opId?.uuidString, batch, e.type, e.reversesEntryId?.uuidString,
                                 e.productId.uuidString, e.barcode, e.nameSnapshot, e.unitName, e.packQty, e.packCount,
                                 e.qtyDelta, e.listAmountFen, e.amountFen, priv ? e.unitCostFen : nil, priv ? e.cogsFen : nil,
                                 priv ? e.valueDeltaFen : nil, priv ? (e.costMissing ?? false) : false, e.expiryDate,
                                 e.deviceId.uuidString, try normalizeTimestamp(e.occurredAt),
                                 try e.voidedAt.map(normalizeTimestamp), flags])
            if let l = e.deviceLabel, e.deviceId != s.deviceId { labels[e.deviceId] = l }
        }
        // 换购（H10）：和流水同一条 ledger 流、同一个游标
        try applyPulledRedeems(db, c.redeems, session: s, labels: &labels)
        for (id, label) in labels {
            try db.execute(sql: "INSERT INTO device_label (device_id, label) VALUES (?, ?) ON CONFLICT(device_id) DO UPDATE SET label = excluded.label",
                           arguments: [id.uuidString, label])
        }
        if s.holdsPrivateData {
            for l in c.lots {
                if l.closedAt != nil {
                    try db.execute(sql: "DELETE FROM lot WHERE id = ?", arguments: [l.id.uuidString]); continue
                }
                try db.execute(sql: """
                    INSERT INTO lot (id, product_id, expiry_date, qty_in, qty_left, snoozed_until, handle_ver) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET product_id = excluded.product_id, expiry_date = excluded.expiry_date,
                      qty_in = excluded.qty_in, qty_left = excluded.qty_left, snoozed_until = excluded.snoozed_until,
                      handle_ver = excluded.handle_ver
                    """, arguments: [l.id.uuidString, l.productId.uuidString, l.expiryDate, l.qtyIn, l.qtyLeft, l.snoozedUntil, l.handleVer])
            }
        }
    }

    /// 设备已被踢（§4.5）：这批 op 的结果照记（卖出已入账、别的 held）；会话退役、清投影，没传的留在 outbox 成为恢复队列，
    /// 之后用同一个旧令牌补传。演示店重置（`discard_outbox`）：丢弃这家店的 outbox 和恢复队列，不重放（§4.5）。
    func handleRevoked(_ r: SyncResponse, sent: PushBatch?) throws {
        guard let s = try currentSession() else { return }
        if r.device.discardOutbox == true {
            try endSession(reason: .demoReset, revoked: true)
            try discardOutbox(storeId: s.storeId)
            return
        }
        if let sent, r.deletePendingUntil == nil {
            let results = r.results.compactMap { x -> OpResult? in
                guard let st = OutboxItem.Status(rawValue: x.status) else { return nil }
                return try? OpResult(id: x.id, status: st, code: x.code)
            }
            try recordResults(results, storeId: sent.storeId)
            try addRecoveryRejected(results.filter { $0.status == .rejected }.count)
        }
        try endSession(reason: .kicked(s.role), revoked: true)
    }

    /// 本机有几样商品（首次同步进度「194 / 312 样」的分子；强杀重开后接着数）
    public func productCount() throws -> Int {
        try writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM product") ?? 0 }
    }

    /// 同步状态：待传笔数、最早一条待传的时间、上次同步时间（首页 / 设置 / 25a 的数来自这里，§14 S15-1）
    public func syncStatus(now: Date = Date()) throws -> SyncStatus {
        try writer.read { db in
            let s = try Self.currentSession(db)
            let n = try s.map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox WHERE status = 'pending' AND device_id = ? AND store_id = ?",
                                                 arguments: [$0.deviceId.uuidString, $0.storeId.uuidString]) ?? 0 } ?? 0
            let oldest = try s.flatMap { try String.fetchOne(db, sql: "SELECT MIN(occurred_at) FROM outbox WHERE status = 'pending' AND device_id = ? AND store_id = ?",
                                                             arguments: [$0.deviceId.uuidString, $0.storeId.uuidString]) }
            func m(_ k: MetaKey) throws -> String? { try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [k.rawValue]) }
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let tally = try Self.pendingTally(db, now: now)
            return SyncStatus(pendingCount: n, oldestPendingAt: oldest.flatMap(iso.date(from:)),
                              lastSyncAt: try m(.lastSyncAt).flatMap(iso.date(from:)), catalogDone: try m(.catalogDone) != nil,
                              deletePendingUntil: try m(.deletePendingUntil),
                              serverTimeAtSync: try m(.serverTimeAtSync).flatMap(iso.date(from:)), overdueCount: tally.overdue,
                              totalPendingCount: tally.total)
        }
    }
}

/// 同步引擎：推 outbox、拉两条流、每个响应一个事务提交。传输由调用方注入（App 里是 `APIClient`，测试里是假服务器）。
/// 全部方法同步阻塞，调用方在后台线程 / 后台任务里调（`beginSession` / `recordResults` / 压缩不许在主线程）。
public final class SyncEngine: @unchecked Sendable {
    /// 发一次 `/v1/sync`：请求体 → (HTTP 状态, 响应体)
    public typealias Transport = @Sendable (Data) throws -> (Int, Data)
    public let db: LocalDB
    let transport: Transport
    let appBuild: Int
    /// 一批最多几个 op（默认 200，§4.2）。建好后、开始同步前设
    public var maxBatchOps = LocalDB.maxBatchOps
    /// 上一趟 `sync()` 握手换了几次 epoch（调用方据此当趟补传旧会话保留的 op）
    public private(set) var handshakes = 0

    public init(db: LocalDB, appBuild: Int, transport: @escaping Transport) {
        self.db = db; self.appBuild = appBuild; self.transport = transport
    }

    /// 同步一轮：先把 outbox 推完（注销期间不推），再把两条流拉到底。每页一个事务。
    /// `progress` 每页回调一次；`catalogDone` 为真时界面就能进首页开卖，ledger 继续。最多 `maxRounds` 次请求。
    ///
    /// S22b：每趟先补做没做成的压缩（`compactionBusy` 就下次同步再试）；409 `epoch_mismatch` → 握手（`resetForEpoch`：
    /// 重建投影、重传保留的 op）后接着同步，一趟最多握手 2 次；设备被踢 → 记下这批 op 的结果、会话退役（未传的进恢复队列），
    /// 抛 `SyncError.revoked`；演示店重置（`discard_outbox`）→ 丢弃这家店的 outbox 和恢复队列，不重放。
    @discardableResult
    public func sync(maxRounds: Int = 200, progress: (@Sendable (SyncProgress) -> Void)? = nil) throws -> SyncStatus {
        do { try db.compactIfNeeded() } catch LocalDBError.compactionBusy {
            // 被读事务挡住：标记保留，下次同步再试（§3.4）
        }
        var products = 0
        var lastCursors: SyncResponse.Cursors? = nil
        handshakes = 0
        for _ in 0..<maxRounds {
            let status = try db.syncStatus()
            let batch = status.deletePendingUntil == nil ? try db.nextPushBatch(maxOps: maxBatchOps) : nil
            let body = try db.syncRequestBody(batch, appBuild: appBuild)
            let (code, data) = try transport(body)
            if code == 409, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let e = (obj["epoch"] as? String).flatMap(UUID.init(uuidString:)) {
                guard handshakes < 2 else { throw SyncError.epochMismatch(e) }
                handshakes += 1
                try db.resetForEpoch(e)
                lastCursors = nil
                continue
            }
            guard code == 200 else { throw SyncHTTPError(status: code) }
            let r = try SyncResponse.decode(data)
            if r.device.revoked {
                try db.handleRevoked(r, sent: batch)
                throw SyncError.revoked(discardOutbox: r.device.discardOutbox ?? false)
            }
            try db.applySyncResponse(r, sent: r.deletePendingUntil == nil ? batch : nil)
            // 分子取本机商品数：强杀重开后接着数，不从 0 起
            products = (try? db.productCount()) ?? products + r.changes.products.count
            progress?(SyncProgress(products: products, totalProducts: Int(r.totalProducts), catalogDone: !r.hasMore.catalog))
            let next = r.deletePendingUntil == nil ? try db.nextPushBatch(maxOps: maxBatchOps) : nil; let morePush = next != nil
            if !r.hasMore.catalog && !r.hasMore.ledger && !morePush { return try db.syncStatus() }
            // 没有进展（推上去的一个都没出队、游标没动）就结束本趟，等下一次触发（PR #36 评审可选 3）
            let after = try db.syncStatus()
            if after.pendingCount == status.pendingCount && r.cursors == lastCursors { return after }
            lastCursors = r.cursors
        }
        return try db.syncStatus()
    }
}

extension SyncEngine {
    /// 交只能联网的 op 之前：先把本机的账传完、把两条流拉到底（§8 S26「提交前先传完本机 outbox」）。
    /// 传不完抛 `outboxNotDrained`；注销期间抛 `deletePending`。之后读到的本地基线（`stock_ver`）才是服务器现在的
    public func drainForOnline() throws {
        try sync()
        let st = try db.syncStatus()
        if st.deletePendingUntil != nil { throw OnlineSubmitError.deletePending }
        if st.pendingCount > 0 { throw OnlineSubmitError.outboxNotDrained(st.pendingCount) }
    }

    /// 交一个只能联网的 op（`product_review_complete`、`count`）：不进 outbox，单独一个请求；结果和这次的拉取同一个事务提交，
    /// 然后接着把两条流拉到底。同一个 op（同 id、同字节）重交是幂等的（服务器按 id 返回第一次的结果）——没连上、
    /// 不知道成没成时原样重交，不换 id。阻塞，不许在主线程调。
    public func submitOnline(_ op: Op) throws -> OnlineOutcome {
        guard op.type.onlineOnly else { throw invalid("\(op.type.rawValue) 不是只能联网的 op，走 outbox") }
        guard let s = try db.currentSession() else { throw invalid("没有登录") }
        guard Capabilities(role: s.role).canSend(op.type) else { throw invalid("这台手机不能记 \(op.type.rawValue)") }
        // 本机还有没传的账就不交（交了版本也对不上）：调用方先 `drainForOnline`（PR #68 Opus 建议 1）
        let st = try db.syncStatus()
        if st.deletePendingUntil != nil { throw OnlineSubmitError.deletePending }
        if st.pendingCount > 0 { throw OnlineSubmitError.outboxNotDrained(st.pendingCount) }
        let body = try db.syncRequestBody(opsJSON: [op.encoded()], appBuild: appBuild)
        let (code, data) = try transport(body)
        if code == 409, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["epoch"] is String {
            // 服务器从备份恢复过：这个 op 一个都没应用。按正常同步握手、重建投影，让人看过新的账面数再交
            try sync()
            throw OnlineSubmitError.resynced
        }
        guard code == 200 else { throw SyncHTTPError(status: code) }
        let r = try SyncResponse.decode(data)
        if r.device.revoked {
            try db.handleRevoked(r, sent: nil)
            throw SyncError.revoked(discardOutbox: r.device.discardOutbox ?? false)
        }
        try db.applySyncResponse(r, sent: nil)
        if r.deletePendingUntil != nil { throw OnlineSubmitError.deletePending }
        guard let res = r.results.first(where: { $0.id == op.id }) else { throw OnlineSubmitError.noResult }
        // 这次的拉取可能没拉完；结果已经提交，拉不完下次同步再拉
        _ = try? sync()
        switch res.status {
        case "applied": return .applied
        case "held": return .held
        default:
            if res.code == "stale", let q = res.current?.stockQty, let v = res.current?.stockVer { return .stale(stockQty: q, stockVer: v) }
            return .rejected(code: res.code, reason: res.reason)
        }
    }
}
