import Foundation
import GRDB
import XCTest
@testable import ShopCore

/// H11 改进价（§5.2「改进价」、§4.3 reprice）手机这一半：找「最近一次带进价的进货 / 期初」（和服务器同一条规则），
/// 35 天外和被迟到补偿过的提前说改不了；只能联网交，目标行或账面版本变了不交；服务器的拒绝原因原样带回；
/// 改价的新行、补记行的标记落到本地。手机不算成本，货值和平均进价都是服务器下发的。
final class RepriceTests: XCTestCase, @unchecked Sendable {
    let me = uuid(0x5B1), other = uuid(0x5B2), epoch = uuid(0xE0)
    let beer = DemoSeed.id(0x202), cola = DemoSeed.id(0x204)
    /// 上海 2026-11-26 12:00
    let now = ISO8601DateFormatter().date(from: "2026-11-26T12:00:00+08:00")!

    func makeDB(role: Role = .family) throws -> LocalDB {
        let db = try LocalDB(writer: try DatabaseQueue(configuration: LocalDB.configuration()), faultHook: nil)
        try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: role, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
        try DemoSeed.install(into: db)
        try db.setMeta(.serverEpoch, epoch.uuidString)
        return db
    }

    func entry(_ id: UUID = UUID(), _ product: UUID, type: String = "stock_in", at: String, seq: Int, cost: Int? = 5800,
               packQty: Int = 24, packCount: Int = 5, unit: String = "箱", flags: [String: Any]? = nil, voided: Bool = false,
               reverses: UUID? = nil, op: UUID = UUID()) -> [String: Any] {
        let stockIn = type == "stock_in"
        let qty = stockIn ? packQty * packCount : 10
        var e: [String: Any] = ["id": id.uuidString.lowercased(), "seq": seq, "op_id": op.uuidString.lowercased(), "batch_id": NSNull(),
                                "type": type, "reverses_entry_id": reverses.map { $0.uuidString.lowercased() } ?? NSNull(),
                                "product_id": product.uuidString.lowercased(), "name_snapshot": "x",
                                "unit_name": stockIn ? unit : NSNull(), "pack_qty": stockIn ? packQty : NSNull(),
                                "pack_count": stockIn ? (reverses == nil ? packCount : -packCount) : NSNull(),
                                "qty_delta": reverses == nil ? qty : -qty, "amount_fen": 0, "list_amount_fen": 0, "cogs_fen": 0,
                                "value_delta_fen": 0, "unit_cost_fen": cost ?? NSNull(),
                                "device_id": other.uuidString.lowercased(), "occurred_at": at,
                                "voided_at": voided ? "2026-11-25T03:00:00.000Z" : NSNull(), "rev": seq]
        if let flags { e["flags"] = flags }
        return e
    }

    final class FakeServer: @unchecked Sendable {
        var bodies: [[String: Any]] = []
        var reply: (([String: Any]) throws -> (Int, Data))!
        var transport: SyncEngine.Transport {
            { [self] body in
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                bodies.append(obj)
                return try reply(obj)
            }
        }
        var sentOps: [[String: Any]] { bodies.flatMap { $0["ops"] as? [[String: Any]] ?? [] } }
    }

    func response(results: [[String: Any]] = [], products: [[String: Any]] = [], entries: [[String: Any]] = []) throws -> Data {
        let obj: [String: Any] = [
            "results": results,
            "changes": ["products": products, "barcodes": [], "removed": [], "entries": entries, "batches": [], "lots": []],
            "cursors": ["catalog": 10, "ledger": 10], "has_more": ["catalog": false, "ledger": false],
            "total_products": 6, "server_time": "2026-11-26T04:00:00.000Z", "epoch": epoch.uuidString.lowercased(), "min_build": 0,
            "device": ["role": "family", "label": "柜台手机", "revoked": false], "store": ["name": "元辉烟酒店"]]
        return try JSONSerialization.data(withJSONObject: obj)
    }

    func productJSON(_ id: UUID, stock: Int, value: Int, cost: Int, ver: Int, rev: Int) -> [String: Any] {
        ["id": id.uuidString.lowercased(), "name": "青岛啤酒 500ml", "base_unit": "罐", "price_fen": 600, "needs_review": false,
         "track_expiry": false, "image_ver": 0, "archived": false, "rev": rev,
         "private": ["stock_qty": stock, "stock_value_fen": value, "last_cost_fen": cost, "cost_known": true, "stock_ver": ver,
                     "low_at": NSNull(), "expiry_warn_days": 7, "shelf_life_months": NSNull()] as [String: Any]]
    }

    func pull(_ db: LocalDB, _ entries: [[String: Any]], products: [[String: Any]] = []) throws {
        try db.applySyncResponse(try SyncResponse.decode(try response(products: products, entries: entries)), sent: nil)
    }

    func setVer(_ db: LocalDB, _ product: UUID, _ ver: Int) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE product_private SET stock_ver = ? WHERE product_id = ?", arguments: [ver, product.uuidString]) }
    }

    // MARK: - 目标行

    func testTargetIsLatestPricedUnvoidedOriginalRow() throws {
        let db = try makeDB()
        XCTAssertNil(try db.repriceTarget(beer, now: now), "没有带进价的进货")
        let a = uuid(0xA1), b = uuid(0xA2), c = uuid(0xA3), d = uuid(0xA4)
        try setVer(db, beer, 9)
        try pull(db, [
            entry(a, beer, at: "2026-11-20T10:00:00.000+08:00", seq: 11, cost: 4800, packCount: 5),
            entry(b, beer, type: "opening", at: "2026-11-21T10:00:00.000+08:00", seq: 12, cost: 210),
            entry(c, beer, at: "2026-11-22T10:00:00.000+08:00", seq: 13, cost: 5800, packCount: 3, voided: true),      // 撤销了的
            entry(UUID(), beer, at: "2026-11-25T11:00:00.000+08:00", seq: 14, cost: 5800, packCount: 3, reverses: c),  // 它的冲销行
            entry(d, beer, type: "opening", at: "2026-11-23T10:00:00.000+08:00", seq: 15, cost: nil),                  // 没填进价的期初
            entry(UUID(), cola, at: "2026-11-24T10:00:00.000+08:00", seq: 16, cost: 9900),                             // 别的商品
        ])
        let t = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(t.entryId, b, "seq 最大的、未撤销、非冲销、带单价的原行：带进价的期初也算")
        XCTAssertEqual(t.kind, .opening)
        XCTAssertEqual([t.unitCostFen.raw, t.stockVer, t.qtyDelta], [210, 9, 10])
        XCTAssertNil(t.packCount); XCTAssertNil(t.unitName)
        XCTAssertEqual(t.firstDay, "2026-11-21")
        XCTAssertFalse(t.repriced); XCTAssertNil(t.blocked)
        // 之后又进了一次货：换成新的那次，按当时录的单位（箱）
        try pull(db, [entry(uuid(0xA5), beer, at: "2026-11-26T09:00:00.000+08:00", seq: 20, cost: 5800, packQty: 24, packCount: 5)])
        let t2 = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(t2.entryId, uuid(0xA5))
        XCTAssertEqual(t2.kind, .stockIn)
        XCTAssertEqual([t2.packQty, t2.packCount, t2.qtyDelta], [24, 5, 120])
        XCTAssertEqual(t2.unitName, "箱")
        XCTAssertEqual(try db.repriceTarget(cola, now: now)?.unitCostFen, Fen(9900))
    }

    func testCashierSeesNoTarget() throws {
        let db = try makeDB(role: .cashier)
        XCTAssertNil(try db.repriceTarget(beer, now: now))
    }

    func testOlderThan35DaysAndLateCompensatedAreBlocked() throws {
        let db = try makeDB()
        // 上海 11-26 往前第 34 天是 10-23：10-23 零点整还能改，前一毫秒就不能
        try pull(db, [entry(uuid(0xB1), beer, at: "2026-10-23T00:00:00.000+08:00", seq: 11)])
        XCTAssertNil(try XCTUnwrap(try db.repriceTarget(beer, now: now)).blocked)
        try pull(db, [entry(uuid(0xB2), beer, at: "2026-10-22T23:59:59.999+08:00", seq: 12)])
        XCTAssertEqual(try db.repriceTarget(beer, now: now)?.blocked, .tooOld)
        // 改过价的看最初那次的时间，不看改价那天
        try pull(db, [entry(uuid(0xB3), beer, at: "2026-11-26T10:00:00.000+08:00", seq: 13,
                            flags: ["reprice": ["of": uuid(0xB2).uuidString.lowercased(), "origin": uuid(0xB2).uuidString.lowercased(),
                                                "old_unit_cost_fen": 5800, "first_occurred_at": "2026-10-22T15:59:59.999Z"]])])
        let t = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(t.entryId, uuid(0xB3))
        XCTAssertTrue(t.repriced)
        XCTAssertEqual(t.blocked, .tooOld)
        XCTAssertEqual(t.firstDay, "2026-10-22")
        guard case .changed = try db.repriceOp(expected: t, unitCostFen: Fen(8500), at: now) else { return XCTFail("改不了的不做 op") }
        // 被迟到补偿过：同一个 op 有补偿行
        let op = UUID()
        try pull(db, [entry(uuid(0xB4), cola, at: "2026-11-25T10:00:00.000+08:00", seq: 14, op: op),
                      entry(UUID(), cola, type: "count", at: "2026-11-25T10:00:00.000+08:00", seq: 15, cost: nil,
                            flags: ["late_before_count": true], op: op)])
        XCTAssertEqual(try db.repriceTarget(cola, now: now)?.blocked, .lateCompensated)
    }

    /// 同一个 op 里带 `late_before_count` 的只有**冲销行**（进货后来被撤销重记等）：不算「被迟到补偿过」，照样能改（和服务器 `wasLateCompensated` 一致）
    func testLateFlagOnReversalRowDoesNotBlock() throws {
        let db = try makeDB()
        let op = UUID(), target = uuid(0xB7)
        try pull(db, [entry(target, cola, at: "2026-11-25T10:00:00.000+08:00", seq: 14, op: op),
                      entry(UUID(), cola, at: "2026-11-25T10:00:00.000+08:00", seq: 15, flags: ["late_before_count": true],
                            reverses: uuid(0xB8), op: op)])
        let t = try XCTUnwrap(try db.repriceTarget(cola, now: now))
        XCTAssertEqual(t.entryId, target)
        XCTAssertNil(t.blocked)
    }

    // MARK: - 落库

    func testRepriceFlagsAreStored() throws {
        let db = try makeDB()
        let old = uuid(0xC1), new = uuid(0xC2), op = UUID()
        try pull(db, [
            entry(old, beer, at: "2026-11-20T10:00:00.000+08:00", seq: 11, cost: 5800, voided: true),
            entry(new, beer, at: "2026-11-26T10:00:00.000+08:00", seq: 21, cost: 8500,
                  flags: ["reprice": ["of": old.uuidString.lowercased(), "origin": old.uuidString.lowercased(), "old_unit_cost_fen": 5800,
                                      "first_occurred_at": "2026-11-20T02:00:00.000Z"]], op: op),
            entry(UUID(), beer, at: "2026-11-26T10:00:00.000+08:00", seq: 22, cost: 5800, reverses: old, op: op),
            entry(UUID(), beer, type: "cost_fix", at: "2026-11-26T10:00:00.000+08:00", seq: 23, cost: nil, flags: ["reprice_fix": true], op: op),
        ])
        let stored = try db.writer.read { try Row.fetchAll($0, sql: "SELECT type, flags FROM entry WHERE op_id = ? ORDER BY seq", arguments: [op.uuidString]) }
        let newFlags = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data((stored[0]["flags"] as String).utf8)) as? [String: Any])
        let rp = try XCTUnwrap(newFlags["reprice"] as? [String: Any])
        XCTAssertEqual(rp["of"] as? String, old.uuidString)
        XCTAssertEqual(rp["old_unit_cost_fen"] as? Int, 5800)
        XCTAssertNil(stored[1]["flags"] as String?)
        XCTAssertEqual(stored[2]["flags"] as String?, #"{"reprice_fix":true}"#)
        // 记的账：今天一张进货卡（新行，带改价说明），原来那天的卡是撤销状态；冲销行和补记行不成卡
        let today = try db.recordCards(on: try CalendarDate("2026-11-26"))
        XCTAssertEqual(today.count, 1)
        XCTAssertEqual(today[0].lines.map(\.id), [new])
        XCTAssertEqual(today[0].lines[0].reprice, RepriceNote(oldUnitCostFen: 5800, newUnitCostFen: 8500, firstOccurredAt: "2026-11-20T10:00:00.000+08:00"))
        let before = try db.recordCards(on: try CalendarDate("2026-11-20"))
        XCTAssertEqual(before.map(\.allVoided), [true])
        XCTAssertNil(before[0].lines[0].reprice)
        let t = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(t.entryId, new)
        XCTAssertEqual(t.firstDay, "2026-11-20", "显示最初进货那天")
        XCTAssertEqual(t.unitCostFen, Fen(8500))
    }

    /// 被踢设备暂存的改价经家用确认入账：新行同时带 `late_from_revoked` 和 `reprice`，两个标记都留（PR #103 评审建议）
    func testRepriceFlagKeptAlongsideLateFromRevoked() throws {
        let db = try makeDB()
        let old = uuid(0xC5), new = uuid(0xC6), op = UUID()
        try pull(db, [
            entry(new, beer, at: "2026-11-26T10:00:00.000+08:00", seq: 21, cost: 8500,
                  flags: ["late_from_revoked": true,
                          "reprice": ["of": old.uuidString.lowercased(), "origin": old.uuidString.lowercased(), "old_unit_cost_fen": 5800,
                                      "first_occurred_at": "2026-11-20T02:00:00.000Z"]], op: op),
            entry(UUID(), beer, type: "cost_fix", at: "2026-11-26T10:00:00.000+08:00", seq: 23, cost: nil,
                  flags: ["reprice_fix": true, "late_from_revoked": true], op: op),
        ])
        let stored = try db.writer.read { try String.fetchAll($0, sql: "SELECT flags FROM entry WHERE op_id = ? ORDER BY seq", arguments: [op.uuidString]) }
        let f = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(stored[0].utf8)) as? [String: Any])
        XCTAssertEqual(f["late_from_revoked"] as? Bool, true)
        XCTAssertNotNil(f["reprice"])
        XCTAssertEqual(stored[1], #"{"late_from_revoked":true,"reprice_fix":true}"#)
        let t = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertTrue(t.repriced)
        XCTAssertEqual(t.firstDay, "2026-11-20")
        XCTAssertEqual(try db.recordCards(on: try CalendarDate("2026-11-26")).first?.lines.first?.reprice?.oldUnitCostFen, 5800)
    }

    // MARK: - 联网提交

    func testOnlineRepriceFlow() throws {
        let db = try makeDB()
        let a = uuid(0xD1)
        try pull(db, [entry(a, beer, at: "2026-11-25T10:00:00.000+08:00", seq: 11, cost: 5800, packQty: 24, packCount: 5)],
                 products: [productJSON(beer, stock: 120, value: 29000, cost: 242, ver: 5, rev: 20)])
        let seen = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(seen.stockVer, 5)
        XCTAssertInvalid(try db.repriceOp(expected: seen, unitCostFen: Fen(5800), at: now), "和原价一样")
        XCTAssertInvalid(try db.repriceOp(expected: seen, unitCostFen: Fen(20_000_000), at: now), "5 箱 × 新单价超上限")
        guard case .submit(let op1) = try db.repriceOp(expected: seen, unitCostFen: Fen(8500), at: now) else { return XCTFail() }
        XCTAssertInvalid(try db.enqueue(op1), "改进价不进离线队列")
        let p1 = try XCTUnwrap(op1.payload as? RepricePayload)
        XCTAssertEqual(p1.targetEntryId, a)
        XCTAssertEqual([p1.unitCostFen.raw, p1.baseVer], [8500, 5])

        let srv = FakeServer()
        let engine = SyncEngine(db: db, appBuild: 1, transport: srv.transport)
        // 1. 服务器说不是最近一次（别的手机刚进了货，这趟拉取还没带回来）：原因原样带回
        srv.reply = { obj in
            let id = (obj["ops"] as? [[String: Any]])?.first?["id"]
            return try (200, self.response(results: id.map { [["id": $0, "status": "rejected", "code": "invalid", "reason": "not_latest"]] } ?? []))
        }
        let rejected = try engine.submitOnline(op1)
        XCTAssertEqual(rejected, .rejected(code: "invalid", reason: "not_latest"))
        guard case .rejected(_, let why) = rejected else { return XCTFail() }
        XCTAssertEqual(RepriceRejection(reason: why), .notLatest)
        XCTAssertTrue(RepriceRejection(reason: why).shouldReload)
        XCTAssertEqual(RepriceRejection(reason: "新的原因"), .other)
        XCTAssertEqual(RepriceRejection(reason: nil), .other)

        // 2. 账面版本变了（别的手机卖了一罐）：不交，让人重新看
        try setVer(db, beer, 6)
        guard case .changed = try db.repriceOp(expected: seen, unitCostFen: Fen(8500), at: now) else { return XCTFail() }

        // 3. 重新看过，带版本 6 交；服务器 stale
        let seen2 = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        guard case .submit(let op2) = try db.repriceOp(expected: seen2, unitCostFen: Fen(8500), at: now) else { return XCTFail() }
        XCTAssertNotEqual(op2.id, op1.id)
        srv.reply = { obj in
            let id = (obj["ops"] as? [[String: Any]])?.first?["id"]
            let res: [[String: Any]] = id.map { [["id": $0, "status": "rejected", "code": "stale", "current": ["stock_qty": 118, "stock_ver": 7]]] } ?? []
            return try (200, self.response(results: res, products: [self.productJSON(self.beer, stock: 118, value: 28517, cost: 242, ver: 7, rev: 21)]))
        }
        XCTAssertEqual(try engine.submitOnline(op2), .stale(stockQty: 118, stockVer: 7))

        // 4. 再来一次成功：拉取带回新行、原行的撤销标记、商品的新货值；目标行换成新行
        let seen3 = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(seen3.stockVer, 7)
        guard case .submit(let op3) = try db.repriceOp(expected: seen3, unitCostFen: Fen(8500), at: now) else { return XCTFail() }
        let newId = try XCTUnwrap(op3.payload as? RepricePayload).entryId
        srv.reply = { obj in
            let id = (obj["ops"] as? [[String: Any]])?.first?["id"]
            return try (200, self.response(
                results: id.map { [["id": $0, "status": "applied"]] } ?? [],
                products: [self.productJSON(self.beer, stock: 118, value: 41791, cost: 354, ver: 8, rev: 25)],
                entries: [self.entry(a, self.beer, at: "2026-11-25T10:00:00.000+08:00", seq: 11, cost: 5800, voided: true),
                          self.entry(newId, self.beer, at: "2026-11-26T12:00:00.000+08:00", seq: 31, cost: 8500, packQty: 24, packCount: 5,
                                     flags: ["reprice": ["of": a.uuidString.lowercased(), "origin": a.uuidString.lowercased(),
                                                         "old_unit_cost_fen": 5800, "first_occurred_at": "2026-11-25T02:00:00.000Z"]])]))
        }
        XCTAssertEqual(try engine.submitOnline(op3), .applied)
        let sent = try XCTUnwrap(srv.sentOps.last)
        XCTAssertEqual(sent["type"] as? String, "reprice")
        let payload = try XCTUnwrap(sent["payload"] as? [String: Any])
        XCTAssertEqual(payload["unit_cost_fen"] as? Int, 8500)
        XCTAssertEqual(payload["base_ver"] as? Int, 7)
        XCTAssertEqual((payload["target_entry_id"] as? String)?.lowercased(), a.uuidString.lowercased())
        XCTAssertTrue(try db.allOutbox().allSatisfy { $0.type != .reprice }, "改进价不进 outbox")
        let after = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        XCTAssertEqual(after.entryId, newId)
        XCTAssertEqual([after.unitCostFen.raw, after.stockVer], [8500, 8])
        XCTAssertTrue(after.repriced)
        XCTAssertEqual(after.firstDay, "2026-11-25")
    }

    func testCashierCannotSubmit() throws {
        let db = try makeDB(role: .cashier)
        let engine = SyncEngine(db: db, appBuild: 1, transport: FakeServer().transport)
        let op = Op(payload: try RepricePayload(entryId: UUID(), targetEntryId: UUID(), productId: beer, unitCostFen: Fen(8500), baseVer: 1))
        XCTAssertInvalid(try engine.submitOnline(op))
    }
}
