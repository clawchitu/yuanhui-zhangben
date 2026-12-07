import XCTest

/// H10 换购的界面验收：首页「换购」按钮、输入面板、「刚记的」、撤销、记的账里的换购卡。
/// 全部用夹具（内存库 + 演示数据，时间固定在 2026-11-19 19:48），不需要服务器。
@MainActor
final class RedeemUITests: XCTestCase {
    private static let maxAXSize = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(_ args: [String], page: String = "page.home") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = (args.contains("-uiLargeText") ? [] : ["-uiLargeText", "on"]) + args
        app.launch()
        XCTAssertTrue(el(app, page).waitForExistence(timeout: 15), page)
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func card(_ app: XCUIApplication, _ i: Int) -> XCUIElement { el(app, "records.card.\(i)") }

    private func openPanel(_ app: XCUIApplication) {
        let b = app.buttons["home.redeem"]
        XCTAssertTrue(b.waitForExistence(timeout: 5), "首页有「换购」")
        b.tap()
        XCTAssertTrue(el(app, "page.redeem").waitForExistence(timeout: 5), "面板弹出来")
    }

    private func key(_ app: XCUIApplication, _ keys: String) {
        for ch in keys {
            let label = ch == "." ? "点" : ch == "<" ? "删除" : String(ch)
            app.buttons[label].firstMatch.tap()
        }
    }

    private func amount(_ app: XCUIApplication) -> String { el(app, "redeem.amount").label }
    private func submit(_ app: XCUIApplication) -> XCUIElement { app.buttons["redeem.submit"] }
    private func recent(_ app: XCUIApplication) -> XCUIElement { el(app, "home.records") }

    /// ① 家用首页有「换购」；快捷键只填数、不记账；再点一个是替换不是累加；「记一笔」后回首页，「刚记的」是「换购 ¥15.00」
    func testQuickKeysOnlyFillAndSubmitRecords() {
        let app = launch(["-uiFixture", "home", "-uiRecords", "none"])
        XCTAssertFalse(el(app, "home.recent").exists, "一笔都没有")
        XCTAssertGreaterThanOrEqual(app.buttons["home.redeem"].frame.height, 56, "点按区高度")
        XCTAssertTrue(app.buttons["home.sell"].exists && app.buttons["home.stockIn"].exists && app.buttons["home.reports"].exists)
        openPanel(app)
        XCTAssertEqual(el(app, "redeem.title").label, "换购, 收了多少钱？")
        el(app, "redeem.quick.8").tap()
        XCTAssertEqual(amount(app), "¥8.00")
        XCTAssertEqual(submit(app).label, "记一笔 ¥8.00")
        XCTAssertTrue(el(app, "page.redeem").exists, "点快捷键不收面板")
        el(app, "redeem.cancel").tap()
        XCTAssertTrue(app.buttons["home.redeem"].waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "home.recent").waitForExistence(timeout: 1), "点「8 元」只填数，没有记账")

        openPanel(app)
        XCTAssertEqual(amount(app), "还没输金额", "重新打开是空的")
        el(app, "redeem.quick.8").tap()
        el(app, "redeem.quick.15").tap()
        XCTAssertEqual(amount(app), "¥15.00", "替换成 15，不是 23")
        XCTAssertFalse(el(app, "home.recent").exists)
        submit(app).tap()
        XCTAssertTrue(recent(app).waitForExistence(timeout: 5), "面板收起，回首页")
        XCTAssertFalse(el(app, "page.redeem").exists)
        let label = recent(app).label
        XCTAssertTrue(label.contains("19:48") && label.contains("换购") && label.contains("15.00"), label)
        XCTAssertFalse(label.contains("样"), "换购不显示「N 样」：\(label)")
        XCTAssertTrue(app.buttons["home.undo"].exists, "带「记错了」")
    }

    /// ② 手输 2.5 → ¥2.50；第三位小数输不进；整数最多 4 位；空和 0 时「记一笔」点不了
    func testManualInputRules() {
        let app = launch(["-uiFixture", "home", "-uiRecords", "none"])
        openPanel(app)
        XCTAssertFalse(submit(app).isEnabled, "空的不能记")
        XCTAssertEqual(submit(app).label, "记一笔")
        key(app, "0")
        XCTAssertFalse(submit(app).isEnabled, "0 元不能记")
        key(app, ".00")
        XCTAssertEqual(amount(app), "¥0.00")
        XCTAssertFalse(submit(app).isEnabled, "0.00 也不能记")
        key(app, "<<<<2.5")
        XCTAssertEqual(amount(app), "¥2.50")
        XCTAssertEqual(submit(app).label, "记一笔 ¥2.50")
        XCTAssertTrue(submit(app).isEnabled)
        key(app, "59")
        XCTAssertEqual(amount(app), "¥2.55", "第三位小数输不进")
        key(app, "<<<<12345")
        XCTAssertEqual(amount(app), "¥1234.00", "整数位最多 4 位")
        key(app, "<<<<2.5")
        submit(app).tap()
        XCTAssertTrue(recent(app).waitForExistence(timeout: 5))
        XCTAssertTrue(recent(app).label.contains("2.50"), recent(app).label)
    }

    /// ③ 满 ¥100 先问一句：「再改改」留在面板、没记；「记上」入账
    func testAsksBeforeRecordingHundredOrMore() {
        let app = launch(["-uiFixture", "home", "-uiRecords", "none"])
        openPanel(app)
        key(app, "150")
        submit(app).tap()
        let alert = app.alerts["换购 ¥150.00，确定吗？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["再改改"].tap()
        XCTAssertTrue(el(app, "page.redeem").exists, "留在面板")
        XCTAssertEqual(amount(app), "¥150.00", "数还在")
        el(app, "redeem.cancel").tap()
        XCTAssertTrue(app.buttons["home.redeem"].waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "home.recent").waitForExistence(timeout: 1), "「再改改」没有记账")

        openPanel(app)
        key(app, "150")
        submit(app).tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["记上"].tap()
        XCTAssertTrue(recent(app).waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "page.redeem").exists, "记上以后面板收起")
        XCTAssertTrue(recent(app).label.contains("换购") && recent(app).label.contains("150.00"), recent(app).label)
    }

    /// ④ 「记错了」→ 08 单笔样式「撤销这一笔」→ 记的账里划线、「已撤销」；回首页「刚记的」换回上一笔卖出
    func testUndoFromHome() {
        let app = launch(["-uiFixture", "home", "-uiRecords"])
        XCTAssertTrue(recent(app).label.contains("卖出"), recent(app).label)
        openPanel(app)
        el(app, "redeem.quick.8").tap()
        submit(app).tap()
        XCTAssertTrue(app.buttons["home.undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(recent(app).label.contains("换购"), recent(app).label)
        app.buttons["home.undo"].tap()
        XCTAssertTrue(el(app, "undo.sheet").waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["撤销这一笔？"].exists)
        XCTAssertEqual(el(app, "undo.subtitle").label, "19:48 柜台手机记的换购，收了 ¥8.00")
        XCTAssertFalse(el(app, "undo.line.0").exists, "单笔样式，没有「只撤这样」")
        XCTAssertEqual(el(app, "undo.all").label, "撤销这一笔")
        el(app, "undo.all").tap()
        XCTAssertTrue(card(app, 0).descendants(matching: .any)["records.voided"].waitForExistence(timeout: 5), "换购卡划线仍可见")
        XCTAssertTrue(card(app, 0).descendants(matching: .any)["records.redeem"].exists)
        XCTAssertFalse(card(app, 0).buttons["records.undo"].exists, "撤过的撤不了第二次")
        XCTAssertEqual(el(app, "records.notice").label, "撤销了")
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(recent(app).waitForExistence(timeout: 5))
        XCTAssertTrue(recent(app).label.contains("卖出") && recent(app).label.contains("19:32"), "撤掉的换购不再是「刚记的」：\(recent(app).label)")
    }

    /// ⑤ 收银员首页也有「换购」，能记、能撤本机当天的
    func testCashierRecordsAndUndoesOwn() {
        let app = launch(["-uiFixture", "home", "-uiRole", "cashier", "-uiRecords"])
        XCTAssertFalse(app.buttons["home.stockIn"].exists)
        openPanel(app)
        el(app, "redeem.quick.5").tap()
        submit(app).tap()
        XCTAssertTrue(app.buttons["home.undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(recent(app).label.contains("换购") && recent(app).label.contains("5.00"), recent(app).label)
        recent(app).tap()
        XCTAssertTrue(el(app, "page.records").waitForExistence(timeout: 5))
        XCTAssertTrue(card(app, 0).descendants(matching: .any)["records.redeem"].exists, "我今天记的里有换购卡")
        XCTAssertFalse(el(app, "records.device").exists, "收银员卡片不写手机名")
        card(app, 0).buttons["records.undo"].tap()
        XCTAssertTrue(el(app, "undo.all").waitForExistence(timeout: 5))
        el(app, "undo.all").tap()
        XCTAssertTrue(card(app, 0).descendants(matching: .any)["records.voided"].waitForExistence(timeout: 5))
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(recent(app).waitForExistence(timeout: 5))
        XCTAssertFalse(recent(app).label.contains("换购"), recent(app).label)
    }

    /// ⑥ 系统最大辅助字号（大字 / 标准 × 家用 / 收银员）：首页「换购」点得到，面板里「记一笔」「不记了」都在屏内、点得到
    func testReachableAtMaxAccessibilitySize() {
        for role in ["family", "cashier"] {
            for mode in ["on", "off"] {
                let app = launch(["-uiFixture", "home-unsynced", "-uiRole", role, "-uiLargeText", mode, "-uiRecords"] + Self.maxAXSize)
                let window = app.windows.firstMatch.frame
                let button = app.buttons["home.redeem"]
                XCTAssertTrue(button.exists, "\(role) \(mode)")
                let scroll = app.scrollViews.firstMatch
                for _ in 0..<12 where !button.isHittable { scroll.edgeDrag(showMoreBelow: true) }
                XCTAssertTrue(button.isHittable, "\(role) \(mode) 首页「换购」点得到")
                XCTAssertGreaterThanOrEqual(button.frame.height, 56)
                XCTAssertGreaterThanOrEqual(button.frame.minX, window.minX + 19)
                XCTAssertLessThanOrEqual(button.frame.maxX, window.maxX - 19)
                button.tap()
                XCTAssertTrue(el(app, "page.redeem").waitForExistence(timeout: 5))
                el(app, "redeem.quick.8").tap()
                for id in ["redeem.submit", "redeem.cancel"] {
                    let b = app.buttons[id]
                    XCTAssertTrue(b.isHittable, "\(role) \(mode) \(id)")
                    XCTAssertLessThanOrEqual(b.frame.maxY, window.maxY, "\(role) \(mode) \(id) 在屏内")
                    XCTAssertGreaterThanOrEqual(b.frame.height, 56)
                }
                submit(app).tap()
                XCTAssertTrue(el(app, "home.recent").waitForExistence(timeout: 5), "\(role) \(mode) 记上了")
                XCTAssertFalse(el(app, "page.redeem").exists)
                app.terminate()
            }
        }
    }

    /// ⑦ 记的账里换购卡和别的卡按时间混排；换购卡上有时间、哪台手机，能点「撤销」；撤过的划线
    func testRecordsMixRedeemsByTime() {
        let app = launch(["-uiFixture", "home", "-uiRecords", "-uiRedeemSeed", "-uiRoute", "records"], page: "page.records")
        XCTAssertTrue(card(app, 4).waitForExistence(timeout: 5), "今天五张：19:32 卖出、19:20 换购、18:55 扔掉、18:30 换购（已撤）、18:10 进货")
        XCTAssertFalse(card(app, 5).exists)
        func isRedeem(_ i: Int) -> Bool { card(app, i).descendants(matching: .any)["records.redeem"].exists }
        XCTAssertEqual((0..<5).map(isRedeem), [false, true, false, true, false])
        XCTAssertTrue(card(app, 0).staticTexts["19:32"].exists && card(app, 1).staticTexts["19:20"].exists
                      && card(app, 2).staticTexts["18:55"].exists && card(app, 3).staticTexts["18:30"].exists
                      && card(app, 4).staticTexts["18:10"].exists, "从新到旧")
        XCTAssertTrue(card(app, 1).staticTexts["柜台手机"].exists, "家用看全店，卡上写哪台手机")
        XCTAssertEqual(card(app, 1).descendants(matching: .any)["records.amount"].label, "8.00 元")
        XCTAssertTrue(card(app, 3).descendants(matching: .any)["records.voided"].exists, "撤过的划线")
        XCTAssertFalse(card(app, 3).buttons["records.undo"].exists)
        card(app, 1).buttons["records.undo"].tap()
        XCTAssertTrue(el(app, "undo.sheet").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "undo.subtitle").label, "19:20 柜台手机记的换购，收了 ¥8.00")
        el(app, "undo.cancel").tap()
        XCTAssertFalse(el(app, "undo.sheet").waitForExistence(timeout: 1))
        XCTAssertTrue(card(app, 1).buttons["records.undo"].exists, "「不撤了」什么都没动")
        card(app, 1).buttons["records.undo"].tap()
        el(app, "undo.all").tap()
        XCTAssertTrue(card(app, 1).descendants(matching: .any)["records.voided"].waitForExistence(timeout: 5))
    }

    /// 待传的账里换购一行写「换购 ¥8.00」
    func testPendingPanelRow() {
        let app = launch(["-uiFixture", "home", "-uiRecords", "-uiRedeemSeed", "last", "-uiRoute", "pending"], page: "page.pending")
        XCTAssertTrue(app.staticTexts["19:40 换购 ¥15.00"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["19:20 换购 ¥8.00"].exists)
    }
}
