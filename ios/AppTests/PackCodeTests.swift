import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// 整箱码三项（§14 H07–H09）的状态与动作（不碰界面）。
@MainActor
final class PackCodeTests: XCTestCase {
    static let beerUnit = "6901035600016", beerPack = "6901035600023", newPack = "6901035600099"
    let beer = UUID(uuidString: "5EED0000-0000-4000-8000-000000000202")!

    private func makeDB(_ role: Role = .family) throws -> LocalDB {
        let db = try LocalDB.inMemory()
        try db.beginSession(try LocalSession(deviceId: UUID(), storeId: DemoSeed.storeId, role: role, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
        try DemoSeed.install(into: db)
        return db
    }

    // MARK: H07 05「选一个」扫码 / 名称

    /// 扫单瓶码 → 那个商品；扫整箱码 → 它对应的单品；扫这一箱自己的码、没登记的码 → 提示
    func testPackPickResolvesUnitPackItselfAndUnregistered() throws {
        let db = try makeDB()
        guard case .product(let a) = try PackPickResult.resolve(db, code: Self.beerUnit, packCode: Self.newPack)
        else { return XCTFail("单瓶码选中商品") }
        XCTAssertEqual(a.id, beer)
        guard case .product(let b) = try PackPickResult.resolve(db, code: Self.beerPack, packCode: Self.newPack)
        else { return XCTFail("整箱码选中对应单品") }
        XCTAssertEqual(b.id, beer)
        XCTAssertEqual(try PackPickResult.resolve(db, code: Self.newPack, packCode: Self.newPack), .packItself)
        XCTAssertEqual(try PackPickResult.resolve(db, code: "6999999999999", packCode: Self.newPack), .unregistered("6999999999999"))
    }

    /// 名称搜索：一个商品一行（青岛啤酒有单件码和整箱码，只出一行）；停用的不出
    func testPackPickSearchOneRowPerProduct() throws {
        let db = try makeDB()
        let hits = PackPickResult.search(db, "青岛")
        XCTAssertEqual(hits.map(\.id), [beer])
        XCTAssertTrue(PackPickResult.search(db, "   ").isEmpty)
        XCTAssertEqual(PackPickResult.search(db, "可乐").map(\.name), ["可口可乐 330ml"])
    }

    /// 选中后存好：挂成那个商品的整箱码（`barcode_link`），扫这个码按 24 个算
    func testPickedProductLinksPack() throws {
        let db = try makeDB()
        let m = LinkPackModel(db: db, barcode: Self.newPack, mode: .sell, product: nil)
        XCTAssertFalse(m.canSave)
        guard case .product(let p) = try PackPickResult.resolve(db, code: Self.beerPack, packCode: Self.newPack)
        else { return XCTFail() }
        m.product = p
        m.key(.digit(2)); m.key(.digit(4))
        let conv = try XCTUnwrap(m.save())
        XCTAssertEqual(conv.product.id, beer)
        XCTAssertEqual(try db.lookup(barcode: Self.newPack)?.packQty, 24)
    }

    // MARK: H08 改商品页「加整箱码」

    /// 码占用的各种情况：没登记 → 能加；本商品单件码 / 已是本商品整箱码 → 不能；别的商品的单件码 / 整箱码 → 说是谁的、不挪
    func testAddPackCheckOccupancy() throws {
        let db = try makeDB()
        XCTAssertEqual(try AddPackCheck.resolve(db, code: Self.newPack, productId: beer), .free(Self.newPack))
        XCTAssertNil(AddPackCheck.free(Self.newPack).message)
        XCTAssertEqual(try AddPackCheck.resolve(db, code: Self.beerUnit, productId: beer), .ownUnit)
        XCTAssertEqual(AddPackCheck.ownUnit.message, "这是这个商品单个的码，不能当整箱码")
        XCTAssertEqual(try AddPackCheck.resolve(db, code: Self.beerPack, productId: beer), .ownPack)
        XCTAssertEqual(AddPackCheck.ownPack.message, "这个码已经是这个商品的整箱码了，不用再加")
        let colaPack = try AddPackCheck.resolve(db, code: "6925303770020", productId: beer)
        XCTAssertEqual(colaPack, .taken(name: "可口可乐 330ml", pack: true))
        XCTAssertEqual(colaPack.message, "这个码现在是「可口可乐 330ml」的整箱码，不挪过来。要挂到这里，先去「可口可乐 330ml」里把它删掉")
        let zhonghua = try AddPackCheck.resolve(db, code: "6901028075862", productId: beer)
        XCTAssertEqual(zhonghua.message, "这个码现在是「中华（硬）」的单件码，不能挂到这里")
        // 别的商品删掉整箱码以后就空出来了
        try db.unlinkPack(barcode: "6925303770020", productId: UUID(uuidString: "5EED0000-0000-4000-8000-000000000204")!)
        XCTAssertEqual(try AddPackCheck.resolve(db, code: "6925303770020", productId: beer), .free("6925303770020"))
    }

    /// 加好以后：排一条 barcode_link（离线也排进 outbox）；扫这个码卖出按整箱（12 罐、默认单价 × 12），进货按整箱
    func testAddedPackSellsAndStocksAsPack() throws {
        let db = try makeDB()
        let before = try db.pendingOps().filter { $0.type == .barcodeLink }.count
        let detail = try XCTUnwrap(try db.productDetail(beer))
        let m = LinkPackModel(db: db, barcode: Self.newPack, mode: .neutral, product: detail.product)
        m.key(.digit(1)); m.key(.digit(2))
        XCTAssertEqual(m.conversionHint, "以后扫这个码，进货卖出都按 12 罐 青岛啤酒 500ml 算")
        _ = try XCTUnwrap(m.save())
        XCTAssertEqual(try db.pendingOps().filter { $0.type == .barcodeLink }.count, before + 1)
        XCTAssertEqual(try db.productDetail(beer)?.packs.map(\.barcode).sorted(), [Self.beerPack, Self.newPack])
        let sell = SellModel(db: db, registration: .full)
        XCTAssertEqual(sell.handle(Scan(code: Self.newPack, source: .gun)), .known)
        let line = try XCTUnwrap(sell.basket.lines.first)
        XCTAssertEqual(line.packQty, 12)
        XCTAssertEqual(SellModel.unitPriceFen(line), 7200)
        let stock = StockInModel(db: db, today: try CalendarDate("2026-11-28"), defaults: UserDefaults(suiteName: "PackCodeTests")!)
        XCTAssertEqual(stock.handle(Scan(code: Self.newPack, source: .gun)), .known)
        XCTAssertEqual(stock.conversion?.packQty, 12)
        XCTAssertEqual(stock.qtyLabel, "进了几箱")
        // 再加同一个码：本地已经有了，拒（不会挂两次）
        let again = LinkPackModel(db: db, barcode: Self.newPack, mode: .neutral, product: detail.product)
        again.key(.digit(6))
        XCTAssertNil(again.save())
        XCTAssertEqual(try AddPackCheck.resolve(db, code: Self.newPack, productId: beer), .ownPack)
    }

    /// 加整箱码的手输页收没登记的码（Codex 第 1 轮）：不自动选候选，满 8 位交输入框里的码；点了候选交候选；卖出等默认不变
    func testManualAcceptsNewCode() throws {
        let db = try makeDB()
        let m = ManualCodeModel(db: db, acceptsNew: true)
        m.type(String(Self.newPack.prefix(7)))
        XCTAssertFalse(m.canPick)
        m.type(String(Self.newPack.dropFirst(7)))
        XCTAssertEqual(m.pick(), Self.newPack)
        XCTAssertEqual(m.hardwareKey(.enter), Self.newPack, "扫码枪回车也交出这个码")
        let u = ManualCodeModel(db: db, acceptsNew: true)
        u.type(Self.beerUnit)
        XCTAssertNil(u.selected, "收新码时不自动选候选")
        XCTAssertEqual(u.pick(), Self.beerUnit, "交的是输入的码，占用由加整箱码页判断")
        let c = try XCTUnwrap(u.candidates.first?.conversion)
        u.select(c)
        XCTAssertEqual(u.pick(), c.barcode.barcode)
        let d = ManualCodeModel(db: db)
        d.type(Self.newPack)
        XCTAssertNil(d.pick(), "卖出等默认不收没登记的码")
    }

    // MARK: H09 这箱单独卖

    /// 05「这箱单独卖」→ 04a：单位用 05 上选的（默认箱，可改），这个码是新商品的单件码；product_upsert 带 base_unit；扫它按 1 件卖
    func testWholePackRegistersAsOwnProduct() throws {
        let db = try makeDB()
        let m = NewProductModel(db: db, barcode: Self.newPack, mode: .sell, quick: false, canLinkPack: true)
        XCTAssertTrue(m.offersWholePack)
        m.sellAsWholePack(unit: "箱")
        m.applyLookup(.found(name: "青岛啤酒 整箱", unit: "罐"))
        XCTAssertEqual(m.baseUnit, "箱", "查到的规格不盖掉单独卖选的单位")
        XCTAssertEqual(m.priceLabel, "这一箱卖多少钱")
        m.setWholePackUnit("提"); XCTAssertEqual(m.baseUnit, "提")
        m.setWholePackUnit("斤"); XCTAssertEqual(m.baseUnit, "提", "只认箱 / 条 / 提 / 盒")
        m.setWholePackUnit("箱")
        for c in "60" { m.priceKey(.digit(c.wholeNumberValue!)) }
        let conv = try XCTUnwrap(m.saveBasic())
        XCTAssertEqual(conv.packQty, 1)
        XCTAssertEqual(conv.product.baseUnit, "箱")
        XCTAssertNotEqual(conv.product.id, beer)
        let upsert = try XCTUnwrap(try db.pendingOps().last { $0.type == .productUpsert })
        let payload = try XCTUnwrap((try JSONSerialization.jsonObject(with: upsert.opJSON) as? [String: Any])?["payload"] as? [String: Any])
        XCTAssertEqual(payload["base_unit"] as? String, "箱")
        XCTAssertEqual(payload["barcode"] as? String, Self.newPack)
        XCTAssertTrue(try db.pendingOps().filter { $0.type == .barcodeLink }.isEmpty, "不挂整箱码")
        let sell = SellModel(db: db, registration: .full)
        XCTAssertEqual(sell.handle(Scan(code: Self.newPack, source: .gun)), .known)
        let line = try XCTUnwrap(sell.basket.lines.first)
        XCTAssertEqual(line.packQty, 1)
        XCTAssertEqual(SellModel.unitPriceFen(line), 6000)
        XCTAssertEqual(line.productId, conv.product.id, "卖这一箱不扣青岛啤酒单罐的库存")
    }

    /// 进货入口（Codex 第 1 轮）：进货的 04a 同样有「这箱单独卖」，单位预置箱，走完 04b（进价、数量按箱）存成新商品自己的码
    func testWholePackFromStockIn() throws {
        let db = try makeDB()
        let m = NewProductModel(db: db, barcode: Self.newPack, mode: .stock, quick: false, canLinkPack: true)
        XCTAssertTrue(m.offersWholePack)
        m.sellAsWholePack(unit: "箱")
        XCTAssertEqual(m.baseUnit, "箱")
        for c in "60" { m.priceKey(.digit(c.wholeNumberValue!)) }
        m.goMore()
        XCTAssertEqual(m.step, .more, "进货入口走到 04b")
        m.qtyText = "2"
        m.cost = YuanInput("48")
        let conv = try XCTUnwrap(m.saveMore())
        XCTAssertEqual(conv.packQty, 1)
        XCTAssertEqual(conv.product.baseUnit, "箱")
        XCTAssertNotEqual(conv.product.id, beer)
        XCTAssertEqual(try db.lookup(barcode: Self.newPack)?.product.id, conv.product.id)
        XCTAssertTrue(try db.pendingOps().filter { $0.type == .barcodeLink }.isEmpty, "不挂整箱码")
        XCTAssertFalse(NewProductModel(db: db, barcode: "6999999999998", mode: .stock, quick: false, canLinkPack: false).offersWholePack,
                       "不能挂码（收银员）就没有单独卖")
    }

    /// 码已经挂成别的商品的整箱码（另一台手机刚挂上、同步下来了）：提示去那个商品里删，不自动挪；04a 存不进去时同一句话
    func testWholePackTakenMessage() throws {
        let db = try makeDB()
        XCTAssertNil(LinkPackModel.takenMessage(db, Self.newPack))
        XCTAssertEqual(LinkPackModel.takenMessage(db, Self.beerPack), "这个码现在是「青岛啤酒 500ml」的整箱码，要单独卖先去「青岛啤酒 500ml」里删掉")
        XCTAssertEqual(LinkPackModel.takenMessage(db, Self.beerUnit), "这个码现在是「青岛啤酒 500ml」的单件码，已经登记过了")
        let m = NewProductModel(db: db, barcode: Self.newPack, mode: .sell, quick: false, canLinkPack: true)
        m.sellAsWholePack(unit: "箱")
        _ = try db.linkPack(try PackLink(barcode: Self.newPack, productId: beer, unitName: "箱", packQty: 24, packPriceFen: nil))
        for c in "60" { m.priceKey(.digit(c.wholeNumberValue!)) }
        XCTAssertNil(m.saveBasic())
        XCTAssertEqual(m.error, "这个码现在是「青岛啤酒 500ml」的整箱码，要单独卖先去「青岛啤酒 500ml」里删掉")
        XCTAssertEqual(try db.lookup(barcode: Self.newPack)?.product.id, beer, "没挪")
        XCTAssertFalse(NewProductModel(db: db, barcode: "6999999999999", mode: .sell, quick: true, canLinkPack: true).offersWholePack,
                       "收银员 04c 没有 05，也没有单独卖")
    }
}
