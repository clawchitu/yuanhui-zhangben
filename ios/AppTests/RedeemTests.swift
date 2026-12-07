import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// H10 换购：面板的输入规则、满 ¥100 先问、记账和首页「刚记的」、记的账混排和撤销、待传的那一行。
@MainActor
final class RedeemTests: XCTestCase {
    static let now = Date(timeIntervalSince1970: 1_795_088_880)   // 2026-11-19 19:48 上海
    let defaults = UserDefaults(suiteName: "RedeemTests")!

    override func setUp() { defaults.removePersistentDomain(forName: "RedeemTests") }

    func db(_ role: Role, args: [String] = ["-uiRecords"]) throws -> LocalDB {
        let db = try LocalDB.inMemory()
        let s = try LocalSession(deviceId: UIFixture.demoDeviceId(role), storeId: DemoSeed.storeId, role: role, tokenRef: "t",
                                 storeName: "元辉烟酒店", deviceLabel: role == .cashier ? "小王的手机" : "柜台手机")
        try db.beginSession(s)
        try DemoSeed.install(into: db)
        XCTAssertTrue(try UIFixture.installRecords(into: db, session: s, args: args))
        return db
    }

    private func type(_ m: RedeemModel, _ keys: String) {
        for ch in keys {
            if ch == "." { m.key(.dot) } else if ch == "<" { m.key(.delete) } else { m.key(.digit(ch.wholeNumberValue!)) }
        }
    }

    func testInputRules() throws {
        let m = RedeemModel(db: try db(.family), clock: { Self.now })
        XCTAssertFalse(m.canSubmit, "空的不能记")
        XCTAssertEqual(m.submitTitle, "记一笔")
        type(m, "0")
        XCTAssertFalse(m.canSubmit, "0 元不能记")
        type(m, "0")
        XCTAssertEqual(m.text, "0", "不攒前导 0")
        type(m, "<.5")
        XCTAssertEqual(m.text, "0.5")
        XCTAssertEqual(m.fen, 50)
        XCTAssertEqual(m.submitTitle, "记一笔 ¥0.50")
        type(m, ".99")
        XCTAssertEqual(m.text, "0.59", "只有一个小数点，小数最多两位")
        m.quick(8)
        XCTAssertEqual(m.fen, 800)
        XCTAssertTrue(m.isQuick(8))
        m.quick(15)
        XCTAssertEqual(m.fen, 1500, "快捷键是替换，不是累加")
        XCTAssertFalse(m.isQuick(8))
        type(m, "<<98765")
        XCTAssertEqual(m.text, "9876", "整数位最多 4 位")
        type(m, ".999")
        XCTAssertEqual(m.fen, 987_699, "最大 ¥9999.99 以内")
    }

    /// 输入的字 → 整数分，不经浮点
    func testParseFen() {
        let cases: [(String, Int64?)] = [("8", 800), ("8.", 800), ("2.5", 250), ("2.50", 250), ("0.05", 5), ("0.5", 50), ("15", 1500),
                                         ("9999.99", 999_999), ("0", 0), ("0.00", 0), ("", nil), (".", nil), (".5", nil),
                                         ("12345", nil), ("1.234", nil), ("1.2.3", nil), ("-1", nil), ("1a", nil), ("１", nil)]
        for (text, fen) in cases { XCTAssertEqual(RedeemModel.parseFen(text), fen, "「\(text)」") }
    }

    func testAsksFromHundredAndRecords() throws {
        let db = try db(.family, args: ["-uiRecords", "none"])
        let m = RedeemModel(db: db, clock: { Self.now })
        type(m, "99.99")
        let r = try XCTUnwrap(m.submit(), "不到 ¥100 直接记")
        XCTAssertFalse(m.confirming)
        XCTAssertEqual(r.amountFen, 9999)
        XCTAssertEqual(r.time, "19:48")

        let m2 = RedeemModel(db: db, clock: { Self.now })
        type(m2, "100")
        XCTAssertNil(m2.submit(), "满 ¥100 先问")
        XCTAssertTrue(m2.confirming)
        XCTAssertEqual(m2.confirmTitle, "换购 ¥100.00，确定吗？")
        XCTAssertEqual(try db.redeems(on: LocalDB.shanghaiDay(Self.now)).count, 1, "问的时候还没记")
        XCTAssertEqual(try XCTUnwrap(m2.confirm()).amountFen, 10_000)
        XCTAssertFalse(m2.confirming)
        XCTAssertEqual(try db.redeems(on: LocalDB.shanghaiDay(Self.now)).map(\.amountFen), [10_000, 9999])
        XCTAssertEqual(try db.pendingOps().count, 2, "两笔都进了待传队列（断网照常）")
    }

    /// 连点两下「记一笔」/「记上」：一块面板只记一笔（#100 Opus 建议 1）
    func testSubmitTwiceRecordsOnce() throws {
        let db = try db(.family, args: ["-uiRecords", "none"])
        let m = RedeemModel(db: db, clock: { Self.now })
        m.quick(8)
        XCTAssertNotNil(m.submit())
        XCTAssertNil(m.submit(), "第二下不再记")
        XCTAssertFalse(m.canSubmit)
        let m2 = RedeemModel(db: db, clock: { Self.now })
        type(m2, "150")
        XCTAssertNil(m2.submit())
        XCTAssertNotNil(m2.confirm())
        XCTAssertNil(m2.confirm(), "「记上」第二下不再记")
        XCTAssertNil(m2.submit())
        XCTAssertEqual(try db.redeems(on: LocalDB.shanghaiDay(Self.now)).map(\.amountFen).sorted(), [800, 15_000])
        XCTAssertEqual(try db.pendingOps().count, 2)
    }

    /// 快捷键填的数，接着按数字是换掉不是接上（「8 元」再按 5 是 ¥5.00，不是 ¥85.00，#100 Opus 建议 3）；
    /// 按小数点、删除是在这个数上改；自己打的数照常往后接
    func testDigitAfterQuickKeyReplaces() throws {
        let m = RedeemModel(db: try db(.family, args: ["-uiRecords", "none"]), clock: { Self.now })
        m.quick(8); type(m, "5")
        XCTAssertEqual(m.fen, 500)
        type(m, "2")
        XCTAssertEqual(m.fen, 5200, "自己打的接着往后")
        m.quick(15); type(m, ".5")
        XCTAssertEqual(m.fen, 1550, "小数点接在快捷键的数后面")
        m.quick(15); type(m, "<")
        XCTAssertEqual(m.fen, 100, "删除是删掉最后一位")
        type(m, "2")
        XCTAssertEqual(m.fen, 1200)
        m.quick(8); m.quick(15)
        XCTAssertEqual(m.fen, 1500)
    }

    /// 本地库写不进去：一句话提示，不闪退，数还在
    func testSaveFailureShowsMessage() throws {
        let db = try LocalDB.inMemory()   // 没有会话，记不了
        let m = RedeemModel(db: db, clock: { Self.now })
        m.quick(8)
        XCTAssertNil(m.submit())
        XCTAssertTrue(try XCTUnwrap(m.error).hasPrefix("没记上，再按一次试试"), m.error ?? "")
        XCTAssertEqual(m.fen, 800)
        m.key(.digit(1))
        XCTAssertNil(m.error, "接着按键提示就收")
    }

    func testHomeRecentAndRecordsMixAndUndo() throws {
        let db = try db(.family, args: ["-uiRecords", "-uiRedeemSeed"])
        let app = AppModel(db: db, session: try XCTUnwrap(try db.currentSession()), figures: HomeFigures(), today: Self.now,
                           defaults: defaults, fixedNow: Self.now)
        app.liveRecent = true
        app.refreshRecent()
        XCTAssertEqual(app.figures.lastRecord?.kind, "卖出", "19:32 的卖出比 19:20 的换购新")

        let m = RecordsModel(db: db, cashier: false, clock: { Self.now })
        m.onChange = { app.refreshRecent() }
        XCTAssertEqual(m.items.map(\.kindText), ["卖出", "换购", "过期扔掉", "换购", "进货"])
        XCTAssertEqual(m.items.map(\.time), ["19:32", "19:20", "18:55", "18:30", "18:10"])
        XCTAssertEqual(m.items.map(\.voided), [false, false, false, true, false])
        XCTAssertEqual(m.cards.count, 3)

        let r = try db.recordRedeem(amountFen: Fen(1500), at: Self.now)
        app.refreshRecent()
        XCTAssertEqual(app.figures.lastRecord, .init(time: "19:48", kind: "换购", itemCount: nil, amountFen: 1500), "换购没有「N 样」")
        m.openLatestUndo()
        XCTAssertEqual(m.undoRedeem?.id, r.id, "「记错了」对着最近这笔换购开 08")
        XCTAssertNil(m.undoCard)
        XCTAssertEqual(RecordsModel.undoSubtitle(r), "19:48 柜台手机记的换购，收了 ¥15.00")
        m.undo(r.voidTarget)
        XCTAssertNil(m.undoRedeem)
        XCTAssertEqual(m.notice, "撤销了")
        XCTAssertEqual(m.items.first?.voided, true)
        XCTAssertEqual(app.figures.lastRecord?.kind, "卖出", "撤掉的不再是「刚记的」")
    }

    /// 收银员：本机今天的能撤；昨天的（就算是本机）不能
    func testCashierUndoOnlyOwnToday() throws {
        let db = try db(.cashier)
        let today = try db.recordRedeem(amountFen: Fen(500), at: Self.now)
        let yesterday = try db.recordRedeem(amountFen: Fen(500), at: Self.now.addingTimeInterval(-86_400))
        let m = RecordsModel(db: db, cashier: true, clock: { Self.now })
        XCTAssertTrue(m.canUndo(today))
        XCTAssertFalse(m.canUndo(yesterday))
        XCTAssertEqual(m.items.first?.kindText, "换购")
        XCTAssertFalse(m.items.contains { $0.id == yesterday.id.uuidString }, "昨天的不列")
    }

    func testPendingRowText() {
        let e = PendingEntry(id: 1, occurredAt: Self.now, type: .redeem, names: [], quantity: nil, unitName: nil, amountFen: 800,
                             priceOnlyEdit: false)
        XCTAssertEqual(PendingModel.rowText(e, now: Self.now), "19:48 换购 ¥8.00")
    }
}
