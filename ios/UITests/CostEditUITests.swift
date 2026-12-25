import XCTest

/// H11 改进价（§5.2「改进价」、§14 H11，黄总 12/6）：22 平均进价下面「进价记错了？点这里改」写着最近一次进货是哪天、几箱、每箱多少钱；
/// 点开填应该是多少钱 → 确认框 → 改好，回 22 平均进价是新的。和原价一样、没网、0 元、差得很多、别的手机又记了账、服务器说不是最近一次
/// 都有一句大白话。没进过带价的货的写「最近 35 天没进过货，进价改不了」；没进价的商品仍是「补进价」；收银员没有商品页。
@MainActor
final class CostEditUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch(_ extra: [String] = [], largest: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRepriceGoods",
                               "-uiRoute", "products", "-uiProductsQuery", "青岛"] + extra
            + (largest ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
        app.launch()
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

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

    /// 11 搜「青岛」→ 进 22 → 滑到入口
    private func openEntry(_ app: XCUIApplication, hex: String = "000000000202") -> XCUIElement {
        let row = el(app, "products.row.5EED0000-0000-4000-8000-\(hex)")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let edit = row.buttons["products.row.edit"]
        reveal(app, edit)
        edit.tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let entry = el(app, "edit.reprice")
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        reveal(app, entry)
        return entry
    }

    private func fill(_ app: XCUIApplication, _ yuan: String) {
        let cost = app.textFields["costEdit.cost"]
        reveal(app, cost)
        cost.tap()
        if let old = cost.value as? String, !old.isEmpty, old != "要填" {
            cost.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        cost.typeText(yuan)
        app.settleSoftKeyboard()
        el(app, "costEdit.keyboardDone").tap()
    }

    func testRepriceFlowApplied() {
        let app = launch(["-uiRepriceOutcome", "applied"])
        let entry = openEntry(app)
        XCTAssertTrue(entry.label.contains("进价记错了？点这里改"))
        XCTAssertTrue(entry.label.contains("最近一次进货：11月18日，2 箱，每箱 ¥100.80"), entry.label)
        XCTAssertGreaterThanOrEqual(entry.frame.height, 56)
        XCTAssertEqual(el(app, "edit.averageCost").label, "平均进价 4.20 元")
        shot(app, "h11-1-entry")
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        let card = el(app, "costEdit.target")
        XCTAssertTrue(card.label.contains("11月18日 进的货 · 2 箱（共 48 罐）"), card.label)
        XCTAssertTrue(card.label.contains("当时记的每箱 ¥100.80"), card.label)
        XCTAssertEqual(app.textFields["costEdit.cost"].value as? String, "要填", "不预填旧价")
        XCTAssertTrue(el(app, "costEdit.note").label.contains("以前的账不动"))
        let save = el(app, "costEdit.save")
        // 空着、和原来一样：不弹确认框
        save.tap()
        XCTAssertEqual(el(app, "costEdit.error").label, "先填每箱应该是多少钱")
        fill(app, "100.80")
        save.tap()
        XCTAssertEqual(el(app, "costEdit.error").label, "和原来记的一样，价钱没变")
        // 改成 120：确认框写清楚从多少改成多少；「不改了」留在这一页、什么都没交
        fill(app, "120")
        shot(app, "h11-2-form")
        save.tap()
        XCTAssertTrue(app.staticTexts["每箱 ¥100.80 改成 ¥120.00？"].waitForExistence(timeout: 5))
        shot(app, "h11-3-confirm")
        el(app, "costEdit.confirm.cancel").tap()
        XCTAssertFalse(el(app, "costEdit.done").waitForExistence(timeout: 1))
        save.tap()
        XCTAssertTrue(el(app, "costEdit.confirm.ok").waitForExistence(timeout: 5))
        el(app, "costEdit.confirm.ok").tap()
        let done = el(app, "costEdit.done")
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertTrue(done.label.contains("改好了"))
        XCTAssertTrue(done.label.contains("平均进价现在是 ¥5.00"), done.label)
        shot(app, "h11-4-done")
        XCTAssertEqual(save.label, "好了，回去")
        save.tap()
        // 回 22：平均进价是新的，入口上的「最近一次进货」也换成新价（日期还是进货那天）
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let avg = NSPredicate(format: "label == %@", "平均进价 5.00 元")
        expectation(for: avg, evaluatedWith: el(app, "edit.averageCost"))
        waitForExpectations(timeout: 5)
        let again = el(app, "edit.reprice")
        reveal(app, again)
        XCTAssertTrue(again.label.contains("最近一次进货：11月18日，2 箱，每箱 ¥120.00"), again.label)
        shot(app, "h11-5-back")
    }

    func testStaleAsksToLookAgainThenApplies() {
        let app = launch(["-uiRepriceOutcome", "stale"])
        openEntry(app).tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        fill(app, "120")
        let save = el(app, "costEdit.save")
        save.tap()
        el(app, "costEdit.confirm.ok").tap()
        let err = el(app, "costEdit.error")
        XCTAssertTrue(err.waitForExistence(timeout: 10))
        XCTAssertEqual(err.label, "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")
        XCTAssertFalse(el(app, "costEdit.done").exists)
        save.tap()
        el(app, "costEdit.confirm.ok").tap()
        XCTAssertTrue(el(app, "costEdit.done").waitForExistence(timeout: 10))
    }

    /// 交上去了但应答丢了：说「不知道改没改上」，同一个价再点一次是原样重交同一笔（假通道只认同一个 op id），显示改好了、只改了一次
    func testLostReplyResubmitsTheSameOp() {
        let app = launch(["-uiRepriceOutcome", "lost"])
        openEntry(app).tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        fill(app, "120")
        let save = el(app, "costEdit.save")
        save.tap()
        el(app, "costEdit.confirm.ok").tap()
        let err = el(app, "costEdit.error")
        XCTAssertTrue(err.waitForExistence(timeout: 10))
        XCTAssertEqual(err.label, "没连上，不知道改没改上。连上网再点一次")
        XCTAssertFalse(el(app, "costEdit.done").exists)
        save.tap()
        XCTAssertTrue(el(app, "costEdit.confirm.ok").waitForExistence(timeout: 5))
        el(app, "costEdit.confirm.ok").tap()
        let done = el(app, "costEdit.done")
        XCTAssertTrue(done.waitForExistence(timeout: 10), "换了 op 会被假通道拒 not_latest，走不到这里")
        XCTAssertTrue(done.label.contains("平均进价现在是 ¥5.00"), done.label)
    }

    func testRejectedNotLatestSaysWhy() {
        let app = launch(["-uiRepriceOutcome", "notLatest"])
        openEntry(app).tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        fill(app, "120")
        el(app, "costEdit.save").tap()
        el(app, "costEdit.confirm.ok").tap()
        let err = el(app, "costEdit.error")
        XCTAssertTrue(err.waitForExistence(timeout: 10))
        XCTAssertEqual(err.label, "这个商品最近一次进货太早了，手机上看不到，进价改不了")
        XCTAssertFalse(el(app, "costEdit.done").exists)
    }

    /// 最大辅助字号：入口、输入框、底部按钮、确认框的两个按钮都在屏幕里点得到；0 元先问；差得很多多一句提醒；没网络服务（夹具）只提示要联网
    func testLargestTextZeroFarOffAndOffline() {
        let app = launch(largest: true)
        let entry = openEntry(app)
        XCTAssertTrue(entry.isHittable, "最大字号下入口点得到")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(entry.frame))
        shot(app, "h11-6-entry-largest")
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        let save = el(app, "costEdit.save")
        XCTAssertTrue(save.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(save.frame))
        fill(app, "0")
        shot(app, "h11-7-form-largest")
        save.tap()
        // 夹具没有网络服务：先说要联网，不问 0 元
        let err = el(app, "costEdit.error")
        reveal(app, err)
        XCTAssertEqual(err.label, "要联网才能改进价，连上网再点")
        XCTAssertTrue(el(app, "page.costEdit").exists)
    }

    func testZeroAndFarOffConfirm() {
        let app = launch(["-uiRepriceOutcome", "applied"], largest: true)
        openEntry(app).tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 5))
        let save = el(app, "costEdit.save")
        fill(app, "0")
        save.tap()
        XCTAssertTrue(app.alerts["进价是 0 元，确定吗？"].waitForExistence(timeout: 5))
        app.alerts.buttons["再改改"].tap()
        XCTAssertFalse(el(app, "costEdit.confirm.ok").exists)
        // 确认过 0 元、最后没改；改成别的数再改回 0：还要再问一次
        save.tap()
        app.alerts.buttons["确定，是 0 元"].tap()
        XCTAssertTrue(el(app, "costEdit.confirm.cancel").waitForExistence(timeout: 5))
        el(app, "costEdit.confirm.cancel").tap()
        fill(app, "5")
        fill(app, "0")
        save.tap()
        XCTAssertTrue(app.alerts["进价是 0 元，确定吗？"].waitForExistence(timeout: 5), "改过数以后 0 元要重新问")
        app.alerts.buttons["再改改"].tap()
        // 1008 是原来的 10 倍：确认框多一句
        fill(app, "1008")
        save.tap()
        let ok = el(app, "costEdit.confirm.ok")
        XCTAssertTrue(ok.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "和原来差得很多，再看一眼有没有打错")).firstMatch.exists)
        XCTAssertTrue(ok.isHittable, "最大字号下「确定改」点得到")
        XCTAssertTrue(el(app, "costEdit.confirm.cancel").isHittable)
        shot(app, "h11-8-confirm-largest")
        ok.tap()
        XCTAssertTrue(el(app, "costEdit.done").waitForExistence(timeout: 10))
    }

    /// 进价已知但最近 35 天没进过带价的货（演示数据的二锅头）：没有入口，写一句为什么；没进价的农夫山泉仍是「补进价」
    func testNoRecentStockInShowsWhyAndNoCostStillFills() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "on", "-uiRepriceGoods", "-uiRoute", "products"]
        app.launch()
        let row = el(app, "products.row.5EED0000-0000-4000-8000-000000000201")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let edit = row.buttons["products.row.edit"]
        reveal(app, edit)
        edit.tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 5))
        let why = el(app, "edit.repriceBlocked")
        XCTAssertTrue(why.waitForExistence(timeout: 5))
        XCTAssertEqual(why.label, "最近 35 天没进过货，进价改不了")
        XCTAssertFalse(el(app, "edit.reprice").exists)
        shot(app, "h11-9-blocked")
        app.buttons.matching(NSPredicate(format: "label == '返回'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        let water = el(app, "products.row.5EED0000-0000-4000-8000-000000000206")
        reveal(app, water)
        let e2 = water.buttons["products.row.edit"]
        reveal(app, e2)
        e2.tap()
        XCTAssertTrue(el(app, "edit.fillCost").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "edit.reprice").exists)
        XCTAssertFalse(el(app, "edit.repriceBlocked").exists)
    }
}
