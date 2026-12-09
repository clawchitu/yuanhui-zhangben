import Foundation
import XCTest

/// 商店截图（S30）：连本机服务端（演示入口开着、建好了演示小店，数据就是线上审核店同一份种子 server/src/demo/seed.ts），
/// 从登录页「看看演示」进演示小店，逐页截整屏写到 YH_SHOTS_OUT（PNG，设备原始分辨率）。
/// 平时跳过；由 scripts/store-shots.sh 经 TEST_RUNNER_YH_SHOTS_BASE / TEST_RUNNER_YH_SHOTS_OUT 触发。
/// testReviewWalkthrough 用审核号登录，按 docs/appstore/submission.md 里 Review Notes 的步骤从首页点进去走一遍（只手输条码、不用相机、不用第二台手机），
/// 改了那几步的界面或文字，跑它（scripts/store-shots.sh 换 -only-testing）并同步 Review Notes。
@MainActor
final class StoreShotsUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipIf(env["YH_SHOTS_BASE"] == nil, "只在截商店图时跑（scripts/store-shots.sh）")
        continueAfterFailure = false
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func save(_ app: XCUIApplication, _ name: String) throws {
        let dir = URL(fileURLWithPath: env["YH_SHOTS_OUT"]!)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("\(name).png"))
        try app.debugDescription.write(to: dir.appendingPathComponent("\(name).tree.txt"), atomically: true, encoding: .utf8)
    }

    private func open(_ extra: [String], fresh: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiAPIBase", env["YH_SHOTS_BASE"]!] + (fresh ? ["-uiFreshInstall", "-uiResetStoredAPIBase"] : []) + extra
        app.launch()
        return app
    }

    func testStoreShots() throws {
        // 1. 登录页 →「看看演示」→ 首次进入（大字、柜台手机）→ 首页
        var app = open([], fresh: true)
        XCTAssertTrue(el(app, "page.login").waitForExistence(timeout: 30))
        sleep(2)
        try save(app, "00-login")
        el(app, "login.demo").tap()
        XCTAssertTrue(el(app, "onboarding.done").waitForExistence(timeout: 60))
        el(app, "onboarding.done").tap()
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))
        sleep(4)
        try save(app, "01-home")
        app.terminate()

        // 2. 卖出：当扫码枪扫进几样店里有的商品（审核页上的码）
        app = open(["-uiRoute", "sell", "-uiScan", "2100000000036,2100000000036,2100000000111,2100000000128", "-uiScanGap", "0.8"])
        sleep(9)
        try save(app, "02-sell")
        app.terminate()

        // 3. 其余各页：直接塞路由打开
        for (i, route) in ["stockIn", "reports", "records", "products", "expiry", "count", "settings"].enumerated() {
            app = open(["-uiRoute", route])
            sleep(6)
            try save(app, String(format: "%02d-%@", i + 3, route))
            app.terminate()
        }
    }

    // MARK: 审核走查：按 Review Notes 的步骤（手输条码、不用相机、不用第二台手机）走一遍，每步截图
    private func typeCode(_ app: XCUIApplication, _ code: String) {
        XCTAssertTrue(el(app, "manual.keypad").waitForExistence(timeout: 15), "手输页的数字键盘")
        for ch in code {
            app.buttons.matching(NSPredicate(format: "identifier == 'manual.keypad' AND label == %@", String(ch))).firstMatch.tap()
        }
    }

    private func tapIfThere(_ e: XCUIElement, _ t: TimeInterval = 5) { if e.waitForExistence(timeout: t) { e.tap() } }

    private func padKey(_ app: XCUIApplication, _ pad: String, _ digits: String) {
        for ch in digits {
            app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", pad, String(ch))).firstMatch.tap()
        }
    }

    /// 从首页进某个入口：每段都从冷启动的首页开始，按 Review Notes 写的路径点进去（不塞路由）
    private func home(_ extra: [String] = []) -> XCUIApplication {
        let app = open(extra)
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))
        sleep(2)
        return app
    }

    /// 不能自动化的一步：「新商品」要用相机扫条码页（模拟器没有相机）。这里只钉住「手输新码不能登记」，
    /// 和 Review Notes 的写法一致；相机那条路由提审前在真机上对着 yuanhuishop.cn/review-barcodes 扫一次（submission.md 第 8 节）。
    func testReviewWalkthrough() throws {
        // 走查用审核号的账号密码登录（Review Notes 的第 2 种）；「看看演示」那条由 testStoreShots 走
        let user = try XCTUnwrap(env["YH_SHOTS_USER"]), password = try XCTUnwrap(env["YH_SHOTS_PASSWORD"])
        // 第 3 步要「今天」里还有种子的卖出（种子当天两笔在建店前 3 小时、3.5 小时，seed.ts at(0, 3)）：北京时间 03:30 前跑它们落在昨天（留 10 分钟建店的余量）
        var bj = Calendar(identifier: .gregorian); bj.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = bj.dateComponents([.hour, .minute], from: Date())
        try XCTSkipIf((now.hour ?? 0) * 60 + (now.minute ?? 0) < 3 * 60 + 40, "北京时间 03:40 以后再跑（种子当天的卖出还没落到今天）")
        var app = open([], fresh: true)
        XCTAssertTrue(el(app, "page.login").waitForExistence(timeout: 30))
        let u = app.textFields["login.username"]
        u.tap()
        u.typeText(user)
        let p = app.secureTextFields["login.password"]
        p.tap()
        p.typeText(password)
        app.buttons["login.submit"].tap()
        XCTAssertTrue(el(app, "onboarding.done").waitForExistence(timeout: 60))
        el(app, "onboarding.done").tap()
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))

        // 1. 卖出：首页「卖出」→「手输条码」→ 输码 →「就是它，加进去」，两样 →「收好钱了，记账」
        el(app, "home.sell").tap()
        for code in ["2100000000036", "2100000000111"] {
            XCTAssertTrue(app.buttons["手输条码"].firstMatch.waitForExistence(timeout: 10))
            app.buttons["手输条码"].firstMatch.tap()
            typeCode(app, code)
            XCTAssertTrue(el(app, "manual.pick").waitForExistence(timeout: 5))
            XCTAssertEqual(el(app, "manual.pick").label, "就是它，加进去")
            el(app, "manual.pick").tap()
            sleep(1)
        }
        try save(app, "w01-sell")
        XCTAssertEqual(el(app, "sell.total").label, "6.50 元", "水 2 元 + 面 4.5 元")
        el(app, "sell.commit").tap()
        XCTAssertTrue(el(app, "sell.empty").waitForExistence(timeout: 10), "记完回到空的一单")
        app.terminate()

        // 2. 撤销：首页「刚记的」卡片上的「记错了」→ 撤销这一笔
        app = home()
        XCTAssertTrue(el(app, "home.undo").exists, "首页有「记错了」")
        el(app, "home.undo").tap()
        XCTAssertTrue(el(app, "undo.sheet").waitForExistence(timeout: 10))
        try save(app, "w02-undo")
        XCTAssertEqual(el(app, "undo.all").label, "整笔都撤销", "Review Notes 写的按钮（两样商品的单子）")
        el(app, "undo.all").tap()
        sleep(3)
        app.terminate()

        // 3. 看账：首页「看账」→「记了 N 笔」→ 记的账（刚才那笔标为已撤销）
        app = home()
        el(app, "home.reports").tap()
        // 「记的账」链接也叫 reports.records：按 Review Notes 的文字「记了 N 笔」找
        let count = app.buttons.matching(NSPredicate(format: "identifier == 'reports.records' AND label BEGINSWITH '记了'")).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 15), "看账里的「记了 N 笔」")
        try save(app, "w03-reports")
        count.tap()
        XCTAssertTrue(el(app, "records.tab.today").waitForExistence(timeout: 10))
        XCTAssertTrue(el(app, "records.tab.today").isSelected, "开在「今天」")
        // 最新的一张（card.0）就是刚才那笔 ¥6.50，标「已撤销」（种子里撤销的那笔在昨天，不在这一页）
        let card = el(app, "records.card.0")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertEqual(card.descendants(matching: .any)["records.amount"].firstMatch.label, "6.50 元")
        XCTAssertEqual(card.descendants(matching: .any)["records.voided"].firstMatch.label, "已撤销")
        XCTAssertEqual(el(app, "records.card.1").descendants(matching: .any)["records.undo"].firstMatch.label, "撤销", "别的单子上有「撤销」")
        try save(app, "w04-records")
        app.terminate()

        // 4. 进货：首页「进货」→「手输条码」→ 整箱码 → 每箱进价 48 →「确认入库」
        app = home()
        el(app, "home.stockIn").tap()
        XCTAssertTrue(app.buttons["手输条码"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["手输条码"].firstMatch.tap()
        typeCode(app, "2100000090013")
        XCTAssertTrue(el(app, "manual.pick").waitForExistence(timeout: 5))
        el(app, "manual.pick").tap()
        XCTAssertTrue(el(app, "stockIn.commit").waitForExistence(timeout: 10), "整箱码进了进货卡片")
        XCTAssertTrue(app.staticTexts["进了几箱"].exists && app.staticTexts["每箱进价"].exists, "Review Notes 写的两个字段")
        el(app, "stockIn.cost").tap()
        XCTAssertTrue(el(app, "stockIn.keypad").waitForExistence(timeout: 5))
        padKey(app, "stockIn.keypad", "48")
        try save(app, "w05-stock")
        XCTAssertTrue(el(app, "stockIn.commit").isEnabled)
        el(app, "stockIn.commit").tap()
        XCTAssertTrue(el(app, "stockIn.empty").waitForExistence(timeout: 10), "入库后回到「扫一下送来的货」")
        app.terminate()

        // 5. 新商品：手输新码不能登记（要用相机，见上面的说明）
        app = home()
        el(app, "home.sell").tap()
        XCTAssertTrue(app.buttons["手输条码"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["手输条码"].firstMatch.tap()
        typeCode(app, "2000000000015")
        sleep(1)
        XCTAssertFalse(el(app, "manual.pick").isEnabled, "手输只找店里已有的商品")
        app.terminate()

        // 6. 注销入口：首页「更多」→「账号与密码」→「注销账号」（只看到确认页，不提交）
        app = home()
        el(app, "home.more").tap()
        XCTAssertTrue(el(app, "settings.item.account").waitForExistence(timeout: 10))
        el(app, "settings.item.account").tap()
        let del = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '注销账号'")).firstMatch
        XCTAssertTrue(del.waitForExistence(timeout: 10))
        del.tap()
        XCTAssertTrue(el(app, "deleteAccount.confirm").waitForExistence(timeout: 10))
        XCTAssertTrue(el(app, "deleteAccount.password").exists, "要再输一次密码")
        try save(app, "w06-delete")
        app.terminate()
    }
}
