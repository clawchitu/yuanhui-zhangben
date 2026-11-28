import XCTest

/// §14 H04（黄总 11/28 第 3 项）：卖出清单每一行本单临时改单价。码由 Debug 的 FakeScanner 喂进扫码层，
/// 记账结果读调试探针 `debug.ledger`（`opPrices` 是 outbox 里最后一笔 sale_batch 各行的 `unit_price_fen`，按扫进来的先后）。
/// 口径 B：改后的价当这一行的原价（不算优惠），七折 / 多了 / 0 元问一次；口径 C：收银员也能改。
@MainActor
final class LinePriceUITests: XCTestCase {
    static let beer = "6901035600016", erguotou = "6901234500011"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String], role: String = "family") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", role, "-uiLargeText", "on", "-uiProbe", "-uiRoute", "sell"] + extra
        app.launch()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 10))
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func ledger(_ app: XCUIApplication) -> [String: String] {
        var out: [String: String] = [:]
        for part in el(app, "debug.ledger").label.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    private func wait(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                      _ ok: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ok() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("等不到：\(what)", file: file, line: line)
    }

    private func waitItems(_ app: XCUIApplication, _ n: Int) {
        wait("一共 \(n) 件") { el(app, "sell.itemCount").label == "一共 \(n) 件" }
    }

    private func waitTotal(_ app: XCUIApplication, _ yuan: String, file: StaticString = #filePath, line: UInt = #line) {
        wait("合计 \(yuan)", file: file, line: line) { el(app, "sell.total").label == "\(yuan) 元" }
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "h04-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    private func priceButton(_ app: XCUIApplication, _ code: String) -> XCUIElement { app.buttons["sell.price.\(code)"] }

    /// 某一行的小计（按行容器找：这一行里有这个码的单价按钮）
    private func subtotal(_ app: XCUIApplication, _ code: String) -> String {
        let row = app.descendants(matching: .any).matching(identifier: "sell.line").allElementsBoundByIndex
            .first { $0.buttons["sell.price.\(code)"].exists }
        return row?.descendants(matching: .any)["sell.subtotal"].firstMatch.label ?? "-"
    }

    private func openPanel(_ app: XCUIApplication, _ code: String) {
        priceButton(app, code).tap()
        XCTAssertTrue(el(app, "page.linePrice").waitForExistence(timeout: 5), "改价面板弹出来")
    }

    /// 键盘上按一串数（先按几下删除清掉输入框里原有的字）
    private func type(_ app: XCUIApplication, _ s: String, clear: Int = 0) {
        for _ in 0..<clear { app.buttons["删除"].firstMatch.tap() }
        for ch in s { app.buttons[ch == "." ? "点" : String(ch)].firstMatch.tap() }
    }

    /// 扫二锅头（¥25.00）、青岛（¥6.00）→ 点最上面那一行（二锅头）的单价 → 改成 ¥20 → 小计、合计变，行上写「原 ¥25.00」；
    /// 抹零到 ¥25 → 再改成 ¥15（不到七折，问一次，「再改改」再输一次「确定」）→ 抹的零取消、出黄条 → 再抹到 ¥20 → 记账，
    /// outbox 那单的行价是改后的价、实收 2000
    func testChangeLinePriceThenDiscountThenCommit() {
        let app = launch(["-uiScan", [Self.beer, Self.erguotou].joined(separator: ",")])
        waitItems(app, 2)
        waitTotal(app, "31.00")
        let price = priceButton(app, Self.erguotou)
        XCTAssertTrue(price.waitForExistence(timeout: 5))
        XCTAssertEqual(price.label, "单价 25.00 元")
        XCTAssertGreaterThanOrEqual(price.frame.height, 56 - 0.5, "点按区不小于 56pt")
        XCTAssertGreaterThanOrEqual(price.frame.width, 56 - 0.5)

        openPanel(app, Self.erguotou)
        XCTAssertEqual(el(app, "linePrice.title").label, "这一单 牛栏山二锅头 500ml 卖多少钱一瓶")
        XCTAssertEqual(el(app, "linePrice.listed").label, "25.00 元", "显示原卖价")
        XCTAssertFalse(app.buttons["linePrice.restore"].isEnabled, "没改过价：恢复原价不能按")
        XCTAssertFalse(app.buttons["linePrice.submit"].isEnabled, "没输不能定")
        type(app, "20")
        XCTAssertEqual(el(app, "linePrice.input").label, "单价 20 元")
        shot(app, "panel")
        app.buttons["linePrice.submit"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        waitTotal(app, "26.00")
        wait("二锅头的单价按钮写着改过价") { self.priceButton(app, Self.erguotou).label == "单价 20.00 元，原价 25.00 元，改过价" }
        XCTAssertEqual(subtotal(app, Self.erguotou), "小计 20.00 元")
        XCTAssertEqual(subtotal(app, Self.beer), "小计 6.00 元")
        XCTAssertTrue(app.staticTexts["（原 ¥25.00）"].exists, "行上一眼看出改过价")
        XCTAssertFalse(el(app, "sell.discountAmount").exists, "行改价不算优惠")
        XCTAssertFalse(el(app, "sell.notice").exists, "没抹零：改价不出黄条")
        shot(app, "changed-row")

        // 抹零到 ¥25
        app.buttons["sell.discount"].tap()
        XCTAssertTrue(el(app, "page.discount").waitForExistence(timeout: 5))
        type(app, "25")
        app.buttons["discount.submit"].tap()
        waitTotal(app, "25.00")

        // 再改成 ¥15：不到七折（卖价 ¥25.00 的七折是 ¥17.50），问一次
        openPanel(app, Self.erguotou)
        XCTAssertTrue(app.buttons["linePrice.restore"].isEnabled, "改过价：恢复原价能按")
        XCTAssertEqual(el(app, "linePrice.input").label, "单价 20 元", "输入框里是改后的价")
        type(app, "15", clear: 2)
        app.buttons["linePrice.submit"].tap()
        XCTAssertTrue(el(app, "page.linePriceConfirm").waitForExistence(timeout: 5), "低于七折弹确认")
        XCTAssertEqual(el(app, "linePrice.confirm.detail").label, "比卖价 ¥25.00 少了 ¥10.00，不到七折，是不是按错了？")
        XCTAssertEqual(app.buttons["linePrice.confirm"].label, "确定，就卖 ¥15.00")
        shot(app, "below-70-confirm")
        app.buttons["linePrice.refill"].tap()
        XCTAssertTrue(el(app, "linePrice.keypad").waitForExistence(timeout: 5), "再改改：回到键盘")
        type(app, "15")
        app.buttons["linePrice.submit"].tap()
        XCTAssertTrue(app.buttons["linePrice.confirm"].waitForExistence(timeout: 5))
        app.buttons["linePrice.confirm"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        waitTotal(app, "21.00")
        XCTAssertTrue(el(app, "sell.notice").waitForExistence(timeout: 3), "改价后抹的零取消，出黄条")
        XCTAssertTrue(el(app, "sell.notice").label.contains("刚才抹的零取消了"))
        XCTAssertEqual(subtotal(app, Self.erguotou), "小计 15.00 元")

        // 再抹零到 ¥20 → 记账
        app.buttons["sell.discount"].tap()
        XCTAssertTrue(el(app, "page.discount").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "discount.list").label, "21.00 元", "抹零面板的原价是改价后的合计")
        type(app, "20")
        app.buttons["discount.submit"].tap()
        waitTotal(app, "20.00")
        XCTAssertTrue(el(app, "sell.discountAmount").label.contains("1.00"), "优惠只有抹掉的 ¥1.00")
        app.buttons["sell.commit"].tap()
        wait("记上一笔") { self.ledger(app)["batches"] == "1" }
        let l = ledger(app)
        XCTAssertEqual(l["opPrices"], "600|1500", "outbox 那单的行价：青岛 6.00 不变、二锅头是改后的 15.00")
        XCTAssertEqual(l["opPaid"], "2000")
        XCTAssertEqual(l["lastList"], "2100")
        XCTAssertEqual(l["lastPaid"], "2000")
    }

    /// 改过价的行点「+」加一件按改后的价（再扫同码并进这一行由 ShopCore / SellModel 单测钉住）；「恢复原价」回到卖价；
    /// 「不改了」什么都不动
    func testPlusKeepsChangedPriceAndRestore() {
        let app = launch(["-uiScan", Self.erguotou])
        waitItems(app, 1)
        openPanel(app, Self.erguotou)
        type(app, "20")
        app.buttons["linePrice.submit"].tap()
        waitTotal(app, "20.00")
        let stepper = el(app, "sell.qty.focus")
        let size = stepper.frame.size
        stepper.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: size.width - 28, dy: size.height / 2)).tap()   // 右端的「+」
        waitItems(app, 2)
        waitTotal(app, "40.00")
        XCTAssertEqual(subtotal(app, Self.erguotou), "小计 40.00 元", "加一件按改后的价")
        openPanel(app, Self.erguotou)
        app.buttons["linePrice.restore"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        waitTotal(app, "50.00")
        XCTAssertEqual(priceButton(app, Self.erguotou).label, "单价 25.00 元")
        // 「不改了」什么都不动
        openPanel(app, Self.erguotou)
        type(app, "1")
        app.buttons["linePrice.cancel"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        waitTotal(app, "50.00")
    }

    /// 改成 0 元：问一次「卖价是 0 元，确定吗？」
    func testZeroPriceAsksOnce() {
        let app = launch(["-uiScan", [Self.beer, Self.erguotou].joined(separator: ",")])
        waitItems(app, 2)
        openPanel(app, Self.beer)
        type(app, "0")
        app.buttons["linePrice.submit"].tap()
        XCTAssertTrue(el(app, "page.linePriceConfirm").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "linePrice.confirm.title").label, "卖价是 0 元，确定吗？")
        app.buttons["linePrice.confirm"].tap()
        waitTotal(app, "25.00")
    }

    /// 收银员也能改（负责人定的 C）；记账后 outbox 那单的行价是改后的价
    func testCashierCanChangeLinePrice() {
        let app = launch(["-uiScan", [Self.beer, Self.erguotou].joined(separator: ",")], role: "cashier")
        waitItems(app, 2)
        openPanel(app, Self.erguotou)
        type(app, "22")
        app.buttons["linePrice.submit"].tap()
        XCTAssertTrue(el(app, "page.sell").waitForExistence(timeout: 5))
        waitTotal(app, "28.00")
        XCTAssertTrue(app.staticTexts["（原 ¥25.00）"].exists)
        shot(app, "cashier")
        app.buttons["sell.commit"].tap()
        wait("记上一笔") { self.ledger(app)["batches"] == "1" }
        XCTAssertEqual(ledger(app)["opPrices"], "600|2200")
        XCTAssertEqual(ledger(app)["opPaid"], "2800")
    }
}
