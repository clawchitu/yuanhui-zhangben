import Foundation
import XCTest

/// 商店截图（S30）：连本机服务端（演示入口开着、建好了演示小店，数据就是线上审核店同一份种子 server/src/demo/seed.ts），
/// 从登录页「看看演示」进演示小店，逐页截整屏写到 YH_SHOTS_OUT（PNG，设备原始分辨率）。
/// 平时跳过；由 scripts/store-shots.sh 经 TEST_RUNNER_YH_SHOTS_BASE / TEST_RUNNER_YH_SHOTS_OUT 触发。
/// testReviewWalkthrough 按 docs/appstore/submission.md 里 Review Notes 的步骤走一遍（只手输条码、不用相机、不用第二台手机），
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

    func testReviewWalkthrough() throws {
        var app = open([], fresh: true)
        XCTAssertTrue(el(app, "page.login").waitForExistence(timeout: 30))
        el(app, "login.demo").tap()
        XCTAssertTrue(el(app, "onboarding.done").waitForExistence(timeout: 60))
        el(app, "onboarding.done").tap()
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))
        // 卖出：手输两个码，记账
        el(app, "home.sell").tap()
        sleep(2)
        try save(app, "w01-sell")
        tapIfThere(app.buttons["手输条码"].firstMatch)
        typeCode(app, "2100000000036")
        sleep(2)
        try save(app, "w02-manual-typed")
        tapIfThere(el(app, "manual.pick"))
        sleep(2)
        try save(app, "w03-sell-1")
        tapIfThere(app.buttons["手输条码"].firstMatch)
        typeCode(app, "2100000000111")
        sleep(1)
        tapIfThere(el(app, "manual.pick"))
        sleep(2)
        try save(app, "w04-sell-2")
        XCTAssertEqual(el(app, "sell.total").label, "6.50 元", "水 2 元 + 面 4.5 元")
        el(app, "sell.commit").tap()
        XCTAssertTrue(el(app, "sell.empty").waitForExistence(timeout: 10), "记完回到空的一单")
        sleep(1)
        try save(app, "w05-after-commit")
        // 进货：整箱码
        app.terminate()
        app = open(["-uiRoute", "stockIn"])
        sleep(3)
        tapIfThere(app.buttons["手输条码"].firstMatch)
        typeCode(app, "2100000090013")
        sleep(1)
        try save(app, "w06-stock-typed")
        tapIfThere(el(app, "manual.pick"))
        XCTAssertTrue(el(app, "stockIn.commit").waitForExistence(timeout: 10), "整箱码进了进货卡片（进了几箱、每箱进价、确认入库）")
        sleep(2)
        try save(app, "w07-stock-card")
        // 新商品：演示目录里的码
        app.terminate()
        app = open(["-uiRoute", "sell"])
        sleep(3)
        tapIfThere(app.buttons["手输条码"].firstMatch)
        typeCode(app, "2000000000015")
        sleep(2)
        XCTAssertFalse(el(app, "manual.pick").isEnabled, "手输只找店里已有的商品：新码要用相机扫（Review Notes 这样写的）")
        try save(app, "w08-new-typed")
        // 看账、记的账、账号与密码
        app.terminate()
        for r in ["reports", "records", "account"] {
            app = open(["-uiRoute", r])
            sleep(5)
            try save(app, "w10-\(r)")
            app.terminate()
        }
    }
}
