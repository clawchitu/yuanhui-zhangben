import Foundation
import GRDB
import XCTest
@testable import ShopCore

/// 服务器下发的一行换购（契约 `Redeem`）
func redeemJSON(id: UUID, op: UUID = UUID(), amount: Int64, device: UUID, at: String, rev: Int, reverses: UUID? = nil,
                voidedAt: String? = nil, label: String? = nil, flags: [String: Any] = [:]) -> [String: Any] {
    var r: [String: Any] = ["id": id.uuidString.lowercased(), "op_id": op.uuidString.lowercased(),
                            "reverses_id": reverses.map { $0.uuidString.lowercased() as Any } ?? NSNull(), "amount_fen": amount,
                            "device_id": device.uuidString.lowercased(), "occurred_at": at, "received_at": at,
                            "voided_at": voidedAt.map { $0 as Any } ?? NSNull(), "flags": flags, "rev": rev]
    if let label { r["device_label"] = label }
    return r
}

/// 只带换购的一页同步响应
func redeemPage(_ redeems: [[String: Any]], cursor: Int, epoch: UUID, role: String = "family", moreLedger: Bool = false) throws -> SyncResponse {
    let obj: [String: Any] = [
        "results": [],
        "changes": ["products": [], "barcodes": [], "removed": [], "entries": [], "batches": [], "lots": [], "redeems": redeems],
        "cursors": ["catalog": cursor, "ledger": cursor], "has_more": ["catalog": false, "ledger": moreLedger],
        "total_products": 0, "server_time": "2026-11-22T10:00:00.000Z", "epoch": epoch.uuidString.lowercased(), "min_build": 0,
        "device": ["role": role, "label": "手机", "revoked": false], "store": ["name": "元辉烟酒店"]]
    return try SyncResponse.decode(try JSONSerialization.data(withJSONObject: obj))
}

/// H10 换购的本地层：记一笔、撤销、谁能撤、首页「刚记的」、记的账混排、07c 每天的数、合计口径、修剪、待传面板。
final class RedeemTests: XCTestCase, @unchecked Sendable {
    /// 2026-11-19 19:32（上海）
    static let t1932 = RecordsTests.t1932
    static let day = LocalDB.shanghaiDay(t1932)
    let me = uuid(0xD30), other = uuid(0xD31), epoch = uuid(0xE0)
    struct Boom: Error {}

    func db(_ role: Role, fault: (@Sendable (LocalDBFaultPoint) throws -> Void)? = nil) throws -> LocalDB {
        let db = try LocalDB(writer: try DatabaseQueue(configuration: LocalDB.configuration()), faultHook: fault)
        try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: role, tokenRef: "t30",
                                             storeName: "元辉烟酒店", deviceLabel: role == .cashier ? "小王的手机" : "柜台手机"))
        try DemoSeed.install(into: db)
        try db.setMeta(.serverEpoch, epoch.uuidString)
        return db
    }

    @discardableResult
    func sell(_ db: LocalDB, at t: Date, paid: Int64 = 500) throws -> UUID {
        var b = Basket()
        try b.add(try XCTUnwrap(try db.lookup(barcode: RecordsTests.beer)))
        try b.setPaid(Fen(paid))
        let batch = UUID()
        try db.recordSale(b, batchId: batch, at: t)
        return batch
    }

    func redeemRows(_ db: LocalDB) throws -> [Row] {
        try db.writer.read { try Row.fetchAll($0, sql: "SELECT * FROM redeem ORDER BY rowid") }
    }

    func opJSON(_ o: OutboxItem) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: o.opJSON) as? [String: Any])
    }

    // MARK: 记一笔

    func testRecordRedeemWritesRowAndOpInOneTransaction() throws {
        let db = try db(.family)
        let pid = try XCTUnwrap(try db.lookup(barcode: RecordsTests.beer)).product.id
        let stock = try db.displayStock(pid)
        let id = uuid(0x501), opId = uuid(0x601)
        let r = try db.recordRedeem(amountFen: Fen(100), redeemId: id, opId: opId, at: Self.t1932)
        XCTAssertEqual(r, RedeemRecord(id: id, opId: opId, amountFen: 100, occurredAt: "2026-11-19T19:32:00.000+08:00", deviceId: me,
                                       deviceLabel: "柜台手机", voided: false, rejected: false), "返回刚记的这一笔")
        XCTAssertEqual(r.time, "19:32"); XCTAssertEqual(r.day, "2026-11-19"); XCTAssertEqual(r.voidTarget, .redeem(id))

        let rows = try redeemRows(db)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"] as String, id.uuidString)
        XCTAssertEqual(rows[0]["amount_fen"] as Int64, 100)
        XCTAssertNil(rows[0]["rev"] as Int64?, "本机未确认的没有 rev")
        XCTAssertNil(rows[0]["reverses_id"] as String?)
        XCTAssertEqual(try db.count("entry"), 0, "换购不进流水")

        let ops = try db.pendingOps()
        XCTAssertEqual(ops.map(\.type), [.redeem])
        XCTAssertEqual(ops[0].id, opId)
        let payload = try XCTUnwrap(try opJSON(ops[0])["payload"] as? [String: Any])
        XCTAssertEqual(payload["redeem_id"] as? String, id.uuidString.lowercased())
        XCTAssertEqual(int64(payload["amount_fen"]), 100)
        XCTAssertEqual(payload.count, 2, "不带商品")
        XCTAssertEqual(OpsSchemaTests.validator.validate(try JV.parse(ops[0].opJSON)), [])
        XCTAssertEqual(try db.count("outbox_effect"), 0, "不动库存")
        XCTAssertEqual(try db.displayStock(pid), stock)
    }

    /// 行写了、outbox 还没写时出错：整笔回滚，行和 op 要么都在要么都不在
    func testRecordRedeemIsAtomic() throws {
        let db = try db(.family) { p in if p == .afterEntriesBeforeOutbox { throw Boom() } }
        XCTAssertThrowsError(try db.recordRedeem(amountFen: Fen(100), at: Self.t1932))
        XCTAssertEqual(try db.count("redeem"), 0)
        XCTAssertEqual(try db.count("outbox"), 0)
    }

    func testRedeemAmountLimits() throws {
        let db = try db(.cashier)
        for bad: Int64 in [0, -1, -100, 100_000_000] { XCTAssertInvalid(try db.recordRedeem(amountFen: Fen(bad)), "\(bad)") }
        XCTAssertEqual(try db.count("redeem"), 0); XCTAssertEqual(try db.count("outbox"), 0)
        XCTAssertNoThrow(try db.recordRedeem(amountFen: Fen(1)))
        XCTAssertNoThrow(try db.recordRedeem(amountFen: Fen(99_999_999)))
        XCTAssertEqual(try db.count("redeem"), 2, "收银员也能记")
        XCTAssertEqual(try db.pendingOps().count, 2)
    }

    func testRecordRedeemNeedsSession() throws {
        let db = try db(.family)
        try db.endSession()
        XCTAssertInvalid(try db.recordRedeem(amountFen: Fen(100)))
        XCTAssertEqual(try db.count("redeem"), 0)
    }

    // MARK: 撤销

    func testVoidRedeemMarksOriginalAppendsReversalAndQueuesVoid() throws {
        let db = try db(.family)
        let r = try db.recordRedeem(amountFen: Fen(800), at: Self.t1932)
        let undoAt = Self.t1932.addingTimeInterval(300), voidOp = uuid(0x602)
        XCTAssertEqual(try db.void(.redeem(r.id), opId: voidOp, at: undoAt), .voided(opId: voidOp, lines: 1))

        let rows = try redeemRows(db)
        XCTAssertEqual(rows.count, 2, "原行不删，追加一行冲销")
        XCTAssertEqual(rows[0]["voided_at"] as String?, "2026-11-19T19:37:00.000+08:00")
        XCTAssertEqual(rows[1]["reverses_id"] as String?, r.id.uuidString)
        XCTAssertEqual(rows[1]["amount_fen"] as Int64, -800)
        XCTAssertEqual(rows[1]["occurred_at"] as String, "2026-11-19T19:37:00.000+08:00", "冲销行记在撤销那一刻")
        XCTAssertEqual(rows[1]["op_id"] as String?, voidOp.uuidString)
        XCTAssertNil(rows[1]["rev"] as Int64?)

        let ops = try db.pendingOps()
        XCTAssertEqual(ops.map(\.type), [.redeem, .void])
        let target = try XCTUnwrap((try opJSON(ops[1])["payload"] as? [String: Any])?["target"] as? [String: String])
        XCTAssertEqual(target, ["redeem_id": r.id.uuidString.lowercased()])
        XCTAssertEqual(OpsSchemaTests.validator.validate(try JV.parse(ops[1].opJSON)), [])
        XCTAssertEqual(try db.count("outbox_effect"), 0)

        // 撤两次：第二次什么也不做，不写 op
        XCTAssertEqual(try db.void(.redeem(r.id), at: undoAt.addingTimeInterval(60)), .alreadyVoided)
        XCTAssertEqual(try db.count("redeem"), 2)
        XCTAssertEqual(try db.pendingOps().count, 2)
        // 冲销行、不在本机的都不能撤
        XCTAssertInvalid(try db.void(.redeem(try parseUUID(rows[1]["id"]))))
        XCTAssertInvalid(try db.void(.redeem(UUID())))
        XCTAssertEqual(try db.pendingOps().count, 2)
    }

    func testVoidRedeemIsAtomic() throws {
        let armed = Box(false)
        let db = try db(.family) { p in if p == .afterEntriesBeforeOutbox, armed.value { throw Boom() } }
        let r = try db.recordRedeem(amountFen: Fen(800), at: Self.t1932)
        armed.value = true
        XCTAssertThrowsError(try db.void(.redeem(r.id), at: Self.t1932))
        XCTAssertEqual(try db.count("redeem"), 1)
        XCTAssertNil(try redeemRows(db)[0]["voided_at"] as String?, "整个回滚：原行没被标成已撤")
        XCTAssertEqual(try db.pendingOps().map(\.type), [.redeem])
    }

    /// 家用 / 审核：任意手机、任意一天；收银员：本机、当天（§6 第③条）
    func testCanVoidRedeemByRole() throws {
        let now = Self.t1932.addingTimeInterval(600)
        for role in [Role.family, .review] {
            let db = try db(role)
            let mine = try db.recordRedeem(amountFen: Fen(100), at: Self.t1932.addingTimeInterval(-86_400))
            try db.applySyncResponse(try redeemPage([redeemJSON(id: uuid(0x511), amount: 300, device: other,
                                                                at: "2026-11-01T10:00:00.000+08:00", rev: 5, label: "小王的手机")],
                                                    cursor: 5, epoch: epoch), sent: nil)
            let theirs = try XCTUnwrap(try db.redeems(on: try CalendarDate("2026-11-01")).first)
            XCTAssertEqual(theirs.deviceLabel, "小王的手机")
            XCTAssertTrue(try db.canVoid(mine, now: now), "\(role) 昨天的也能撤")
            XCTAssertTrue(try db.canVoid(theirs, now: now), "\(role) 别的手机的也能撤")
            XCTAssertTrue(try db.canVoid(.redeem(theirs), now: now))
            guard case .voided = try db.void(theirs.voidTarget, at: now) else { return XCTFail() }
            XCTAssertFalse(try db.canVoid(try XCTUnwrap(try db.redeems(on: try CalendarDate("2026-11-01")).first), now: now), "撤过的不能再撤")
        }

        let db = try db(.cashier)
        let today = try db.recordRedeem(amountFen: Fen(100), at: Self.t1932)
        let yesterday = try db.recordRedeem(amountFen: Fen(200), at: Self.t1932.addingTimeInterval(-86_400))
        XCTAssertTrue(try db.canVoid(today, now: now))
        XCTAssertFalse(try db.canVoid(yesterday, now: now), "收银员撤不了昨天的")
        XCTAssertInvalid(try db.void(.redeem(yesterday.id), at: now))
        // 别的手机的（正常不会在收银员手机上；直接塞一行验证写防护）
        try db.writer.write { d in
            try d.execute(sql: "INSERT INTO redeem (id, rev, op_id, amount_fen, device_id, occurred_at) VALUES (?, 9, ?, 300, ?, ?)",
                          arguments: [uuid(0x512).uuidString, UUID().uuidString, self.other.uuidString, Op.formatTimestamp(Self.t1932)])
        }
        let foreign = RedeemRecord(id: uuid(0x512), opId: nil, amountFen: 300, occurredAt: Op.formatTimestamp(Self.t1932),
                                   deviceId: other, deviceLabel: "别的手机", voided: false, rejected: false)
        XCTAssertFalse(try db.canVoid(foreign, now: now), "收银员撤不了别的手机的")
        XCTAssertInvalid(try db.void(.redeem(foreign.id), at: now))
        XCTAssertEqual(try db.pendingOps().filter { $0.type == .void }.count, 0, "越权的撤销一条 op 都没排")
        guard case .voided = try db.void(.redeem(today.id), at: now) else { return XCTFail("本机今天的能撤") }
    }

    // MARK: 首页「刚记的」

    func testLastRecordItemPicksTheNewerOfCardAndRedeem() throws {
        let db = try db(.family)
        XCTAssertNil(try db.lastRecordItem())
        let sale1 = try sell(db, at: Self.t1932)
        guard case .card(let c1)? = try db.lastRecordItem() else { return XCTFail("只有卖出时是卖出卡") }
        XCTAssertEqual(c1.batchId, sale1)

        let r = try db.recordRedeem(amountFen: Fen(100), at: Self.t1932.addingTimeInterval(60))
        let last = try XCTUnwrap(try db.lastRecordItem())
        XCTAssertEqual(last, .redeem(r), "换购更新：刚记的是换购")
        XCTAssertEqual(last.kindText, "换购"); XCTAssertEqual(last.amountFen, 100); XCTAssertEqual(last.time, "19:33")
        XCTAssertEqual(try db.lastRecord()?.batchId, sale1, "原来的 lastRecord 不变，只看流水卡")

        let sale2 = try sell(db, at: Self.t1932.addingTimeInterval(120))
        guard case .card(let c2)? = try db.lastRecordItem() else { return XCTFail("卖出更新：刚记的是卖出") }
        XCTAssertEqual(c2.batchId, sale2); XCTAssertEqual(c2.kindText, "卖出")

        try db.void(.batch(sale2), at: Self.t1932.addingTimeInterval(180))
        XCTAssertEqual(try db.lastRecordItem(), .redeem(r), "全撤了的卖出不算")
        try db.void(.redeem(r.id), at: Self.t1932.addingTimeInterval(240))
        guard case .card(let c3)? = try db.lastRecordItem() else { return XCTFail("撤了的换购不算") }
        XCTAssertEqual(c3.batchId, sale1)
    }

    // MARK: 记的账某一天

    func testRecordItemsMixCardsAndRedeemsByTime() throws {
        let db = try db(.family)
        let s1 = try sell(db, at: Self.t1932)
        let r1 = try db.recordRedeem(amountFen: Fen(100), at: Self.t1932.addingTimeInterval(60))
        let s2 = try sell(db, at: Self.t1932.addingTimeInterval(120))
        let r2 = try db.recordRedeem(amountFen: Fen(1500), at: Self.t1932.addingTimeInterval(180))
        try db.void(.redeem(r2.id), at: Self.t1932.addingTimeInterval(200))
        try db.recordRedeem(amountFen: Fen(900), at: Self.t1932.addingTimeInterval(86_400))          // 第二天的，不在这一天
        // 别的手机记的一笔，带手机名
        try db.applySyncResponse(try redeemPage([redeemJSON(id: uuid(0x521), amount: 500, device: other,
                                                            at: "2026-11-19T19:32:30.000+08:00", rev: 7, label: "小王的手机")],
                                                cursor: 7, epoch: epoch), sent: nil)

        let items = try db.recordItems(on: Self.day)
        XCTAssertEqual(items.map(\.kindText), ["换购", "卖出", "换购", "换购", "卖出"], "按时间混排，新的在前；冲销行不成卡")
        XCTAssertEqual(items.map(\.time), ["19:35", "19:34", "19:33", "19:32", "19:32"])
        XCTAssertEqual(items.map(\.amountFen), [1500, 500, 100, 500, 500])
        XCTAssertEqual(items.map(\.voided), [true, false, false, false, false], "撤了的换购还在，标已撤销")
        XCTAssertEqual(Set(items.map(\.id)).count, 5)
        guard case .redeem(let a) = items[0], case .card(let b) = items[1], case .redeem(let c) = items[2],
              case .redeem(let d) = items[3], case .card(let e) = items[4] else { return XCTFail("种类分得清") }
        XCTAssertEqual(a.id, r2.id); XCTAssertEqual(b.batchId, s2); XCTAssertEqual(c.id, r1.id); XCTAssertEqual(e.batchId, s1)
        XCTAssertEqual(c.deviceLabel, "柜台手机"); XCTAssertEqual(d.deviceLabel, "小王的手机")
        XCTAssertEqual(try db.redeems(on: Self.day).map(\.id), [r2.id, r1.id, uuid(0x521)])
        XCTAssertEqual(try db.recordCards(on: Self.day).count, 2, "原来的 recordCards 不变")
    }

    // MARK: 07c 每天的数

    /// 口径和服务器 `entryDays` 一样：笔数 = 流水原行的不同 op + 换购原行；金额 = 卖出实收 + Σ 换购（含冲销行，冲销行算在撤销那天）
    func testLedgerDaysIncludeRedeemsAndCrossDayVoid() throws {
        let db = try db(.family)
        let d0 = Self.t1932, d1 = d0.addingTimeInterval(86_400), d2 = d0.addingTimeInterval(2 * 86_400)
        let now = d0.addingTimeInterval(5 * 86_400)
        try sell(db, at: d0, paid: 5300)
        let small = try db.recordRedeem(amountFen: Fen(100), at: d0.addingTimeInterval(60))
        let big = try db.recordRedeem(amountFen: Fen(500), at: d0.addingTimeInterval(120))
        try db.recordRedeem(amountFen: Fen(800), at: d1)
        try db.void(.redeem(big.id), at: d1.addingTimeInterval(60))        // 第二天撤第一天的 5 元
        try db.void(.redeem(small.id), at: d2)                             // 第三天只撤了第一天的 1 元

        let days = try db.ledgerDays(now: now)
        XCTAssertEqual(days.map(\.day.description), ["2026-11-21", "2026-11-20", "2026-11-19"])
        XCTAssertEqual(days.map(\.count), [0, 1, 3], "撤销本身不算一笔；记了又撤的仍算在记的那天")
        XCTAssertEqual(days.map(\.saleFen), [-100, 300, 5900], "撤销算在撤销那天：只撤了别天换购的日子是负数，照样列出")
        XCTAssertEqual(days.reduce(0) { $0 + $1.saleFen }, 5300 + 800, "各天相加 = 没撤的")
        XCTAssertEqual(try db.redeemOpenTotalFen(on: Self.day), 0, "按未撤销的原行算：第一天的两笔都撤了")
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(d1)), 800)
    }

    /// 只有换购、没有流水的日子也列出
    func testLedgerDaysListRedeemOnlyDay() throws {
        let db = try db(.family)
        try db.recordRedeem(amountFen: Fen(100), at: Self.t1932)
        let days = try db.ledgerDays(now: Self.t1932.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(days, [LedgerDay(day: Self.day, count: 1, saleFen: 100)])
        XCTAssertEqual(try self.db(.cashier).ledgerDays(now: Self.t1932), [], "收银员没有 07c")
    }

    // MARK: 合计口径

    /// 收银员收不到别的手机撤销产生的冲销行，只收到原行的 voided_at：合计按未撤销的原行算，不按 Σ amount_fen
    func testOpenTotalCountsUnvoidedOriginalsNotSum() throws {
        let db = try db(.cashier)
        let at = "2026-11-19T19:32:00.000+08:00"
        try db.applySyncResponse(try redeemPage([
            redeemJSON(id: uuid(0x531), amount: 100, device: me, at: at, rev: 3),
            redeemJSON(id: uuid(0x532), amount: 500, device: me, at: at, rev: 6, voidedAt: "2026-11-19T20:00:00.000+08:00"),
        ], cursor: 6, epoch: epoch, role: "cashier"), sent: nil)
        XCTAssertEqual(try db.writer.read { try Int64.fetchOne($0, sql: "SELECT SUM(amount_fen) FROM redeem") }, 600, "Σ 会把撤掉的也算上")
        XCTAssertEqual(try db.redeemOpenTotalFen(on: Self.day), 100)
        XCTAssertEqual(try db.redeems(on: Self.day).map(\.voided), [true, false])
    }

    // MARK: 修剪（范围同流水）

    func testTrimLedgerKeepsRedeemWindow() throws {
        let now = Self.t1932     // 2026-11-19：家用留到 10-16，收银员留到 11-18
        func ids(_ db: LocalDB) throws -> Set<UUID> {
            Set(try db.writer.read { try String.fetchAll($0, sql: "SELECT id FROM redeem") }.map { UUID(uuidString: $0)! })
        }
        let family = try db(.family)
        try family.applySyncResponse(try redeemPage([
            redeemJSON(id: uuid(0x541), amount: 100, device: other, at: "2026-10-16T00:00:00.000+08:00", rev: 1),   // 第 35 天：留
            redeemJSON(id: uuid(0x542), amount: 100, device: other, at: "2026-10-15T23:59:59.999+08:00", rev: 2),   // 第 36 天：删
        ], cursor: 2, epoch: epoch), sent: nil)
        let oldPending = try family.recordRedeem(amountFen: Fen(100), at: now.addingTimeInterval(-60 * 86_400))
        try family.trimLedger(now: now)
        XCTAssertEqual(try ids(family), [uuid(0x541), oldPending.id], "家用留 35 天全店；绑着未确认 op 的不删")

        let cashier = try db(.cashier)
        let mineToday = try cashier.recordRedeem(amountFen: Fen(100), at: now)
        try cashier.applySyncResponse(try redeemPage([
            redeemJSON(id: uuid(0x543), amount: 100, device: me, at: "2026-11-18T00:00:00.000+08:00", rev: 1),      // 第 2 天：留
            redeemJSON(id: uuid(0x544), amount: 100, device: me, at: "2026-11-17T23:59:59.999+08:00", rev: 2),      // 第 3 天：删
        ], cursor: 2, epoch: epoch, role: "cashier"), sent: nil)
        try cashier.writer.write { d in   // 别的手机的行（落库时就挡了，这里直接塞一行验证修剪）
            try d.execute(sql: "INSERT INTO redeem (id, rev, amount_fen, device_id, occurred_at) VALUES (?, 3, 100, ?, ?)",
                          arguments: [uuid(0x545).uuidString, self.other.uuidString, Op.formatTimestamp(now)])
        }
        try cashier.trimLedger(now: now)
        XCTAssertEqual(try ids(cashier), [mineToday.id, uuid(0x543)], "收银员只留本机最近 2 天的")
    }

    // MARK: 待传面板

    func testPendingPanelShowsRedeemAmount() throws {
        let db = try db(.family)
        let r = try db.recordRedeem(amountFen: Fen(1500), at: Self.t1932)
        try db.void(.redeem(r.id), at: Self.t1932.addingTimeInterval(60))
        let o = try db.pendingOverview(now: Self.t1932.addingTimeInterval(120))
        XCTAssertEqual(o.total, 2)
        let e = try XCTUnwrap(o.entries.last)
        XCTAssertEqual(e.kindText, "换购"); XCTAssertEqual(e.amountFen, 1500)
        XCTAssertNil(e.quantity, "换购没有件数"); XCTAssertNil(e.namesText)
        XCTAssertEqual(o.entries.first?.kindText, "撤销")
    }
}
