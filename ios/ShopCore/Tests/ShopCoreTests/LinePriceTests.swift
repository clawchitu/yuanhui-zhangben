import XCTest
@testable import ShopCore

/// §14 H04（黄总 11/28 第 3 项）：卖出清单每一行本单临时改单价。口径 B（负责人定）：改后的价就当这一行的原价，
/// 不算优惠；「优惠」只来自整单抹零。只对这一单有效，不改商品资料。
final class LinePriceTests: XCTestCase {
    /// 二锅头 ¥25.00 × 1、青岛 ¥6.00 × 4、方便面 ¥4.50 × 1（设计稿 03，合计 ¥53.50）
    private func design03() throws -> Basket {
        var b = Basket()
        try b.add(Fixture03.erguotouCode, lineId: uuid(0x101))
        try b.add(Fixture03.tsingtaoCode, packCount: 4, lineId: uuid(0x102))
        try b.add(Fixture03.noodleCode, lineId: uuid(0x103))
        return b
    }

    /// 改价后的行金额、合计；卖价（商品资料）不变；nil 恢复卖价
    func testOverrideChangesLineAmountAndTotalAndNilRestores() throws {
        var b = try design03()
        try b.setUnitPrice(at: 0, Fen(2000))
        XCTAssertEqual(b.lines[0].unitPriceOverrideFen, Fen(2000))
        XCTAssertTrue(b.lines[0].isPriceOverridden)
        XCTAssertEqual(try b.lines[0].unitPrice(), Fen(2000))
        XCTAssertEqual(try b.lines[0].listedUnitPrice(), Fen(2500), "卖价还是商品资料里的 ¥25.00")
        XCTAssertEqual(b.lines[0].conversion.product.priceFen, Fen(2500), "不改商品资料")
        XCTAssertEqual(try b.lines.map { try $0.listAmount() }, [Fen(2000), Fen(2400), Fen(450)])
        XCTAssertEqual(try b.listTotal(), Fen(4850))
        XCTAssertEqual(try b.paidTotal(), Fen(4850), "没抹零：要收 = 改价后的原价合计")

        // 青岛按件数 4：小计 = 改后的价 × 4
        try b.setUnitPrice(lineId: uuid(0x102), Fen(550))
        XCTAssertEqual(try b.lines[1].listAmount(), Fen(2200))
        XCTAssertEqual(try b.listTotal(), Fen(4650))

        try b.setUnitPrice(at: 0, nil)
        XCTAssertNil(b.lines[0].unitPriceOverrideFen)
        XCTAssertEqual(try b.lines[0].unitPrice(), Fen(2500))
        // 改成和卖价一样也算恢复：不留覆盖，界面不显示「原 ¥x」
        try b.setUnitPrice(lineId: uuid(0x102), Fen(600))
        XCTAssertNil(b.lines[1].unitPriceOverrideFen)
        XCTAssertEqual(try b.listTotal(), Fen(5350))
        XCTAssertInvalid(try b.setUnitPrice(lineId: uuid(0x999), Fen(100)))
        XCTAssertInvalid(try b.setUnitPrice(at: 9, Fen(100)))
    }

    /// 改价后再抹零：按改后的行原价比例分摊（§5.1 同一公式），Σ实收 = 整单实收，逐分不差；改价那一行没有优惠成分
    func testAllocationAfterOverrideThenDiscount() throws {
        var b = try design03()
        try b.setUnitPrice(at: 0, Fen(2000))        // L = 2000 / 2400 / 450 = 4850
        try b.setPaid(Fen(4800))
        let a = try b.allocation()
        XCTAssertEqual(a.listFen, [2000, 2400, 450])
        XCTAssertEqual(a.listTotalFen, 4850)
        // roundDiv(2000×4800, 4850) = 1979.38→1979；2400 → 2375.26→2375；450 → 445.36→445；Σ = 4799，差 1 分加到最大行（青岛）
        XCTAssertEqual(a.amountFen, [1979, 2376, 445])
        XCTAssertEqual(a.amountFen.reduce(0, +), 4800)
        XCTAssertEqual(try Allocation.allocate(lines: [.init(unitPriceFen: 2000, packCount: 1), .init(unitPriceFen: 600, packCount: 4),
                                                         .init(unitPriceFen: 450, packCount: 1)], paidTotalFen: 4800).amountFen,
                       a.amountFen, "和直接按改后的单价分摊一模一样（服务器拿 payload 的单价算同一个数）")
        // 优惠（报表口径 Σ(list − amount)）只有抹掉的 0.50，不含改价少收的 5.00
        XCTAssertEqual(a.listTotalFen - a.amountFen.reduce(0, +), 50)

        // 多试几组实收：Σ a_i 恒等于 P
        for p: Int64 in [0, 1, 99, 2500, 4849, 4850, 4851, 9999] {
            try b.setPaid(Fen(p))
            XCTAssertEqual(try b.allocation().amountFen.reduce(0, +), p, "P = \(p)")
        }
    }

    /// makeSaleBatch 的 unit_price_fen 发改后的价；实收、各行 entry_id 照旧
    func testMakeSaleBatchCarriesOverriddenUnitPrice() throws {
        var b = try design03()
        try b.setUnitPrice(at: 0, Fen(2000))
        try b.setPaid(Fen(4800))
        let p = try b.makeSaleBatch(batchId: uuid(0x301))
        XCTAssertEqual(p.lines.map(\.unitPriceFen), [Fen(2000), Fen(600), Fen(450)])
        XCTAssertEqual(p.lines.map(\.entryId), [uuid(0x101), uuid(0x102), uuid(0x103)])
        XCTAssertEqual(p.paidTotalFen, Fen(4800))
        // 发到服务器的 JSON 里也是改后的价
        let obj = try JSONSerialization.jsonObject(with: p.json.data()) as? [String: Any]
        let lines: [[String: Any]] = try XCTUnwrap(obj?["lines"] as? [[String: Any]])
        let prices: [Int64?] = lines.map { ($0["unit_price_fen"] as? NSNumber)?.int64Value }
        XCTAssertEqual(prices, [2000, 600, 450])
    }

    /// 合并：再扫同一个码并进那一行（即使改过价），数量 +1，保持改后的价；同一商品另一个单件码也并进去
    func testRescanMergesIntoOverriddenLineKeepingThePrice() throws {
        var b = try design03()
        try b.setUnitPrice(at: 0, Fen(2000))
        XCTAssertEqual(try b.add(Fixture03.erguotouCode), 0)
        XCTAssertEqual(b.lines.count, 3)
        XCTAssertEqual(b.lines[0].packCount, 2)
        XCTAssertEqual(b.lines[0].id, uuid(0x101), "还是那一行")
        XCTAssertEqual(try b.lines[0].unitPrice(), Fen(2000), "保持改后的价")
        XCTAssertEqual(try b.lines[0].listAmount(), Fen(4000))
        try b.add(Fixture03.conv(Fixture03.erguotou, "6901234500028"))
        XCTAssertEqual(b.lines.count, 3)
        XCTAssertEqual(b.lines[0].packCount, 3)
        XCTAssertEqual(try b.listTotal(), Fen(6000 + 2400 + 450))
        // 改件数也保持改后的价
        try b.setCount(at: 0, 1)
        XCTAssertEqual(try b.lines[0].listAmount(), Fen(2000))
    }

    /// 上限：单价、单行金额超 §5.0 上限抛 invalid，篮子不变；之后再扫并进去超行金额上限也拒
    func testOverrideLimits() throws {
        var b = Basket()
        try b.add(Fixture03.erguotouCode, packCount: 2)
        let before = b
        XCTAssertInvalid(try b.setUnitPrice(at: 0, Fen(Limits.maxFen + 1)))     // 单价超上限
        XCTAssertEqual(b, before)
        XCTAssertInvalid(try b.setUnitPrice(at: 0, Fen(Limits.maxFen / 2 + 1)))  // × 2 件超单行金额上限
        XCTAssertEqual(b, before)
        XCTAssertInvalid(try b.setUnitPrice(at: 0, Fen(-1)))
        XCTAssertEqual(b, before)
        try b.setUnitPrice(at: 0, Fen(Limits.maxFen / 2))
        XCTAssertEqual(try b.listTotal(), Fen(Limits.maxFen / 2 * 2))
        XCTAssertInvalid(try b.add(Fixture03.erguotouCode), "再扫一件，按改后的价超单行金额上限")
        XCTAssertEqual(b.lines[0].packCount, 2)
        // 0 元允许（界面上要再问一次）
        try b.setUnitPrice(at: 0, .zero)
        XCTAssertEqual(try b.listTotal(), .zero)
        XCTAssertFalse(try b.canChangePaid(), "全是 0 元：抹零按钮不可用（§5.1 第 0 步）")
        XCTAssertEqual(try b.allocation().amountFen, [0])
    }

    /// 价钱真变了，之前抹的零作废（之后可以再抹）；价钱没变（改成同一个数）不动抹零
    func testPriceChangeClearsPaidOverride() throws {
        var b = try design03()
        try b.setPaid(Fen(5300))
        try b.setUnitPrice(at: 1, Fen(600))            // 和卖价一样：没变
        XCTAssertEqual(b.paidOverrideFen, Fen(5300))
        try b.setUnitPrice(at: 0, Fen(2000))
        XCTAssertNil(b.paidOverrideFen, "抹的零作废")
        XCTAssertEqual(try b.paidTotal(), Fen(4850))
        try b.setPaid(Fen(4800))                       // 再抹零
        XCTAssertEqual(try b.paidTotal(), Fen(4800))
        try b.setUnitPrice(at: 0, Fen(2000))           // 同一个数：没变
        XCTAssertEqual(b.paidOverrideFen, Fen(4800))
        try b.setUnitPrice(at: 0, nil)                 // 恢复卖价也是变了
        XCTAssertNil(b.paidOverrideFen)
        XCTAssertInvalid(try b.setUnitPrice(at: 0, Fen(Limits.maxFen + 1)))
        try b.setPaid(Fen(5000))
        XCTAssertInvalid(try b.setUnitPrice(at: 0, Fen(Limits.maxFen + 1)))
        XCTAssertEqual(b.paidOverrideFen, Fen(5000), "被拒的改价不动抹零")
    }

    /// 要不要再问一次：0 元、低于卖价七折、高于卖价（整数比较，恰好七折不问）
    func testUnitPriceConfirmationThresholds() throws {
        var b = Basket()
        try b.add(Fixture03.erguotouCode)               // 卖价 ¥25.00
        let l = b.lines[0]
        XCTAssertFalse(try l.needsUnitPriceConfirmation(Fen(2500)))
        XCTAssertFalse(try l.needsUnitPriceConfirmation(Fen(2000)))
        XCTAssertFalse(try l.needsUnitPriceConfirmation(Fen(1750)), "恰好七折")
        XCTAssertTrue(try l.needsUnitPriceConfirmation(Fen(1749)))
        XCTAssertTrue(try l.needsUnitPriceConfirmation(Fen(2501)), "高于卖价")
        XCTAssertTrue(try l.needsUnitPriceConfirmation(.zero))
        // 改过价以后，仍对着卖价判断（不是对着上一次改的价）
        try b.setUnitPrice(at: 0, Fen(1800))
        XCTAssertFalse(try b.lines[0].needsUnitPriceConfirmation(Fen(1750)))
        // 卖价本来就是 0：改回 0 不问，改成别的算「高于卖价」要问
        let gift = try Product(id: uuid(0x299), name: "赠品袋", priceFen: .zero)
        var g = Basket()
        try g.add(Fixture03.conv(gift, "2000000000001"))
        XCTAssertFalse(try g.lines[0].needsUnitPriceConfirmation(.zero))
        XCTAssertTrue(try g.lines[0].needsUnitPriceConfirmation(Fen(100)))
    }

    /// 整件码：改的是这一件（一箱）的价，基本单位数量不变
    func testPackLineOverride() throws {
        var b = Basket()
        try b.add(try PackConversion(product: PackConversionTests.cola, barcode: PackConversionTests.colaCase), packCount: 2)
        try b.setUnitPrice(at: 0, Fen(6000))
        XCTAssertEqual(try b.lines[0].listAmount(), Fen(12000))
        XCTAssertEqual(try b.lines[0].baseQty(), 48)
        XCTAssertEqual(try b.makeSaleBatch().lines[0].unitPriceFen, Fen(6000))
    }

    /// 清空篮子（记账后），覆盖随行消失
    func testClearDropsOverrides() throws {
        var b = try design03()
        try b.setUnitPrice(at: 0, Fen(2000))
        b.clear()
        try b.add(Fixture03.erguotouCode)
        XCTAssertNil(b.lines[0].unitPriceOverrideFen)
        XCTAssertEqual(try b.listTotal(), Fen(2500))
    }
}
