import XCTest

/// 整箱码三项（§14 H07–H09）的界面验收。码由 Debug 的 FakeScanner 喂：卖出页用 `-uiScan`，05「选一个」页用 `-uiPickScan`。
@MainActor
final class PackCodeUITests: XCTestCase {
    static let newPack = "6901035600099", beerUnit = "6901035600016", beerPack = "6901035600023"
    static let beer = "5EED0000-0000-4000-8000-000000000202"

    override func setUpWithError() throws { continueAfterFailure = false }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func ledger(_ app: XCUIApplication) -> [String: String] {
        var out: [String: String] = [:]
        for part in el(app, "debug.ledger").label.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    private func keys(_ app: XCUIApplication, _ s: String) {
        for c in s { app.buttons[c == "." ? "点" : String(c)].firstMatch.tap() }
    }

    // MARK: H07 05「选一个」：名称搜索 + 扫码

    /// 卖出页扫到一个新码 → 04a →「这是整箱」→ 05（还没选商品）→「选一个」
    private func openPick(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiProbe", "-uiRoute", "sell",
                               "-uiScan", Self.newPack] + extra
        app.launch()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 15))
        app.buttons["newProduct.pack"].tap()
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "linkPack.productName").exists, "从没扫过别的商品：还没选")
        let choose = app.buttons["linkPack.choose"]
        XCTAssertEqual(choose.label, "选一个")
        choose.tap()
        XCTAssertTrue(el(app, "page.packPick").waitForExistence(timeout: 5))
        return app
    }

    /// 名称搜索：写「青岛」→ 一行青岛啤酒（单件、整箱只出一行）→ 点了回到 05，选中它；存好后扫这个码按 12 罐算
    func testPickByNameSearch() {
        let app = openPick([])
        let search = app.textFields["packPick.search"]
        XCTAssertTrue(search.isHittable, "搜索框一眼可见")
        XCTAssertTrue(el(app, "sell.camera").exists, "相机区在")
        shot(app, "h07-1-pick")
        search.tap()
        search.typeText("青岛")
        let row = el(app, "packPick.row.\(Self.beer)")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'packPick.row.'")).count, 1)
        row.tap()
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "linkPack.productName").label, "青岛啤酒 500ml")
        XCTAssertEqual(app.buttons["linkPack.choose"].label, "换一个")
        keys(app, "12")
        app.buttons["linkPack.save"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        XCTAssertEqual(ledger(app)["links"], "1")
    }

    /// 扫没登记的码 → 「这个码还没登记，先登记单瓶」；接着扫整箱码 → 选中它对应的单品
    func testScanUnregisteredThenPackCodePicksItsProduct() {
        let app = openPick(["-uiPickScan", "6999999999999,\(Self.beerPack)", "-uiPickGap", "5"])
        let notice = el(app, "packPick.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertEqual(notice.label, "这个码还没登记，先登记单瓶（条码 6999999999999）")
        shot(app, "h07-2-unregistered")
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 10))
        XCTAssertEqual(el(app, "linkPack.productName").label, "青岛啤酒 500ml", "整箱码 → 对应的单品")
    }

    /// 最大辅助字号：搜索框和手输条码都点得到；扫这一箱自己的码 → 提示扫单瓶；扫单瓶码 → 选中
    func testLargestTextScanUnitCode() {
        let app = openPick(["-uiPickScan", "\(Self.newPack),\(Self.beerUnit)", "-uiPickGap", "5",
                            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(app.textFields["packPick.search"].isHittable)
        XCTAssertTrue(el(app, "scanner.manual").isHittable)
        let notice = el(app, "packPick.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertEqual(notice.label, "这是这一箱自己的码，扫一下里面单瓶上的码")
        shot(app, "h07-3-largest")
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 10))
        XCTAssertEqual(el(app, "linkPack.productName").label, "青岛啤酒 500ml")
    }
}
