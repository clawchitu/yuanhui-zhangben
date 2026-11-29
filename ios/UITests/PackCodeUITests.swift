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

    // MARK: H08 改商品页「加整箱码」

    /// 商品页 → 青岛啤酒的 22（夹具在「加整箱码」页出现后喂 `-uiScan` 的码）
    private func openEdit(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRoute", "products",
                               "-uiProductsQuery", "青岛", "-uiScanDelay", "1.5"] + extra
        app.launch()
        let beer = el(app, "products.row.\(Self.beer)")
        XCTAssertTrue(beer.waitForExistence(timeout: 10))
        beer.buttons["products.row.edit"].tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        return app
    }

    private func reveal(_ app: XCUIApplication, _ e: XCUIElement) {
        let win = app.windows.firstMatch.frame
        for _ in 0..<10 where !(e.exists && e.isHittable && win.contains(e.frame)) { app.swipeUp(velocity: .slow) }
    }

    private func tapAddPack(_ app: XCUIApplication) {
        let add = app.buttons["edit.pack.add"]
        reveal(app, add)
        XCTAssertTrue(add.isHittable)
        XCTAssertGreaterThanOrEqual(add.frame.height, 56)
        add.tap()
        XCTAssertTrue(el(app, "page.addPack").waitForExistence(timeout: 5))
    }

    /// 加整箱码：扫一个没登记的码 → 05（商品固定是青岛啤酒，没有「换一个」）→ 1 箱 = 12 罐 → 存好回到 22，列表里有它；
    /// 回首页进卖出，扫这个码按整箱卖（12 × ¥6.00）
    func testAddPackFromEditPageThenSellsAsPack() {
        let app = openEdit(["-uiScan", Self.newPack])
        shot(app, "h08-1-edit")
        tapAddPack(app)
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 10))
        XCTAssertEqual(el(app, "linkPack.productName").label, "青岛啤酒 500ml")
        XCTAssertFalse(app.buttons["linkPack.choose"].exists, "商品固定，不能换")
        XCTAssertFalse(app.buttons["linkPack.standalone"].exists, "从 22 进的 05 没有「这箱单独卖」（Codex 第 1 轮）")
        keys(app, "12")
        XCTAssertEqual(el(app, "linkPack.hint").label, "以后扫这个码，进货卖出都按 12 罐 青岛啤酒 500ml 算")
        shot(app, "h08-2-link")
        XCTAssertEqual(app.buttons["linkPack.save"].label, "存好")
        app.buttons["linkPack.save"].tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let card = el(app, "edit.pack.\(Self.newPack)")
        XCTAssertTrue(card.waitForExistence(timeout: 5), "整箱码列表里出现新加的")
        XCTAssertTrue(el(app, "edit.pack.\(Self.beerPack)").exists)
        // 回首页 → 卖出：卖出页同样喂 -uiScan 的码
        for _ in 0..<3 where !app.buttons["home.sell"].exists {
            app.buttons.matching(NSPredicate(format: "label == '返回'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
            _ = app.buttons["home.sell"].waitForExistence(timeout: 3)
        }
        app.buttons["home.sell"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        let total = el(app, "sell.total")
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, total.label != "72.00 元" { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        XCTAssertEqual(total.label, "72.00 元", "扫新加的整箱码按 12 罐 × ¥6.00")
    }

    /// 各种占用：本商品单件码、本商品整箱码、别的商品的整箱码、别的商品的单件码 → 各一句话，都不挪、不进 05
    func testAddPackOccupiedNotices() {
        let app = openEdit(["-uiScan", "\(Self.beerUnit),\(Self.beerPack),6925303770020,6901028075862", "-uiScanGap", "3"])
        tapAddPack(app)
        let notice = el(app, "addPack.notice")
        let expected = ["这是这个商品单个的码，不能当整箱码",
                        "这个码已经是这个商品的整箱码了，不用再加",
                        "这个码现在是「可口可乐 330ml」的整箱码，不挪过来。要挂到这里，先去「可口可乐 330ml」里把它删掉",
                        "这个码现在是「中华（硬）」的单件码，不能挂到这里"]
        for (i, text) in expected.enumerated() {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline, !(notice.exists && notice.label == text) { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            XCTAssertEqual(notice.label, text)
            if i == 2 { shot(app, "h08-3-taken") }
        }
        XCTAssertFalse(el(app, "page.linkPack").exists)
    }

    /// 没相机也能加（Codex 第 1 轮）：手输条码输一个没登记的完整码 →「用这个码」→ 05，商品固定是青岛啤酒
    func testAddPackManualNewCode() {
        let app = openEdit([])
        tapAddPack(app)
        app.buttons["scanner.manual"].tap()
        XCTAssertTrue(el(app, "manual.keypad").waitForExistence(timeout: 5))
        let pick = app.buttons["manual.pick"]
        keys(app, String(Self.newPack.prefix(7)))
        XCTAssertFalse(pick.isEnabled, "不够 8 位不能交")
        keys(app, String(Self.newPack.dropFirst(7)))
        XCTAssertEqual(pick.label, "用这个码")
        XCTAssertTrue(pick.isEnabled)
        shot(app, "h08-5-manual-new")
        pick.tap()
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 10))
        XCTAssertEqual(el(app, "linkPack.productName").label, "青岛啤酒 500ml")
    }

    /// 最大辅助字号：「加整箱码」滚到了点得到、不小于 56pt；扫码页的手输条码点得到
    func testAddPackLargestText() {
        let app = openEdit(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        tapAddPack(app)
        XCTAssertTrue(el(app, "scanner.manual").isHittable)
        shot(app, "h08-4-largest")
    }

    // MARK: H09 这箱单独卖

    /// 05「不是哪个商品的整箱，这箱单独卖」→ 回到 04a：单位预置「箱」（可改）、写明代价；填 ¥60 存好 → 卖出按 1 件（1 箱）
    func testWholePackSoldAsOwnProduct() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiProbe", "-uiRoute", "sell",
                               "-uiScan", Self.newPack, "-uiHoldDone"]
        app.launch()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 15))
        app.buttons["newProduct.pack"].tap()
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 5))
        let standalone = app.buttons["linkPack.standalone"]
        XCTAssertTrue(standalone.waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "linkPack.standaloneCost").label, "单独卖的话，卖这一箱不扣单瓶的库存，两边各记各的")
        shot(app, "h09-1-standalone")
        standalone.tap()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 5))
        XCTAssertTrue(el(app, "newProduct.wholePack").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["newProduct.unit.箱"].isSelected, "单位预置「箱」")
        app.buttons["newProduct.unit.条"].tap()
        XCTAssertTrue(app.buttons["newProduct.unit.条"].isSelected, "可改")
        app.buttons["newProduct.unit.箱"].tap()
        keys(app, "60")
        shot(app, "h09-2-register")
        app.buttons["newProduct.save"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "sell.total").label, "60.00 元")
        app.buttons["sell.commit"].tap()
        XCTAssertTrue(el(app, "sell.done").waitForExistence(timeout: 5))
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, ledger(app)["batches"] != "1" { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        let l = ledger(app)
        XCTAssertEqual(l["lastBase"], "-1", "按 1 件（1 箱）扣它自己的库存")
        XCTAssertEqual(l["upserts"], "1")
        XCTAssertEqual(l["links"], "0", "没挂成整箱码")
    }

    /// 进货入口（Codex 第 1 轮）：进货扫到新码 → 04a「这是整箱」→ 05 有「这箱单独卖」→ 回 04a，单位预置箱
    func testWholePackOfferedFromStockIn() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRoute", "stockIn",
                               "-uiScan", Self.newPack]
        app.launch()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 15))
        app.buttons["newProduct.pack"].tap()
        XCTAssertTrue(el(app, "page.linkPack").waitForExistence(timeout: 5))
        let standalone = app.buttons["linkPack.standalone"]
        XCTAssertTrue(standalone.waitForExistence(timeout: 5))
        standalone.tap()
        XCTAssertTrue(el(app, "newProduct.wholePack").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["newProduct.unit.箱"].isSelected, "单位预置「箱」")
        XCTAssertFalse(app.buttons["newProduct.save"].exists, "从进货进来必须走完 04b")
        keys(app, "60")
        let more = app.buttons["newProduct.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(el(app, "newProduct.qty").waitForExistence(timeout: 5), "进到 04b")
        XCTAssertTrue(app.staticTexts["货架上现在有几箱"].exists, "04b 按箱问数量")
        XCTAssertTrue(app.staticTexts["进价（每箱）"].exists, "04b 按箱问进价")
    }

    /// 码已经挂成别的商品的整箱码（夹具模拟另一台手机刚挂上）：「这箱单独卖」只提示去那个商品里删，留在 05、不挪
    func testWholePackTakenShowsNotice() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRoute", "sell",
                               "-uiScan", Self.newPack, "-uiPackTakenBy", "6901028075862"]
        app.launch()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 15))
        RunLoop.current.run(until: Date().addingTimeInterval(2))   // 等查名称回来、夹具把码挂上
        app.buttons["newProduct.pack"].tap()
        let standalone = app.buttons["linkPack.standalone"]
        XCTAssertTrue(standalone.waitForExistence(timeout: 5))
        standalone.tap()
        let notice = el(app, "linkPack.standaloneNotice")
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "这个码现在是「中华（硬）」的整箱码，要单独卖先去「中华（硬）」里删掉")
        XCTAssertTrue(el(app, "page.linkPack").exists)
        shot(app, "h09-3-taken")
    }
}
