import XCTest

/// H06（T44）：11 商品页搜索框右边的「扫码找商品」。扫码 sheet 复用盘点页那套相机区 + 扫码枪 + 手输条码；
/// 码由 `FakeScanner` 在 sheet 出现后（`-uiScanDelay`）当扫码枪喂进去。
@MainActor
final class ProductsScanUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func launch(scan: String?, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiReviewGoods", "-uiRoute", "products"]
        if let scan { args += ["-uiScan", scan, "-uiScanDelay", "1.5"] }
        app.launchArguments = args + extra
        app.launch()
        return app
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
                      _ ok: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ok() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("等不到：\(what)", file: file, line: line)
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func openScan(_ app: XCUIApplication) {
        let button = el(app, "products.scan")
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertEqual(button.label, "扫码找商品")
        XCTAssertGreaterThanOrEqual(button.frame.height, 56)
        XCTAssertGreaterThanOrEqual(button.frame.width, 56)
        button.tap()
        XCTAssertTrue(el(app, "page.productsScan").waitForExistence(timeout: 5))
    }

    /// ① 扫单件码 → 关 sheet，打开青岛啤酒的 22
    func testScanUnitCodeOpensEditPage() {
        let app = launch(scan: "6901035600016")
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 10))
        shot(app, "h06-1-button")
        openScan(app)
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["edit.name"].value as? String, "青岛啤酒 500ml")
        XCTAssertFalse(el(app, "page.productsScan").exists, "sheet 关掉了")
        // 返回到 11
        app.buttons.matching(NSPredicate(format: "label == '返回'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 5))
    }

    /// ② 扫整箱码 → 同一个商品的 22（整箱码卡片在页面上）
    func testScanPackCodeOpensSameProduct() {
        let app = launch(scan: "6901035600023")
        openScan(app)
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["edit.name"].value as? String, "青岛啤酒 500ml")
        XCTAssertTrue(el(app, "edit.pack.6901035600023").exists)
    }

    /// 待确认商品的码 → 22b（和列表上点「改」一样）
    func testScanReviewCodeOpensReviewPage() {
        let app = launch(scan: "6920000000017")
        openScan(app)
        XCTAssertTrue(el(app, "page.productReview").waitForExistence(timeout: 8))
    }

    /// ③ 没登记的码 →「这个码还没登记」；「接着扫」回到取景框；再扫一次点「去登记」→ 04a（中性，存好只回商品页）
    func testScanUnregisteredOffersRegistration() {
        // -uiNewName / -uiNewPrice：04a 预填名称和卖价（S18 夹具），直接点「存好」
        let app = launch(scan: "6999999999999,6999999999999",
                         extra: ["-uiScanGap", "5", "-uiNewName", "H06 测试新品", "-uiNewPrice", "7.5"])
        openScan(app)
        let unknown = el(app, "productsScan.unknown")
        XCTAssertTrue(unknown.waitForExistence(timeout: 8))
        XCTAssertEqual(unknown.label, "这个码还没登记")
        XCTAssertEqual(el(app, "productsScan.code").label, "条码 6999999999999")
        XCTAssertTrue(el(app, "productsScan.register").isHittable)
        shot(app, "h06-3-unregistered")
        el(app, "productsScan.again").tap()
        XCTAssertTrue(el(app, "productsScan.hint").waitForExistence(timeout: 3))
        // 夹具 5 秒后再喂一次同一个码
        XCTAssertTrue(unknown.waitForExistence(timeout: 8))
        el(app, "productsScan.register").tap()
        XCTAssertTrue(el(app, "page.newProduct").waitForExistence(timeout: 8))
        XCTAssertFalse(el(app, "page.productsScan").exists)
        let save = el(app, "newProduct.save")
        XCTAssertTrue(save.exists)
        XCTAssertEqual(save.label, "存好", "从商品页登记不写「接着卖」")
        XCTAssertFalse(el(app, "newProduct.pack").exists, "中性 04a 不带整箱码入口")
        // 存好 → 回到 11，搜索框填上这个码、定位到新商品（Opus #87 r1 必须修 1）
        wait("名称、卖价预填好，存好能点") { save.isEnabled }
        save.tap()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 8), "存好回到商品页")
        XCTAssertFalse(el(app, "page.newProduct").exists)
        let search = app.textFields["products.search"]
        wait("搜索框填上这个码") { (search.value as? String) == "6999999999999" }
        let row = app.descendants(matching: .any).matching(identifier: "products.row.name").allElementsBoundByIndex
        XCTAssertEqual(row.count, 1, "只剩新商品一行")
        XCTAssertEqual(row.first?.label, "H06 测试新品")
        shot(app, "h06-5-registered")
    }

    /// ④ 最大辅助字号 + 大字模式：搜索框和扫码按钮都在屏幕里点得到；扫码按钮缩成图标
    func testLargestTextSearchAndScanBothTappable() {
        let app = launch(scan: nil, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let search = app.textFields["products.search"], scan = el(app, "products.scan")
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        let win = app.windows.firstMatch.frame
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(scan.isHittable)
        XCTAssertTrue(win.contains(search.frame) && win.contains(scan.frame))
        XCTAssertGreaterThan(search.frame.width, 150, "搜索框没被挤掉")
        XCTAssertGreaterThanOrEqual(scan.frame.height, 56)
        shot(app, "h06-4-largest")
        search.tap()
        search.typeText("青岛")
        XCTAssertTrue(el(app, "products.row.5EED0000-0000-4000-8000-000000000202").waitForExistence(timeout: 5))
        scan.tap()
        XCTAssertTrue(el(app, "page.productsScan").waitForExistence(timeout: 5))
        XCTAssertTrue(el(app, "scanner.manual").isHittable, "sheet 里手输条码点得到")
        shot(app, "h06-2-sheet-largest")
    }
}
