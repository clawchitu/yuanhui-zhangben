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
}
