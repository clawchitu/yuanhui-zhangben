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
}
