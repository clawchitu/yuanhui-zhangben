import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// H11 改进价的页面模型（`CostEditModel`）：先排空、读本机基线里的目标行、和人看到的一样才交；
/// 交出去没等到回话，同一个价再点是**原样重交同一个 op**；换了价是新 op；账变了不交；每条路径同步恰好恢复一次。
@MainActor
final class CostEditTests: XCTestCase {
    let beer = UUID(uuidString: "5EED0000-0000-4000-8000-000000000202")!
    let now = ISO8601DateFormatter().date(from: "2026-11-26T12:00:00+08:00")!

    final class Fake: @unchecked Sendable {
        var drains = 0, finishes = 0
        var ops: [Op] = []
        var onDrain: (@Sendable () throws -> Void)?
        var reply: (@Sendable (Int) throws -> OnlineOutcome) = { _ in .applied }
        var backend: ReviewBackend {
            ReviewBackend(drain: { [self] in drains += 1; try onDrain?() },
                          submit: { [self] op in ops.append(op); return try reply(ops.count) },
                          finish: { [self] in finishes += 1 })
        }
    }

    private func makeDB() throws -> LocalDB {
        let db = try LocalDB.inMemory()
        try db.beginSession(try LocalSession(deviceId: UUID(), storeId: DemoSeed.storeId, role: .family, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
        try DemoSeed.install(into: db)
        return db
    }

    /// 像服务器拉取那样放一行进货（2 箱 × 24 罐）和商品的账面版本
    nonisolated static func put(_ db: LocalDB, _ product: UUID, entry: UUID, seq: Int, cost: Int = 10080, ver: Int) throws {
        let e: [String: Any] = ["id": entry.uuidString.lowercased(), "seq": seq, "op_id": UUID().uuidString.lowercased(), "batch_id": NSNull(),
                                "type": "stock_in", "reverses_entry_id": NSNull(), "product_id": product.uuidString.lowercased(),
                                "name_snapshot": "青岛啤酒 500ml", "unit_name": "箱", "pack_qty": 24, "pack_count": 2, "qty_delta": 48,
                                "amount_fen": 2 * cost, "list_amount_fen": 2 * cost, "cogs_fen": 0, "value_delta_fen": 2 * cost,
                                "unit_cost_fen": cost, "device_id": UUID().uuidString.lowercased(),
                                "occurred_at": "2026-11-25T10:00:00.000+08:00", "voided_at": NSNull(), "rev": seq]
        let p: [String: Any] = ["id": product.uuidString.lowercased(), "name": "青岛啤酒 500ml", "base_unit": "罐", "price_fen": 600,
                                "needs_review": false, "track_expiry": false, "image_ver": 0, "archived": false, "rev": seq,
                                "private": ["stock_qty": 48, "stock_value_fen": 2 * cost, "last_cost_fen": cost / 24, "cost_known": true,
                                            "stock_ver": ver, "low_at": NSNull(), "expiry_warn_days": 7, "shelf_life_months": NSNull()]
                                    as [String: Any]]
        let obj: [String: Any] = [
            "results": [], "changes": ["products": [p], "barcodes": [], "removed": [], "entries": [e], "batches": [], "lots": []],
            "cursors": ["catalog": seq, "ledger": seq], "has_more": ["catalog": false, "ledger": false], "total_products": 6,
            "server_time": "2026-11-26T04:00:00.000Z", "epoch": UUID().uuidString, "min_build": 0,
            "device": ["role": "family", "label": "柜台手机", "revoked": false], "store": ["name": "元辉烟酒店"]]
        try db.applySyncResponse(try SyncResponse.decode(try JSONSerialization.data(withJSONObject: obj)), sent: nil)
    }

    private func model(_ db: LocalDB, _ fake: Fake?) throws -> CostEditModel {
        let now = now
        let t = try XCTUnwrap(try db.repriceTarget(beer, now: now))
        return CostEditModel(db: db, product: try XCTUnwrap(try db.product(beer)), target: t, backend: fake?.backend, now: { now })
    }

    private func submit(_ m: CostEditModel, _ yuan: String) async {
        m.cost = YuanInput(yuan)
        m.tapSave(offline: false)
        XCTAssertNotNil(m.asking, m.error ?? "")
        await m.confirm()
    }

    func testAppliedSubmitsOneOpAndResumesSyncOnce() async throws {
        let db = try makeDB(), fake = Fake(), a = UUID()
        try Self.put(db, beer, entry: a, seq: 100, ver: 5)
        let m = try model(db, fake)
        XCTAssertEqual(m.summary, "11月25日 进的货 · 2 箱（共 48 罐）")
        XCTAssertEqual(m.perUnit, "箱")
        await submit(m, "120")
        guard case .done(_, held: false) = m.phase else { return XCTFail("\(m.phase) \(m.error ?? "")") }
        XCTAssertEqual([fake.drains, fake.ops.count, fake.finishes], [1, 1, 0], "交了以后的恢复由 submitOnline 自己做，不再调 finish")
        let p = try XCTUnwrap(fake.ops[0].payload as? RepricePayload)
        XCTAssertEqual(p.targetEntryId, a)
        XCTAssertEqual([p.unitCostFen.raw, p.baseVer], [12000, 5])
    }

    /// 交出去了、回话丢了：说不知道改没改上；同一个价再点 → 同一个 op（id、内容都一样）；这时换一个价 → 新 op
    func testLostReplyResubmitsSameOpAndNewPriceMakesNewOp() async throws {
        let db = try makeDB(), fake = Fake()
        try Self.put(db, beer, entry: UUID(), seq: 100, ver: 5)
        let m = try model(db, fake)
        fake.reply = { n in if n <= 2 { throw URLError(.networkConnectionLost) }; return .applied }
        await submit(m, "120")
        XCTAssertEqual(m.phase, .editing)
        XCTAssertEqual(m.error, "没连上，不知道改没改上。连上网再点一次")
        await submit(m, "120")
        XCTAssertEqual(fake.ops.count, 2)
        XCTAssertEqual(fake.ops[1].id, fake.ops[0].id, "原样重交")
        XCTAssertEqual(fake.ops[1].encoded(), fake.ops[0].encoded())
        // 第二次也丢了，人改成另一个价：是新的一笔
        await submit(m, "121")
        XCTAssertEqual(fake.ops.count, 3)
        XCTAssertNotEqual(fake.ops[2].id, fake.ops[0].id)
        XCTAssertEqual((fake.ops[2].payload as? RepricePayload)?.unitCostFen, Fen(12100))
        guard case .done = m.phase else { return XCTFail("\(m.phase)") }
    }

    /// 排空时发现别的手机又记了账（账面版本变了）：不交，换成现在的给人看，同步恢复一次；再点才交，带新版本
    func testChangedAfterDrainDoesNotSubmit() async throws {
        let db = try makeDB(), fake = Fake(), a = UUID()
        try Self.put(db, beer, entry: a, seq: 100, ver: 5)
        let m = try model(db, fake)
        fake.onDrain = { [beer] in try Self.put(db, beer, entry: a, seq: 100, ver: 6) }
        await submit(m, "120")
        XCTAssertEqual(m.phase, .editing)
        XCTAssertEqual(m.error, "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")
        XCTAssertEqual([fake.drains, fake.ops.count, fake.finishes], [1, 0, 1])
        XCTAssertEqual(m.target.stockVer, 6)
        fake.onDrain = nil
        await submit(m, "120")
        XCTAssertEqual([fake.drains, fake.ops.count, fake.finishes], [2, 1, 1])
        XCTAssertEqual((fake.ops[0].payload as? RepricePayload)?.baseVer, 6)
        guard case .done = m.phase else { return XCTFail("\(m.phase)") }
    }

    /// 排空时又进了一次货：目标卡片换成新的那次，不交
    func testNewerStockInAfterDrainSwitchesTarget() async throws {
        let db = try makeDB(), fake = Fake(), b = UUID()
        try Self.put(db, beer, entry: UUID(), seq: 100, ver: 5)
        let m = try model(db, fake)
        fake.onDrain = { [beer] in try Self.put(db, beer, entry: b, seq: 101, cost: 9600, ver: 6) }
        await submit(m, "120")
        XCTAssertEqual(fake.ops.count, 0)
        XCTAssertEqual(m.target.entryId, b)
        XCTAssertEqual(m.oldCostText, "96.00")
        XCTAssertEqual(fake.finishes, 1)
    }

    /// 传本机的账那一步就断了：什么都没交，说「还没改」；同步没被停过，不调 finish
    func testDrainFailureSubmitsNothing() async throws {
        let db = try makeDB(), fake = Fake()
        try Self.put(db, beer, entry: UUID(), seq: 100, ver: 5)
        let m = try model(db, fake)
        fake.onDrain = { throw URLError(.notConnectedToInternet) }
        await submit(m, "120")
        XCTAssertEqual(m.error, "没连上，还没改。连上网再点一次")
        XCTAssertEqual([fake.ops.count, fake.finishes], [0, 0])
        fake.onDrain = { throw OnlineSubmitError.outboxNotDrained(1) }
        await submit(m, "120")
        XCTAssertEqual(m.error, "还有账没传上去，等传完再改（看看网）")
        XCTAssertEqual(fake.ops.count, 0)
    }

    func testStaleAndRejectedDoNotFinishTwiceAndExplain() async throws {
        let db = try makeDB(), fake = Fake()
        try Self.put(db, beer, entry: UUID(), seq: 100, ver: 5)
        let m = try model(db, fake)
        fake.reply = { n in n == 1 ? .stale(stockQty: 47, stockVer: 6) : .rejected(code: "invalid", reason: "too_old") }
        await submit(m, "120")
        XCTAssertEqual(m.error, "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")
        await submit(m, "120")
        XCTAssertEqual(m.error, "最近 35 天没进过货，进价改不了")
        XCTAssertEqual(fake.ops.count, 2)
        XCTAssertNotEqual(fake.ops[0].id, fake.ops[1].id, "被明确拒过的不重交原来那笔")
        XCTAssertEqual(fake.finishes, 0)
        XCTAssertEqual(m.phase, .editing)
    }

    /// 只检查不发请求的几种：没填、和原来一样、没网、0 元先问（改过数要重新问）
    func testLocalChecks() throws {
        let db = try makeDB(), fake = Fake()
        try Self.put(db, beer, entry: UUID(), seq: 100, ver: 5)
        let m = try model(db, fake)
        m.tapSave(offline: false)
        XCTAssertEqual(m.error, "先填每箱应该是多少钱")
        m.cost = YuanInput("100.80"); m.tapSave(offline: false)
        XCTAssertEqual(m.error, "和原来记的一样，价钱没变")
        m.cost = YuanInput("120"); m.tapSave(offline: true)
        XCTAssertEqual(m.error, "要联网才能改进价，连上网再点")
        XCTAssertNil(m.asking)
        m.cost = YuanInput("0"); m.tapSave(offline: false)
        XCTAssertTrue(m.zeroAsk); XCTAssertNil(m.asking)
        m.acceptZero(offline: false)
        XCTAssertEqual(m.asking?.fen, 0)
        m.cancelAsk()
        m.cost = YuanInput("5"); m.cost = YuanInput("0"); m.tapSave(offline: false)
        XCTAssertTrue(m.zeroAsk, "改过数以后 0 元要重新问")
        XCTAssertTrue(CostEditModel.farOff(old: 10080, new: 30240)); XCTAssertTrue(CostEditModel.farOff(old: 10080, new: 3360))
        XCTAssertFalse(CostEditModel.farOff(old: 10080, new: 12000)); XCTAssertFalse(CostEditModel.farOff(old: 0, new: 500))
        XCTAssertEqual(fake.drains, 0)
        let none = try model(db, nil)
        none.cost = YuanInput("120"); none.tapSave(offline: false)
        XCTAssertEqual(none.error, "要联网才能改进价，连上网再点")
    }
}
