import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// S16 卖出页的状态和动作（不碰界面）：扫码进购物篮、同码合并、步进器减到 0 删除、抹零后改篮子恢复原价、
/// 记账写批次和 outbox、空篮 / 连点不多记、没登记的码出黄条、提示音结果。
@MainActor
final class SellModelTests: XCTestCase {
    static let beer = "6901035600016", beerCase = "6901035600023", erguotou = "6901234500011", noodle = "6902514300011"

    private func makeDB() throws -> LocalDB {
        let db = try LocalDB.inMemory()
        try db.beginSession(try LocalSession(deviceId: UUID(), storeId: DemoSeed.storeId, role: .family, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
        try DemoSeed.install(into: db)
        return db
    }

    private func makeModel() throws -> SellModel { SellModel(db: try makeDB()) }

    @discardableResult
    private func scan(_ m: SellModel, _ code: String, _ source: ScanSource = .gun) -> ScanOutcome {
        m.handle(Scan(code: code, source: source))
    }

    func testThreeCodesThenCommitWritesOneBatchWithThreeLinesAndOneSaleBatchOp() throws {
        let m = try makeModel()
        let before = try m.db.allOutbox().filter { $0.type == .saleBatch }.count
        for c in [Self.beer, Self.beer, Self.beer, Self.beer, Self.erguotou, Self.noodle] { XCTAssertEqual(scan(m, c), .known) }
        XCTAssertEqual(m.basket.lines.count, 3)
        XCTAssertEqual(m.itemCount, 6)
        XCTAssertEqual(m.listTotalFen, 5350, "稿子 03：¥53.50")
        XCTAssertTrue(m.commit())
        let sales = try m.db.entries().filter { $0.type == .sale }
        XCTAssertEqual(sales.count, 3)
        XCTAssertEqual(Set(sales.compactMap(\.batchId)).count, 1, "三行同一个批次")
        XCTAssertEqual(sales.reduce(0) { $0 + $1.amountFen.raw }, 5350)
        XCTAssertEqual(try m.db.allOutbox().filter { $0.type == .saleBatch }.count, before + 1, "outbox 多一条 sale_batch")
        XCTAssertEqual(m.done?.paidFen, 5350)
        XCTAssertEqual(m.done?.kinds, 3)
        XCTAssertEqual(m.done?.items, 6)
        XCTAssertTrue(m.basket.isEmpty, "记完清空，停在卖出页")
        XCTAssertEqual(m.pendingCount, try m.db.pendingOps().count)
    }

    func testSameCodeTwiceIsQuantityTwoAndFocusIsTheLastScanned() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        scan(m, Self.erguotou)
        XCTAssertEqual(m.focusLine?.barcode, Self.erguotou)
        scan(m, Self.beer)
        XCTAssertEqual(m.basket.lines.count, 2)
        XCTAssertEqual(m.focusLine?.barcode, Self.beer, "再扫一次的那一行回到价签")
        XCTAssertEqual(m.focusLine?.packCount, 2)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.beer, Self.erguotou])
    }

    func testCaseCodeIsASeparateLineFromTheSingleCan() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        scan(m, Self.beerCase)
        XCTAssertEqual(m.basket.lines.count, 2, "§14 S12-2：换算数量不同分行")
        XCTAssertEqual(m.itemCount, 2)
        XCTAssertEqual(m.listTotalFen, 600 + 13200)
    }

    func testStepperDownToZeroRemovesTheLine() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        scan(m, Self.erguotou)
        let id = try XCTUnwrap(m.focusLine?.id)
        m.setCount(lineId: id, 3)
        XCTAssertEqual(m.focusLine?.packCount, 3)
        m.setCount(lineId: id, 0)
        XCTAssertEqual(m.basket.lines.map(\.barcode), [Self.beer])
        XCTAssertEqual(m.focusLine?.barcode, Self.beer, "最上面那一行删了，下一行顶上来")
        m.setCount(lineId: try XCTUnwrap(m.focusLine?.id), 0)
        XCTAssertTrue(m.basket.isEmpty)
        XCTAssertFalse(m.canCommit)
    }

    // MARK: H03 整单清单（黄总 11/28）

    /// 显示顺序：最新扫的在最上面；再扫已有的那一行 +1 并移到最上面，别的行相对顺序不变；改件数不挪位置
    func testDisplayOrderNewestFirstAndRescanMovesToTop() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.noodle, Self.erguotou, Self.beer], "新的在上")
        XCTAssertEqual(m.focusLine?.barcode, Self.noodle)
        scan(m, Self.beer)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.beer, Self.noodle, Self.erguotou], "重扫的移到最上面")
        XCTAssertEqual(m.focusLine?.packCount, 2)
        XCTAssertEqual(m.basket.lines.count, 3, "还是三行，没多一行")
        let ergId = try XCTUnwrap(m.displayLines.last?.id)
        m.setCount(lineId: ergId, 4)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.beer, Self.noodle, Self.erguotou], "改件数不挪")
        scan(m, Self.beerCase)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.beerCase, Self.beer, Self.noodle, Self.erguotou])
        XCTAssertEqual(m.scanSeq, 5, "每扫进一件都加一（清单滚回顶）")
    }

    /// 点「删」删掉一行：合计跟着变；删最上面那一行时下一行顶上来高亮
    func testRemoveLine() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
        let erg = try XCTUnwrap(m.displayLines[1])
        m.remove(lineId: erg.id)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.noodle, Self.beer])
        XCTAssertEqual(m.listTotalFen, 600 + 450)
        XCTAssertEqual(m.itemCount, 2)
        m.remove(lineId: try XCTUnwrap(m.focusLine?.id))
        XCTAssertEqual(m.focusLine?.barcode, Self.beer, "最上面那一行删了，下一行顶上来")
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.beer])
        m.remove(lineId: erg.id)
        XCTAssertEqual(m.displayLines.count, 1, "已经删掉的行再删一次什么也不做")
        XCTAssertNil(m.notice)
    }

    /// 抹过零再删一行：和改件数同一套规则，抹的零作废、回到按原价收、出「抹的零取消了」黄条（§14 S16-1）
    func testRemoveLineClearsDiscount() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.beer, Self.beer, Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
        try m.setPaid(5300)
        XCTAssertEqual(m.discountFen, 50)
        m.remove(lineId: try XCTUnwrap(m.displayLines.first { $0.barcode == Self.noodle }?.id))
        XCTAssertNil(m.discountFen, "删一行：抹零作废")
        XCTAssertEqual(m.paidTotalFen, 5350 - 450)
        XCTAssertEqual(m.notice, .paidCleared)
    }

    /// 一行一行删到空篮：回到空篮，记账、抹零都不可用，再扫照常从头排
    func testRemoveAllLinesEmptiesTheBasket() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.erguotou] { scan(m, c) }
        try m.setPaid(3000)
        for l in m.displayLines { m.remove(lineId: l.id) }
        XCTAssertTrue(m.basket.isEmpty)
        XCTAssertTrue(m.displayLines.isEmpty)
        XCTAssertNil(m.focusLine)
        XCTAssertNil(m.basket.paidOverrideFen, "空篮不留抹零")
        XCTAssertFalse(m.canCommit)
        XCTAssertFalse(m.canChangePaid)
        XCTAssertEqual(m.order, [])
        scan(m, Self.noodle)
        XCTAssertEqual(m.displayLines.map(\.barcode), [Self.noodle])
    }

    func testEmptyBasketCannotCommitOrChangePaid() throws {
        let m = try makeModel()
        XCTAssertFalse(m.canCommit)
        XCTAssertFalse(m.canChangePaid)
        XCTAssertFalse(m.commit())
        XCTAssertTrue(try m.db.entries().filter { $0.type == .sale }.isEmpty)
    }

    func testCommitTwiceInARowRecordsOnlyOneSale() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        XCTAssertTrue(m.commit())
        XCTAssertFalse(m.commit(), "第二下篮子已空，不再记")
        XCTAssertEqual(m.commitCount, 1)
        XCTAssertEqual(Set(try m.db.entries().filter { $0.type == .sale }.compactMap(\.batchId)).count, 1)
    }

    /// §14 带过来的（S12 PR #7 裁定）：抹零后改购物篮，已填的实收清掉，回到按原价收
    func testChangingTheBasketAfterDiscountClearsThePaidAmount() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.beer, Self.beer, Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
        try m.setPaid(5300)
        XCTAssertEqual(m.paidTotalFen, 5300)
        XCTAssertEqual(m.discountFen, 50, "03b：优惠 ¥0.50")
        scan(m, Self.noodle)
        XCTAssertNil(m.discountFen, "再扫码：抹零作废")
        XCTAssertEqual(m.paidTotalFen, 5800)

        try m.setPaid(5700)
        XCTAssertEqual(m.discountFen, 100)
        m.setCount(lineId: try XCTUnwrap(m.focusLine?.id), 1)
        XCTAssertNil(m.discountFen, "改数量：抹零作废")
        XCTAssertEqual(m.paidTotalFen, m.listTotalFen)
    }

    func testDiscountedCommitRecordsThePaidAmount() throws {
        let m = try makeModel()
        for c in [Self.beer, Self.beer, Self.beer, Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
        try m.setPaid(5300)
        XCTAssertTrue(m.commit())
        let sales = try m.db.entries().filter { $0.type == .sale }
        XCTAssertEqual(sales.reduce(0) { $0 + $1.amountFen.raw }, 5300)
        XCTAssertEqual(sales.reduce(0) { $0 + $1.listAmountFen.raw }, 5350)
        XCTAssertEqual(m.done?.paidFen, 5300, "03d 黑卡是实收")
    }

    func testUnknownCodeShowsNoticeAndPlaysTheLowTone() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        XCTAssertEqual(scan(m, "6900000000000"), .unknown)
        XCTAssertEqual(m.notice, .unknownBarcode("6900000000000"))
        XCTAssertEqual(m.basket.lines.count, 1, "篮子不变")
        XCTAssertEqual(scan(m, Self.beer), .known)
        XCTAssertNil(m.notice, "下一次扫码黄条消失")
    }

    func testNotAcceptingReturnsIgnoredAndLeavesTheBasketAlone() throws {
        let m = try makeModel()
        m.accepting = false
        XCTAssertEqual(scan(m, Self.beer), .ignored)
        XCTAssertTrue(m.basket.isEmpty)
        m.accepting = true
        XCTAssertEqual(scan(m, Self.beer), .known)
    }

    func testNextScanReplacesTheDoneCard() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        m.commit()
        let done = try XCTUnwrap(m.done)
        scan(m, Self.noodle)
        XCTAssertNil(m.done)
        m.dismissDone(done.id)
        XCTAssertNil(m.done)
    }

    func testArchivedProductStillSellsAndIsMarked() throws {
        let db = try makeDB()
        let p = try Product(id: UUID(), name: "旧包装饼干", baseUnit: "包", priceFen: Fen(350), archived: true)
        try db.applyBaseline(CatalogBaseline(products: [p], barcodes: [try BarcodeRecord(barcode: "6900000000208", productId: p.id,
                                                                                            unitName: "包")]))
        let m = SellModel(db: db)
        XCTAssertEqual(scan(m, "6900000000208"), .known, "停用商品照卖")
        XCTAssertEqual(m.focusLine?.conversion.product.archived, true)
        XCTAssertTrue(BasketLineRow.caption(for: try XCTUnwrap(m.focusLine)).hasSuffix("已停用"))
    }

    func testOverLimitIsRejectedWithNotice() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        let id = try XCTUnwrap(m.focusLine?.id)
        m.setCount(lineId: id, Int(Limits.maxPackCount))
        XCTAssertEqual(m.focusLine?.packCount, Limits.maxPackCount)
        XCTAssertEqual(scan(m, Self.beer), .unknown, "超上限加不进去：低音提醒")
        guard case .rejected = m.notice else { return XCTFail("应出「加不进去」黄条，实际 \(String(describing: m.notice))") }
        XCTAssertEqual(m.focusLine?.packCount, Limits.maxPackCount)
    }

    /// 经扫码层：相机同码 1.5 秒内只进一次，扫码枪每扣一次都进（S14-1 接到购物篮上）
    func testThroughTheHubCameraDedupesAndGunDoesNot() throws {
        let m = try makeModel()
        var now: TimeInterval = 1000
        let hub = ScanHub(feedback: nil, clock: { now })
        hub.handler = { m.handle($0) }
        XCTAssertEqual(hub.receive(Self.beer, from: .camera), .known)
        now += 0.5
        XCTAssertNil(hub.receive(Self.beer, from: .camera))
        XCTAssertEqual(m.focusLine?.packCount, 1)
        for _ in 0..<2 {
            for c in Self.beer { hub.key(.character(c), at: now); now += 0.01 }
            hub.key(.enter, at: now)
        }
        XCTAssertEqual(m.focusLine?.packCount, 3)
        XCTAssertNil(hub.receive("ABC-" + Self.beer, from: .manual), "S14-5：带符号的码不收")
        XCTAssertEqual(m.focusLine?.packCount, 3)
    }
    // MARK: 步进器绑定（Codex ①）

    /// 同一个绑定在界面重建前连按两次「+」：两次都要算上（不能都写成「原数 + 1」）
    func testHeldCountBindingIncrementsTwice() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        let line = try XCTUnwrap(m.focusLine)
        let b = m.countBinding(for: line)
        b.wrappedValue += 1
        b.wrappedValue += 1
        XCTAssertEqual(m.focusLine?.packCount, 3)
        XCTAssertEqual(b.wrappedValue, 3, "绑定读的是篮子里现在的数")
        XCTAssertEqual(m.listTotalFen, 1800)
    }

    /// 扫码和步进器交错：扫码加了一件之后，旧按钮再按「+」是在新数上加，不把扫进来的那件覆盖掉
    func testHeldCountBindingAfterAScanAddsOnTopOfTheScan() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        let b = m.countBinding(for: try XCTUnwrap(m.focusLine))
        scan(m, Self.beer)
        XCTAssertEqual(m.focusLine?.packCount, 2)
        b.wrappedValue += 1
        XCTAssertEqual(m.focusLine?.packCount, 3, "扫进来的那件还在")
        scan(m, Self.beer)
        b.wrappedValue -= 1
        XCTAssertEqual(m.focusLine?.packCount, 3)
        XCTAssertEqual(m.itemCount, 3)
        XCTAssertEqual(m.listTotalFen, 1800)
    }

    /// 那一行被删掉以后，旧绑定读到 0、写不进去
    func testCountBindingOfARemovedLine() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        scan(m, Self.noodle)
        let beer = try XCTUnwrap(m.basket.lines.first { $0.barcode == Self.beer })
        let b = m.countBinding(for: beer)
        m.setCount(lineId: beer.id, 0)
        XCTAssertEqual(b.wrappedValue, 0)
        b.wrappedValue += 1
        XCTAssertEqual(m.basket.lines.map(\.barcode), [Self.noodle], "删掉的行不会被旧按钮加回来")
    }
    // MARK: 被拒的扫码、记账失败（Fable 7）、抹零作废的黄条（S16-1）、上限文案（S16-6）、黄条计时（Fable 8）

    private func scanDesign(_ m: SellModel) {
        for c in [Self.beer, Self.beer, Self.beer, Self.beer, Self.erguotou, Self.noodle] { scan(m, c) }
    }

    /// 抹零后扫到没登记的码、超上限的码：篮子没变，实收保留（S16-1：被拒的扫码不算篮子变了）
    func testRejectedScansKeepThePaidAmount() throws {
        let m = try makeModel()
        scanDesign(m)
        try m.setPaid(5300)
        XCTAssertEqual(scan(m, "6900000000000"), .unknown)
        XCTAssertEqual(m.paidTotalFen, 5300, "没登记的码不动实收")
        XCTAssertEqual(m.discountFen, 50)
        XCTAssertEqual(m.notice, .unknownBarcode("6900000000000"))

        let noodle = try XCTUnwrap(m.basket.lines.first { $0.barcode == Self.noodle })
        m.setCount(lineId: noodle.id, Int(Limits.maxPackCount))
        try m.setPaid(m.listTotalFen - 50)
        let paid = m.paidTotalFen
        XCTAssertEqual(scan(m, Self.noodle), .unknown, "超上限")
        XCTAssertEqual(m.paidTotalFen, paid, "超上限的码不动实收")
        XCTAssertEqual(m.discountFen, 50)
        XCTAssertEqual(m.count(lineId: noodle.id), Limits.maxPackCount)
    }

    /// 记账失败（本地库写不进去）：篮子、实收原样留着，出「没记上」黄条，不算记了一笔；修好后再按能记上
    func testFailedCommitKeepsTheBasket() throws {
        let m = try makeModel()
        scanDesign(m)
        try m.setPaid(5300)
        try m.db.writer.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER fail_sale BEFORE INSERT ON sale_batch BEGIN SELECT RAISE(ABORT, '磁盘满了'); END")
        }
        let pending = m.pendingCount
        XCTAssertFalse(m.commit())
        guard case .saveFailed = m.notice else { return XCTFail("应出「没记上」黄条，实际 \(String(describing: m.notice))") }
        XCTAssertTrue(m.notice?.text.hasPrefix("没记上") == true)
        XCTAssertEqual(m.commitCount, 0)
        XCTAssertNil(m.done)
        XCTAssertEqual(m.basket.lines.count, 3, "篮子原样")
        XCTAssertEqual(m.itemCount, 6)
        XCTAssertEqual(m.paidTotalFen, 5300, "实收原样")
        XCTAssertEqual(m.pendingCount, pending)
        XCTAssertTrue(try m.db.entries().filter { $0.type == .sale }.isEmpty, "一行流水都没写")
        XCTAssertTrue(m.canCommit, "还能再按")

        try m.db.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_sale") }
        XCTAssertTrue(m.commit())
        XCTAssertEqual(m.commitCount, 1)
        XCTAssertNil(m.notice)
        XCTAssertEqual(m.done?.paidFen, 5300)
    }

    /// S16-1：抹零后再扫码或改数量，实收作废的那一刻出黄条（不悄悄变）；没抹零时改篮子不出
    func testDiscountClearedByABasketChangeShowsANotice() throws {
        let m = try makeModel()
        scanDesign(m)
        scan(m, Self.noodle)
        XCTAssertNil(m.notice, "没抹零：不出")
        try m.setPaid(5700)
        scan(m, Self.noodle)
        XCTAssertEqual(m.notice, .paidCleared)
        XCTAssertEqual(m.notice?.text, "东西变了，刚才抹的零取消了，要抹请再抹一次")
        scan(m, Self.noodle)
        XCTAssertNil(m.notice, "下一次扫码黄条消失（实收已经是原价，不再提示）")

        try m.setPaid(m.listTotalFen - 10)
        m.setCount(lineId: try XCTUnwrap(m.focusLine?.id), 1)
        XCTAssertEqual(m.notice, .paidCleared, "改数量同样提示")
        XCTAssertNil(m.discountFen)
    }

    /// S16-6：超上限的黄条说店里人看得懂的话，不出 ShopCore 的内部原因
    func testOverLimitNoticeIsInPlainWords() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        m.setCount(lineId: try XCTUnwrap(m.focusLine?.id), Int(Limits.maxPackCount))
        scan(m, Self.beer)
        XCTAssertEqual(m.notice?.text, "加不进去：这一样最多 99999 件")

        // 单行金额超上限（§5.0：一行最多 ¥999999.99）
        let db = try makeDB()
        let p = try Product(id: UUID(), name: "整箱茅台", baseUnit: "箱", priceFen: Fen(40_000_000))
        try db.applyBaseline(CatalogBaseline(products: [p], barcodes: [try BarcodeRecord(barcode: "6900000000307", productId: p.id,
                                                                                            unitName: "箱")]))
        let m2 = SellModel(db: db)
        XCTAssertEqual(scan(m2, "6900000000307"), .known)
        XCTAssertEqual(scan(m2, "6900000000307"), .known)
        XCTAssertEqual(scan(m2, "6900000000307"), .unknown)
        XCTAssertEqual(m2.notice?.text, "加不进去：这一行最多 ¥999999.99，分两单记")
        for t in [m.notice?.text, m2.notice?.text] {
            XCTAssertFalse(t?.contains("…") == true || t?.contains("超出") == true, "不是内部原因：\(t ?? "")")
        }
    }

    /// Fable 8：连着扫同一个没登记的码，每次都是一条新黄条（序号变），界面据此重新计时
    func testSameNoticeAgainIsANewNotice() throws {
        let m = try makeModel()
        scan(m, "6900000000000")
        let first = m.noticeSeq
        scan(m, "6900000000000")
        XCTAssertEqual(m.notice, .unknownBarcode("6900000000000"))
        XCTAssertNotEqual(m.noticeSeq, first, "同样的黄条再出一次也要重新计时")
        m.dismissNotice(seq: first)
        XCTAssertNotNil(m.notice, "第一次的计时到了，不收第二次的黄条")
        m.dismissNotice(seq: m.noticeSeq)
        XCTAssertNil(m.notice)
    }

    // MARK: H04 本单临时改单价（黄总 11/28 第 3 项）

    private func press(_ d: LinePriceModel, _ s: String) {
        for ch in s { d.key(ch == "." ? .dot : .digit(Int(String(ch))!)) }
    }

    /// 改价：小计、合计变；记账后流水原价、outbox 的 unit_price_fen 都是改后的价；不发 product_edit、商品资料不变；
    /// 优惠（Σ 原价 − Σ 实收）只来自抹零
    func testLinePriceChangesTotalsAndCommitsTheOverriddenPrice() throws {
        let m = try makeModel()
        scan(m, Self.erguotou)
        scan(m, Self.beer)
        let erg = try XCTUnwrap(m.basket.lines.first { $0.barcode == Self.erguotou })
        m.setUnitPrice(lineId: erg.id, 2000)
        XCTAssertNil(m.notice, "没抹零：不出黄条")
        let line = try XCTUnwrap(m.basket.lines.first { $0.id == erg.id })
        XCTAssertEqual(SellModel.unitPriceFen(line), 2000)
        XCTAssertEqual(SellModel.listedUnitPriceFen(line), 2500)
        XCTAssertEqual(SellModel.lineAmountFen(line), 2000)
        XCTAssertEqual(m.listTotalFen, 2600)
        XCTAssertNil(m.discountFen, "行改价不算优惠")
        // 再扫同一个码：并进改过价的那一行，保持改后的价
        scan(m, Self.erguotou)
        XCTAssertEqual(m.basket.lines.count, 2)
        XCTAssertEqual(m.focusLine?.id, erg.id)
        XCTAssertEqual(m.focusLine?.packCount, 2)
        XCTAssertEqual(m.listTotalFen, 4600)
        // 再抹零
        m.applyDiscount(.paid(4500))
        XCTAssertEqual(m.discountFen, 100)
        let opsBefore = try m.db.allOutbox().count
        XCTAssertTrue(m.commit())
        let ops = try m.db.allOutbox()
        XCTAssertEqual(ops.count, opsBefore + 1, "只多一条 sale_batch")
        XCTAssertFalse(ops.contains { $0.type == .productEdit }, "不改商品资料")
        let sale = try XCTUnwrap(ops.last)
        XCTAssertEqual(sale.type, .saleBatch)
        XCTAssertEqual(SellProbe.lastOpField(sale.opJSON, line: "unit_price_fen"), "2000|600")
        XCTAssertEqual(SellProbe.lastOpPaid(sale.opJSON), "4500")
        let sales = try m.db.entries().filter { $0.type == .sale }
        XCTAssertEqual(sales.reduce(0) { $0 + $1.listAmountFen.raw }, 4600, "流水的原价按改后的价")
        XCTAssertEqual(sales.reduce(0) { $0 + $1.amountFen.raw }, 4500)
        XCTAssertEqual(try m.db.lookup(barcode: Self.erguotou)?.unitPrice(), Fen(2500), "商品卖价没变")
        // 记账后清单清空，覆盖随行消失
        scan(m, Self.erguotou)
        XCTAssertEqual(m.listTotalFen, 2500)
        XCTAssertFalse(try XCTUnwrap(m.focusLine).isPriceOverridden)
    }

    /// 改价后若抹过零：和改件数同一套规则，抹的零作废、出同一条黄条；价钱没变不动；之后可以再抹
    func testLinePriceClearsTheDiscountWithTheSameNotice() throws {
        let m = try makeModel()
        scanDesign(m)
        try m.setPaid(5300)
        let erg = try XCTUnwrap(m.basket.lines.first { $0.barcode == Self.erguotou })
        m.setUnitPrice(lineId: erg.id, 2500)
        XCTAssertEqual(m.paidTotalFen, 5300, "价钱没变：抹零还在")
        XCTAssertNil(m.notice)
        m.setUnitPrice(lineId: erg.id, 2000)
        XCTAssertEqual(m.notice, .paidCleared)
        XCTAssertNil(m.discountFen)
        XCTAssertEqual(m.paidTotalFen, 4850)
        m.applyDiscount(.paid(4800))
        XCTAssertEqual(m.discountFen, 50)
        m.setUnitPrice(lineId: erg.id, nil)
        XCTAssertEqual(m.notice, .paidCleared, "恢复原价也是价钱变了")
        XCTAssertEqual(m.paidTotalFen, 5350)
    }

    /// 改价超上限：不改、出店里人看得懂的黄条，抹零不动
    func testLinePriceOverLimitIsRejectedInPlainWords() throws {
        let m = try makeModel()
        scan(m, Self.beer)
        scan(m, Self.beer)
        try m.setPaid(1000)
        let id = try XCTUnwrap(m.focusLine?.id)
        m.setUnitPrice(lineId: id, Limits.maxFen + 1)
        XCTAssertEqual(m.notice?.text, "加不进去：一件最多 ¥999999.99")
        m.setUnitPrice(lineId: id, Limits.maxFen / 2 + 1)
        XCTAssertEqual(m.notice?.text, "加不进去：这一行最多 ¥999999.99，少卖几件或分两单记")
        XCTAssertEqual(m.listTotalFen, 1200, "篮子不变")
        XCTAssertEqual(m.paidTotalFen, 1000, "抹零不动")
        // 改到贴着上限，再扫一件按改后的价超单行金额上限
        m.setUnitPrice(lineId: id, Limits.maxFen / 2)
        XCTAssertEqual(scan(m, Self.beer), .unknown)
        XCTAssertEqual(m.notice?.text, "加不进去：这一行最多 ¥999999.99，分两单记")
        XCTAssertEqual(m.focusLine?.packCount, 2)
    }

    /// 收银员也能改（负责人定的 C）
    func testCashierCanChangeLinePrice() throws {
        let db = try LocalDB.inMemory()
        try db.beginSession(try LocalSession(deviceId: UUID(), storeId: DemoSeed.storeId, role: .cashier, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "收银手机"))
        try DemoSeed.install(into: db)
        let m = SellModel(db: db)
        scan(m, Self.erguotou)
        m.setUnitPrice(lineId: try XCTUnwrap(m.focusLine?.id), 2000)
        XCTAssertEqual(m.paidTotalFen, 2000)
        XCTAssertTrue(m.commit())
        let sale = try XCTUnwrap(try db.allOutbox().last { $0.type == .saleBatch })
        XCTAssertEqual(SellProbe.lastOpField(sale.opJSON, line: "unit_price_fen"), "2000")
    }

    /// 改价面板：七折 / 多了 / 0 元先问一次，文案；改成卖价 = 恢复；「恢复原价」只在改过价时能按；超上限不让定
    func testLinePriceModelAsksBelowSeventyOverAndZero() throws {
        let m = try makeModel()
        scan(m, Self.erguotou)   // 卖价 ¥25.00
        let line = try XCTUnwrap(m.focusLine)
        var d = LinePriceModel(basket: m.basket, line: line)
        XCTAssertEqual(d.title, "这一单 牛栏山二锅头 500ml 卖多少钱一瓶")
        XCTAssertEqual(d.listedFen, 2500)
        XCTAssertFalse(d.canRestore)
        XCTAssertFalse(d.canSubmit, "没输不让定")
        press(d, "20")
        XCTAssertEqual(d.lineFen, 2000)
        XCTAssertEqual(d.submit(), .price(2000), "八折：不问")

        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "17.5")
        XCTAssertEqual(d.submit(), .price(1750), "恰好七折不问")
        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "15")
        XCTAssertNil(d.submit())
        XCTAssertEqual(d.stage, .confirm(fen: 1500, kind: .below))
        XCTAssertEqual(d.confirmDetail(1500, .below), "比卖价 ¥25.00 少了 ¥10.00，不到七折，是不是按错了？")
        XCTAssertEqual(d.confirmTitle(1500, .below), "卖价 ¥25.00，\n这一单只卖 ¥15.00？")
        d.refill()
        XCTAssertEqual(d.stage, .input)
        XCTAssertEqual(d.text, "")
        press(d, "2")
        XCTAssertNil(d.submit())
        XCTAssertEqual(d.confirmDetail(200, .below), "比卖价 ¥25.00 少了一大半，是不是少按了一位？")
        XCTAssertEqual(d.confirm(), .price(200))

        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "250")
        XCTAssertNil(d.submit())
        XCTAssertEqual(d.stage, .confirm(fen: 25000, kind: .over))
        XCTAssertEqual(d.confirmDetail(25000, .over), "比卖价 ¥25.00 多了 ¥225.00，是不是多按了一位？")

        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "0")
        XCTAssertNil(d.submit())
        XCTAssertEqual(d.stage, .confirm(fen: 0, kind: .zero))
        XCTAssertEqual(d.confirmTitle(0, .zero), "卖价是 0 元，确定吗？")
        XCTAssertEqual(d.confirm(), .price(0))

        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "25")
        XCTAssertEqual(d.submit(), .restore, "改成卖价就是恢复原价")

        d = LinePriceModel(basket: m.basket, line: line)
        press(d, "999999999")
        XCTAssertEqual(d.limitMessage, "一件最多 ¥999999.99")
        XCTAssertFalse(d.canSubmit)
        XCTAssertNil(d.submit())

        // 改过价再开面板：输入框里是改后的价，「恢复原价」能按；七折仍对着卖价判断
        m.setUnitPrice(lineId: line.id, 2000)
        let changed = try XCTUnwrap(m.focusLine)
        d = LinePriceModel(basket: m.basket, line: changed)
        XCTAssertEqual(d.text, "20")
        XCTAssertTrue(d.canRestore)
        XCTAssertEqual(d.listedFen, 2500)
    }
}
