import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// H05（T40，黄总 11/28 反馈第 1 项）：22 改商品页「平均进价」没填时点开「补进价」。
/// 走 22b 同一条联网提交路径（`ReviewProductModel`，`purpose: .costFill`）交 `product_review_complete`。
@MainActor
final class CostFillTests: XCTestCase {
    let beer = UUID(uuidString: "5EED0000-0000-4000-8000-000000000202")!, water = UUID(uuidString: "5EED0000-0000-4000-8000-000000000206")!

    private func makeDB(_ role: Role = .family) throws -> LocalDB {
        let db = try LocalDB.inMemory()
        try db.beginSession(try LocalSession(deviceId: UUID(), storeId: DemoSeed.storeId, role: role, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
        try DemoSeed.install(into: db)
        return db
    }

    /// 像服务器拉取那样放一个商品：进价未知（或已知 `cost`）、管保质期（提前 5 天、保质期 6 个月）
    nonisolated static func put(_ db: LocalDB, _ id: UUID, stock: Int64, ver: Int64, cost: Int64? = nil, needsReview: Bool = false) throws {
        let p: [String: Any] = ["id": id.uuidString.lowercased(), "name": "雪碧 500ml", "base_unit": "瓶", "price_fen": 300,
                                "needs_review": needsReview, "track_expiry": true, "image_ver": 0, "archived": false, "rev": 60,
                                "private": ["stock_qty": stock, "stock_value_fen": cost.map { max(0, stock) * $0 } ?? 0,
                                            "last_cost_fen": cost.map { $0 as Any } ?? NSNull(), "cost_known": cost != nil,
                                            "stock_ver": ver, "low_at": 2, "expiry_warn_days": 5, "shelf_life_months": 6]
                                    as [String: Any]]
        let obj: [String: Any] = [
            "results": [], "changes": ["products": [p], "barcodes": [], "removed": [], "entries": [], "batches": [], "lots": []],
            "cursors": ["catalog": 61, "ledger": 0], "has_more": ["catalog": false, "ledger": false], "total_products": 7,
            "server_time": "2026-11-28T10:00:00.000Z", "epoch": UUID().uuidString, "min_build": 0,
            "device": ["role": "family", "label": "柜台手机", "revoked": false], "store": ["name": "元辉烟酒店", "low_stock_default": 3]]
        try db.applySyncResponse(try SyncResponse.decode(try JSONSerialization.data(withJSONObject: obj)), sent: nil)
    }

    private func sprite(_ db: LocalDB, stock: Int64 = 7, ver: Int64 = 3) throws -> UUID {
        let id = UUID()
        try Self.put(db, id, stock: stock, ver: ver)
        return id
    }

    private func fill(_ db: LocalDB, _ id: UUID, _ backend: ReviewBackend?) throws -> ReviewProductModel {
        ReviewProductModel(db: db, detail: try XCTUnwrap(try db.productDetail(id)), backend: backend, purpose: .costFill)
    }

    private func edit(_ db: LocalDB, _ id: UUID) throws -> EditProductModel {
        EditProductModel(db: db, detail: try XCTUnwrap(try db.productDetail(id)), storeLowDefault: 3)
    }

    // MARK: 入口

    /// 进价未知才出「点这里填进价」；进价已知照旧只读；收银员手机上没有进价数据（`private` 为空），不出
    func testEntryOnlyWhenCostUnknown() throws {
        let db = try makeDB()
        XCTAssertFalse(try edit(db, beer).canFillCost, "青岛进价已知：只读")
        XCTAssertEqual(try edit(db, beer).averageCostText, "4.20")
        XCTAssertTrue(try edit(db, water).canFillCost, "农夫山泉没进价")
        XCTAssertTrue(try edit(db, try sprite(db)).canFillCost)
        let known = UUID()
        try Self.put(db, known, stock: 3, ver: 2, cost: 0)
        XCTAssertFalse(try edit(db, known).canFillCost, "明确填了 0 也是已知（§5.2 只看 cost_known）")

        let cashier = try makeDB(.cashier)
        let d = try XCTUnwrap(try cashier.productDetail(water))
        XCTAssertNil(d.private, "收银员不下发进价")
        XCTAssertFalse(EditProductModel(db: cashier, detail: d, storeLowDefault: 3).canFillCost)
    }

    /// 「现在店里有几瓶」默认账上的数（不截断）；负库存按 0 起；键盘只认数字，最多 7 位（§5.0 的 9,999,999）
    func testDefaultCountIsBookQty() throws {
        let db = try makeDB()
        XCTAssertEqual(try fill(db, try sprite(db, stock: 7), nil).counted, 7)
        XCTAssertEqual(try fill(db, water, nil).counted, 0, "农夫山泉账上 −2：从 0 起")
        XCTAssertEqual(ReviewProductModel.defaultCounted(nil), 0)
        XCTAssertEqual(ReviewProductModel.defaultCounted(123_456), 123_456, "账上多少就是多少，不截")
        XCTAssertEqual(ReviewProductModel.maxCounted, 9_999_999)
        let m = try fill(db, water, nil)
        m.countedText = "12a"
        XCTAssertEqual(m.counted, 12)
        m.countedText = ""
        XCTAssertEqual(m.counted, 0)
        m.countedText = "123456"
        XCTAssertEqual(m.counted, 123_456, "6 位照收")
        m.countedText = "9999999"
        XCTAssertEqual(m.counted, 9_999_999)
        m.countedText = "123456789"
        XCTAssertEqual(m.counted, 1_234_567, "键盘最多 7 位")
    }

    /// PR #86 必须修 1：账上 12000 瓶，只填进价就存 → 交的 counted_qty 是 12000，不是 9999（截了会把库存改小）
    func testLargeBookQtyNotTruncated() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 12000, ver: 3)
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, id, fake.backend)
        XCTAssertEqual(m.counted, 12000)
        XCTAssertEqual(m.countedText, "12000")
        m.cost = YuanInput("1")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .done)
        XCTAssertEqual(fake.submitted.first?.countedQty, 12000)
        XCTAssertEqual(fake.submitted.first?.baseQty, 12000)
    }

    /// 同上，22b 待确认补全：默认数量也不截（主干原来就不截）
    func testReviewLargeBookQtyNotTruncated() async throws {
        let db = try makeDB()
        let id = UUID()
        try Self.put(db, id, stock: 12000, ver: 4, needsReview: true)
        let fake = S25Tests.FakeBackend()
        let m = ReviewProductModel(db: db, detail: try XCTUnwrap(try db.productDetail(id)), backend: fake.backend)
        XCTAssertEqual(m.purpose, .review)
        XCTAssertEqual(m.counted, 12000)
        m.cost = YuanInput("1")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .done)
        XCTAssertEqual(fake.submitted.first?.countedQty, 12000)
    }

    // MARK: 提交

    /// 交的 op：`product_review_complete`，进价 1250、数量、`base_ver` = 账面版本、`base_qty`；不带保质期设置（服务器没带的不动）；
    /// 名称、卖价、条码一样都不排；先排空再交
    func testSubmitPayloadKeepsExpirySettings() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 7, ver: 3)
        final class Ops: @unchecked Sendable { var list: [Op] = [] }
        let ops = Ops()
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, id, ReviewBackend(drain: fake.backend.drain,
                                               submit: { op in ops.list.append(op); return try await fake.backend.submit(op) },
                                               finish: fake.backend.finish))
        await m.confirm(offline: false)
        XCTAssertEqual(m.error, "先填每瓶进价多少钱（真是白拿的填 0）")
        XCTAssertEqual(fake.drains, 0)
        m.cost = YuanInput("12.50")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .done)
        XCTAssertEqual(fake.drains, 1, "交之前先把本机的账传完")
        let p = try XCTUnwrap(fake.submitted.first)
        XCTAssertEqual(p.productId, id)
        XCTAssertEqual(p.unitCostFen, Fen(1250))
        XCTAssertEqual(p.countedQty, 7)
        XCTAssertEqual(p.baseVer, 3)
        XCTAssertEqual(p.baseQty, 7)
        XCTAssertNil(p.expiry, "补进价不碰保质期设置")
        XCTAssertNil(p.expiryDate)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(ops.list.first).encoded()) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "product_review_complete")
        let payload = try XCTUnwrap(json["payload"] as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["entry_id", "product_id", "unit_cost_fen", "counted_qty", "base_ver", "base_qty"])
        XCTAssertEqual(payload["unit_cost_fen"] as? Int, 1250)
        XCTAssertTrue(try db.pendingOps().isEmpty, "不排 product_edit / barcode_link")
        XCTAssertEqual(fake.finishes, 0, "交了：由 submit 让同步接着跑")
    }

    /// 改了数量照交改过的；进价 0 先问一句，确认后照交 0
    func testZeroCostAsksFirstAndCountChange() async throws {
        let db = try makeDB()
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, water, fake.backend)
        m.cost = YuanInput("0")
        m.counted = 4
        await m.confirm(offline: false)
        XCTAssertEqual(m.confirmZero, .cost)
        XCTAssertEqual(fake.drains, 0, "没确认什么都不发")
        m.cancelZero()
        XCTAssertNil(m.confirmZero)
        await m.confirm(offline: false)
        XCTAssertEqual(m.confirmZero, .cost, "取消后再按还要问")
        m.acceptZero()
        await m.confirm(offline: false)
        XCTAssertEqual(fake.submitted.first?.unitCostFen, Fen(0), "明确为 0 照交")
        XCTAssertEqual(fake.submitted.first?.countedQty, 4)
        XCTAssertEqual(fake.submitted.first?.baseVer, 1)
        XCTAssertEqual(fake.submitted.first?.baseQty, -2)
        XCTAssertEqual(m.phase, .done)
    }

    /// stale：「账上现在是 N 瓶，你数的还对吗」，确认后带服务器的新版本重交（新的 entry_id）；「再数一下」回到页面
    func testStaleThenConfirm() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 7, ver: 3)
        let fake = S25Tests.FakeBackend()
        fake.outcomes = [.stale(stockQty: 5, stockVer: 6), .stale(stockQty: 4, stockVer: 7)]
        let m = try fill(db, id, fake.backend)
        m.cost = YuanInput("12.5")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .stale(stockQty: 5, stockVer: 6))
        m.recount()
        XCTAssertEqual(m.phase, .editing)
        m.counted = 5
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .stale(stockQty: 4, stockVer: 7), "重按又交了一次（排空后页面上的版本还是 3）")
        await m.confirmStale()
        XCTAssertEqual(fake.submitted.count, 3)
        XCTAssertEqual(fake.submitted[2].baseVer, 7)
        XCTAssertEqual(fake.submitted[2].baseQty, 4)
        XCTAssertEqual(fake.submitted[2].countedQty, 5)
        XCTAssertEqual(Set(fake.submitted.map(\.entryId)).count, 3)
        XCTAssertEqual(m.phase, .done)
    }

    /// 排空拉到别的手机的新账（版本变了）：不拿新版本直接交，先问
    func testDrainPullsNewVersionAsksAgain() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 7, ver: 3)
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, id, ReviewBackend(drain: { fake.drains += 1; try Self.put(db, id, stock: 6, ver: 4) },
                                               submit: fake.backend.submit, finish: fake.backend.finish))
        m.cost = YuanInput("12.5")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .stale(stockQty: 6, stockVer: 4))
        XCTAssertTrue(fake.submitted.isEmpty)
        XCTAssertEqual(fake.finishes, 1)
        await m.confirmStale()
        XCTAssertEqual(fake.submitted.first?.baseVer, 4)
        XCTAssertEqual(m.phase, .done)
    }

    /// 交之前别的手机已经补了进价：排空拉下来进价已知 → 不交，告诉人现在的平均进价；定时同步接着跑
    func testAlreadyFilledByAnotherPhone() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 7, ver: 3)
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, id, ReviewBackend(drain: { fake.drains += 1; try Self.put(db, id, stock: 7, ver: 4, cost: 1200) },
                                               submit: fake.backend.submit, finish: fake.backend.finish))
        m.cost = YuanInput("12.5")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .alreadyFilled(averageCost: "12.00"))
        XCTAssertTrue(fake.submitted.isEmpty, "不再交第二次")
        XCTAssertEqual(fake.finishes, 1)
        await m.confirm(offline: false)
        XCTAssertEqual(fake.drains, 1, "这一页不再发请求")
    }

    /// 没网（或没有网络服务）：一个请求都不发，提示要联网；排空失败提示没连上
    func testOfflineAndNetworkError() async throws {
        let db = try makeDB()
        let id = try sprite(db)
        let fake = S25Tests.FakeBackend()
        let m = try fill(db, id, fake.backend)
        m.cost = YuanInput("12.5")
        await m.confirm(offline: true)
        XCTAssertEqual(m.error, "要联网才能补进价，连上网再点")
        XCTAssertEqual(fake.drains, 0)
        let none = try fill(db, id, nil)
        none.cost = YuanInput("12.5")
        await none.confirm(offline: false)
        XCTAssertEqual(none.error, "要联网才能补进价，连上网再点")
        fake.drainError = URLError(.notConnectedToInternet)
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .editing)
        XCTAssertEqual(m.error, "没连上，没补进价。连上网再点一次")
        fake.drainError = OnlineSubmitError.outboxNotDrained(1)
        await m.confirm(offline: false)
        XCTAssertEqual(m.error, "还有账没传上去，等传完再补进价（看看网）")
        XCTAssertTrue(fake.submitted.isEmpty)
        fake.drainError = nil
        fake.outcomes = [.rejected(code: "forbidden")]
        await m.confirm(offline: false)
        XCTAssertEqual(m.error, "这台手机不能补进价")
    }

    /// 22b 原来的行为不变：补全模式下排空后已经不是待确认就不交（即使进价还不知道）
    func testReviewModeUnchanged() async throws {
        let db = try makeDB()
        let id = UUID()
        try Self.put(db, id, stock: 3, ver: 4, needsReview: true)
        let fake = S25Tests.FakeBackend()
        let m = ReviewProductModel(db: db, detail: try XCTUnwrap(try db.productDetail(id)), backend: ReviewBackend(
            drain: { fake.drains += 1; try Self.put(db, id, stock: 3, ver: 5) }, submit: fake.backend.submit, finish: fake.backend.finish))
        XCTAssertEqual(m.purpose, .review)
        m.cost = YuanInput("3.2")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .done)
        XCTAssertTrue(fake.submitted.isEmpty)
        // 补全照旧带保质期设置
        let id2 = UUID()
        try Self.put(db, id2, stock: 3, ver: 4, needsReview: true)
        let m2 = ReviewProductModel(db: db, detail: try XCTUnwrap(try db.productDetail(id2)), backend: fake.backend)
        m2.cost = YuanInput("3.2")
        await m2.confirm(offline: false)
        XCTAssertEqual(fake.submitted.first?.expiry?.trackExpiry, true)
        XCTAssertEqual(fake.submitted.first?.expiry?.shelfLifeMonths, 6)
    }

    /// 存好后（夹具通道像服务器的拉取那样把商品改成进价已知）：22 的平均进价是新值、入口没了，保质期设置没变；11「没进价」少一样
    func testAfterSaveEditShowsNewCostAndNoCostListShrinks() async throws {
        let db = try makeDB()
        let id = try sprite(db, stock: 7, ver: 3)
        let list = ProductsModel(db: db)
        let today = try CalendarDate("2026-11-28")
        await list.reload(today: today)
        let before = list.counts.noCost
        XCTAssertTrue(list.items.contains { $0.id == id && $0.matches(.noCost) })
        let e = try edit(db, id)
        let m = try fill(db, id, ReviewBackend.fixture(outcome: "applied", db: db))
        m.cost = YuanInput("12.5")
        await m.confirm(offline: false)
        XCTAssertEqual(m.phase, .done)
        await e.reloadDetail()
        XCTAssertFalse(e.canFillCost)
        XCTAssertEqual(e.averageCostText, "12.50")
        XCTAssertEqual(e.detail.private?.stockQty, 7)
        XCTAssertEqual(e.detail.private?.shelfLifeMonths, 6)
        XCTAssertEqual(e.detail.private?.expiryWarnDays, 5)
        XCTAssertEqual(e.detail.private?.lowAt, 2)
        XCTAssertTrue(e.detail.product.trackExpiry)
        await list.reload(today: today)
        XCTAssertEqual(list.counts.noCost, before - 1)
        XCTAssertFalse(list.items.contains { $0.id == id && $0.matches(.noCost) })
    }
}
