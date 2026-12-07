import XCTest

/// S25 商品（11）、改商品（22）、待确认补全（22b）的界面（夹具，不连服务器；22b 用 `-uiReviewOutcome` 假通道）。
/// 对着真服务器的那几条（另一台手机用新价、服务器记的是 opening、stale）在 `S25LiveUITests`（scripts/s25-live.sh）。
@MainActor
final class S25UITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func launch(role: String = "family", extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", role, "-uiLargeText", "on", "-uiReviewGoods",
                               "-uiRoute", "products"] + extra
        app.launch()
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func reveal(_ app: XCUIApplication, _ e: XCUIElement) {
        let win = app.windows.firstMatch.frame
        for _ in 0..<10 where !(e.exists && e.isHittable && win.contains(e.frame)) { app.swipeUp(velocity: .slow) }
    }

    private func row(_ app: XCUIApplication, _ hex: String) -> XCUIElement {
        el(app, "products.row.5EED0000-0000-4000-8000-\(hex)")
    }

    private func chip(_ app: XCUIApplication, _ f: String) -> XCUIElement { el(app, "products.chip.\(f)") }

    /// 11：各标签的数（演示数据 6 样 + 2 样待确认）；点「快没货」只剩农夫山泉（库存 -2，写「没货了」）；「待确认」两样排在前面
    func testList11ChipsAndFilters() {
        let app = launch()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 10))
        XCTAssertTrue(chip(app, "all").waitForExistence(timeout: 5))
        XCTAssertEqual(chip(app, "all").label, "全部 8")
        XCTAssertEqual(chip(app, "needsReview").label, "待确认 2")
        XCTAssertEqual(chip(app, "lowStock").label, "快没货 1", "待确认的不算快没货（§14 S07-6）")
        XCTAssertEqual(chip(app, "noCost").label, "没进价 1")
        shot(app, "11-products")
        chip(app, "lowStock").tap()
        XCTAssertTrue(row(app, "000000000206").waitForExistence(timeout: 5))
        XCTAssertFalse(row(app, "000000000202").exists)
        XCTAssertTrue(row(app, "000000000206").staticTexts["没货了"].exists)
        chip(app, "needsReview").tap()
        XCTAssertTrue(row(app, "0000000003A1").waitForExistence(timeout: 5))
        XCTAssertTrue(row(app, "0000000003A1").staticTexts["进价和库存没填"].exists)
        XCTAssertTrue(row(app, "0000000003A2").staticTexts["卖出时自动建的"].exists)
        // 扫码枪 / 手输条码进搜索框也能找到
        chip(app, "all").tap()
        el(app, "products.search").tap()
        el(app, "products.search").typeText("6901035600023")
        XCTAssertTrue(row(app, "000000000202").waitForExistence(timeout: 5))
        XCTAssertFalse(row(app, "000000000204").exists)
    }

    /// 22：改卖价存好 → 列表上是新价；平均进价只读；删整箱码先确认；「不卖了」在最下面单独一行，点了先确认，停用后排到最后标「已停用」
    func testEdit22PriceDeletePackAndArchive() {
        let app = launch(extra: ["-uiProductsQuery", "青岛"])
        let beer = row(app, "000000000202")
        XCTAssertTrue(beer.waitForExistence(timeout: 10))
        beer.buttons["products.row.edit"].tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "edit.averageCost").label, "平均进价 4.20 元")
        shot(app, "22-edit")
        let price = app.textFields["edit.price"]
        price.tap()
        price.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "6.5")
        el(app, "edit.keyboardDone").tap()
        // 删整箱码：先确认，「不删了」什么都不动
        let pack = el(app, "edit.pack.6901035600023")
        reveal(app, pack)
        pack.buttons["edit.pack.delete"].tap()
        XCTAssertTrue(el(app, "confirm.sheet").waitForExistence(timeout: 5))
        el(app, "edit.unlink.cancel").tap()
        XCTAssertTrue(pack.waitForExistence(timeout: 5))
        let save = el(app, "edit.save")
        reveal(app, save)
        save.tap()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 5))
        XCTAssertTrue(beer.waitForExistence(timeout: 5))
        XCTAssertEqual(beer.descendants(matching: .any)["products.row.price"].firstMatch.label, "6.50 元")
        // 不卖了
        beer.buttons["products.row.edit"].tap()
        let archive = el(app, "edit.archive")
        reveal(app, archive)
        let saveFrame = el(app, "edit.save").frame
        XCTAssertGreaterThan(archive.frame.minY, saveFrame.maxY, "「不卖了」在「存好」下面单独一行")
        archive.tap()
        XCTAssertTrue(el(app, "confirm.sheet").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "confirm.title").label, "不卖了？")
        shot(app, "22-archive-confirm")
        el(app, "edit.archive.ok").tap()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 5))
        XCTAssertTrue(beer.waitForExistence(timeout: 5))
        XCTAssertTrue(beer.staticTexts["已停用"].exists)
        el(app, "products.search.clear").tap()
        XCTAssertEqual(chip(app, "all").label, "全部 7")
    }

    /// 22b：进价必填；账面数变了（stale）弹「账上现在是 5 袋」，确认后存好，「待确认」数减一
    func testReview22bStaleThenDone() {
        let app = launch(extra: ["-uiReviewOutcome", "stale"])
        XCTAssertTrue(chip(app, "needsReview").waitForExistence(timeout: 10))
        XCTAssertEqual(chip(app, "needsReview").label, "待确认 2")
        let a = row(app, "0000000003A1")
        a.buttons["products.row.edit"].tap()
        XCTAssertTrue(el(app, "page.productReview").waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["收银员登记的，补全后就不再提醒"].waitForExistence(timeout: 5))
        el(app, "review.save").tap()
        XCTAssertTrue(el(app, "review.error").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "review.error").label, "进价要填（真是白拿的填 0）")
        let cost = app.textFields["review.cost"]
        cost.tap()
        cost.typeText("3.2")
        el(app, "review.keyboardDone").tap()
        // t-21：22b 的卖价、进价也是上下排
        XCTAssertGreaterThanOrEqual(cost.frame.minY, app.textFields["review.price"].frame.maxY, "进价在卖价下面一行")
        shot(app, "22b-review")
        el(app, "review.save").tap()
        XCTAssertTrue(el(app, "confirm.sheet").waitForExistence(timeout: 5))
        XCTAssertTrue(el(app, "confirm.title").label.hasPrefix("账上现在是 5 袋"))
        shot(app, "22b-stale")
        el(app, "review.stale.ok").tap()
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 10))
        XCTAssertTrue(chip(app, "needsReview").waitForExistence(timeout: 5))
        let n = NSPredicate(format: "label == %@", "待确认 1")
        expectation(for: n, evaluatedWith: chip(app, "needsReview"))
        waitForExpectations(timeout: 5)
    }

    /// t-21：22 的「卖多少钱」「平均进价」一律上下排，不跟着金额位数变（原来 ¥5.00 并排、¥11.00 换行）。
    /// 标准字号最宽松，原来这里一位数是并排的；大字、最大辅助字号也各看一遍。没进价（能点的框）和有进价（只读框）两种都看；
    /// 把卖价改成三位数，进价框的位置和宽度不动。每次用搜索框里的字只留一样商品（小屏、大字下列表是懒加载，往下的行不在树里）
    func testEdit22PriceAndCostAlwaysStacked() {
        let modes: [(name: String, large: String, extra: [String])] = [
            ("standard", "off", []),
            ("large", "on", []),
            ("ax-max", "on", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for mode in modes {
            func open(_ query: String, _ hex: String) -> XCUIApplication {
                let app = XCUIApplication()
                app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", mode.large, "-uiRoute", "products",
                                       "-uiCostFillGoods", "-uiProductsQuery", query] + mode.extra
                app.launch()
                let r = row(app, hex)
                XCTAssertTrue(r.waitForExistence(timeout: 10), "\(mode.name) \(query)")
                r.buttons["products.row.edit"].tap()
                XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
                return app
            }
            func assertStacked(_ app: XCUIApplication, _ cost: XCUIElement, _ what: String) -> CGRect {
                let price = app.textFields["edit.price"]
                XCTAssertTrue(cost.waitForExistence(timeout: 5))
                XCTAssertGreaterThanOrEqual(cost.frame.minY, price.frame.maxY, "\(mode.name) \(what)：进价在卖价下面一行")
                XCTAssertGreaterThan(cost.frame.width, app.windows.firstMatch.frame.width * 0.7, "\(mode.name) \(what)：进价占一整行")
                return cost.frame
            }
            // 雪碧 ¥3.00，没进价
            var app = open("雪碧", "0000000003B1")
            let before = assertStacked(app, el(app, "edit.fillCost"), "没进价 一位数")
            shot(app, "t21-edit-fill-1digit-\(mode.name)")
            let price = app.textFields["edit.price"]
            price.tap()
            price.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "118.5")
            el(app, "edit.keyboardDone").tap()
            let after = assertStacked(app, el(app, "edit.fillCost"), "没进价 三位数")
            XCTAssertEqual(before.minX, after.minX, accuracy: 0.5)
            XCTAssertEqual(before.width, after.width, accuracy: 0.5, "\(mode.name)：金额位数变了，进价框不跟着变")
            shot(app, "t21-edit-fill-3digit-\(mode.name)")
            app.terminate()
            // 青岛，有进价（只读框）
            app = open("青岛", "000000000202")
            _ = assertStacked(app, el(app, "edit.averageCost"), "有进价")
            shot(app, "t21-edit-avg-\(mode.name)")
            app.terminate()
        }
    }

    /// 22b 自动建的（卖价 0）：卖价框是空的，先填卖价；没网不发请求，只提示要联网
    func testReview22bAutoCreatedNeedsPriceAndNetwork() {
        let app = launch()   // 夹具没有网络服务：和没网一样
        let b = row(app, "0000000003A2")
        XCTAssertTrue(b.waitForExistence(timeout: 10))
        b.buttons["products.row.edit"].tap()
        XCTAssertTrue(el(app, "page.productReview").waitForExistence(timeout: 5))
        XCTAssertTrue(el(app, "review.barcode").exists, "没有单件码的让人挂一个")
        let cost = app.textFields["review.cost"]
        cost.tap()
        cost.typeText("1")
        el(app, "review.keyboardDone").tap()
        el(app, "review.save").tap()
        XCTAssertEqual(el(app, "review.error").label, "先填卖多少钱")
        let price = app.textFields["review.price"]
        price.tap()
        price.typeText("2")
        el(app, "review.keyboardDone").tap()
        el(app, "review.save").tap()
        XCTAssertEqual(el(app, "review.error").label, "要联网才能补全，连上网再点")
        XCTAssertTrue(el(app, "page.productReview").exists, "没网留在这一页")
    }

    // MARK: H05 补进价（T40）

    private func back(_ app: XCUIApplication) {
        app.buttons.matching(NSPredicate(format: "label == '返回'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
    }

    /// 从 11「没进价」进雪碧（账上 7 瓶、没进价）→ 22 平均进价是能点的「没填 · 点这里填进价」→ 补进价：数量默认 7，填 ¥12.50 →
    /// 存好回到 22，平均进价 ¥12.50（只读）→ 回 11，「没进价」少一样、雪碧不在里面了。大字模式（launch 默认）下入口和「存好」都点得到
    func testCostFill22FromNoCostList() {
        let app = launch(extra: ["-uiCostFillGoods", "-uiReviewOutcome", "applied", "-uiProductsFilter", "noCost"])
        XCTAssertTrue(chip(app, "noCost").waitForExistence(timeout: 10))
        XCTAssertEqual(chip(app, "noCost").label, "没进价 2", "农夫山泉 + 雪碧")
        let sprite = row(app, "0000000003B1")
        XCTAssertTrue(sprite.waitForExistence(timeout: 5))
        sprite.buttons["products.row.edit"].tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let entry = el(app, "edit.fillCost")
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "edit.averageCost").exists, "没进价时不是只读框")
        XCTAssertEqual(entry.label, "平均进价没填，点这里填进价")
        XCTAssertTrue(entry.isHittable)
        XCTAssertGreaterThanOrEqual(entry.frame.height, 56)
        shot(app, "h05-1-entry")
        entry.tap()
        XCTAssertTrue(el(app, "page.costFill").waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["costFill.counted"].value as? String, "7", "默认账上的数")
        XCTAssertTrue(app.staticTexts["填了以后，之前没进价卖掉的那些也会补上成本"].exists)
        let cost = app.textFields["costFill.cost"]
        cost.tap()
        cost.typeText("12.50")
        el(app, "costFill.keyboardDone").tap()
        let save = el(app, "costFill.save")
        XCTAssertTrue(save.isHittable)
        shot(app, "h05-2-form")
        save.tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 10))
        let avg = el(app, "edit.averageCost")
        XCTAssertTrue(avg.waitForExistence(timeout: 5))
        XCTAssertEqual(avg.label, "平均进价 12.50 元")
        XCTAssertFalse(el(app, "edit.fillCost").exists, "填了以后照旧只读")
        shot(app, "h05-3-saved")
        back(app)
        XCTAssertTrue(el(app, "page.products").waitForExistence(timeout: 5))
        let n = NSPredicate(format: "label == %@", "没进价 1")
        expectation(for: n, evaluatedWith: chip(app, "noCost"))
        waitForExpectations(timeout: 5)
        XCTAssertFalse(sprite.exists, "「没进价」里没有它了")
        XCTAssertTrue(row(app, "000000000206").exists)
    }

    /// 最大辅助字号 + 大字模式：入口和「存好」都在屏幕里点得到；农夫山泉账上 −2，数量从 0 起；进价填 0 先问「进价是 0 元，确定吗？」，
    /// 「再改改」留在这一页；没网络服务时（夹具）确认后只提示要联网
    func testCostFillZeroAsksAndLargestText() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRoute", "products",
                               "-uiProductsFilter", "noCost",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let water = row(app, "000000000206")
        XCTAssertTrue(water.waitForExistence(timeout: 10))
        let edit = water.buttons["products.row.edit"]
        reveal(app, edit)
        edit.tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let entry = el(app, "edit.fillCost")
        reveal(app, entry)
        XCTAssertTrue(entry.isHittable, "最大字号下入口点得到")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(entry.frame))
        shot(app, "h05-4-entry-largest")
        entry.tap()
        XCTAssertTrue(el(app, "page.costFill").waitForExistence(timeout: 5))
        let counted = app.textFields["costFill.counted"]
        reveal(app, counted)
        XCTAssertEqual(counted.value as? String, "0", "账上 −2：从 0 起")
        let plus = el(app, "costFill.counted.plus")
        XCTAssertTrue(plus.isHittable)
        plus.tap(); plus.tap()
        XCTAssertEqual(counted.value as? String, "2")
        let save = el(app, "costFill.save")
        XCTAssertTrue(save.isHittable, "「存好」在屏幕底部固定，最大字号下也点得到")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(save.frame))
        let cost = app.textFields["costFill.cost"]
        reveal(app, cost)
        cost.tap()
        cost.typeText("0")
        el(app, "costFill.keyboardDone").tap()
        shot(app, "h05-5-form-largest")
        save.tap()
        XCTAssertTrue(app.alerts["进价是 0 元，确定吗？"].waitForExistence(timeout: 5))
        shot(app, "h05-6-zero-confirm")
        app.alerts.buttons["再改改"].tap()
        XCTAssertTrue(el(app, "page.costFill").exists)
        save.tap()
        XCTAssertTrue(app.alerts["进价是 0 元，确定吗？"].waitForExistence(timeout: 5))
        app.alerts.buttons["确定，是 0 元"].tap()
        let err = el(app, "costFill.error")
        XCTAssertTrue(err.waitForExistence(timeout: 5))
        XCTAssertEqual(err.label, "要联网才能补进价，连上网再点")
        XCTAssertTrue(el(app, "page.costFill").exists, "没网留在这一页")
    }

    /// 收银员：没有商品页（入口按能力，硬塞路由也只出「用不了」）
    func testCashierHasNoProductsPage() {
        let app = launch(role: "cashier")
        XCTAssertTrue(el(app, "page.denied").waitForExistence(timeout: 10))
        XCTAssertFalse(el(app, "page.products").exists)
    }
}
