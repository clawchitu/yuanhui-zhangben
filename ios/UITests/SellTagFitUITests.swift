import XCTest

/// 真机 11/26：卖出页刚扫那件的加减按钮被下面的结算条（一共 N 件 / 抹零 / 收好钱了）遮住一半。
/// H03（黄总 11/28）去掉了大价签，改成整单清单：最新扫的那一行在最上面（黄底）。
/// 验收：不管名字多长、开不开大字模式、是不是最大辅助字号，不滚动时最上面那一行（名称、单价、加减、删）都整个露在
/// 清单区里（结算条上面），点「+」真的加一件。iPhone 17 上跑；改卖出页布局时也要在 iPhone SE（第 3 代）上跑一遍
/// （t-20：CI 只跑 iPhone 17，SE 上大字模式长名的加减按钮被结算条盖住没被拦住；屏幕放不下时名称收到两行、一行）。
/// 码由 Debug 的 FakeScanner 喂进扫码层（和真扫码同一条路）
@MainActor
final class SellTagFitUITests: XCTestCase {
    static let wrap = "6900000000024", long = "6900000000017", beer = "6901035600016", noodle = "6902514300011"
    static let maxAX = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(largeText: Bool, ax: Bool, scan: [String], role: String = "family", extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiFixture", "home", "-uiRole", role, "-uiLargeText", largeText ? "on" : "off", "-uiRoute", "sell",
                               "-uiWrapName", "-uiLongName", "-uiScan", scan.joined(separator: ",")] + (ax ? Self.maxAX : []) + extra
        app.launch()
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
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

    private func isSmall(_ app: XCUIApplication) -> Bool { app.windows.firstMatch.frame.height < 700 }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "\(isSmall(app) ? "se" : "big")-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    /// 清单最上面那一行（按屏幕位置）
    private func topRow(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "sell.line").allElementsBoundByIndex
            .min { $0.frame.minY < $1.frame.minY } ?? el(app, "sell.line")
    }

    /// 等布局稳定（取景框第 2 行起收小带 0.2 秒动画）
    private func waitStable(_ app: XCUIApplication, _ e: XCUIElement) {
        var last = CGRect.null
        wait("位置稳定") {
            let f = e.frame
            defer { last = f }
            return f == last
        }
    }

    private func check(_ ctx: String, largeText: Bool, ax: Bool, scan: [String], items: Int, role: String = "family",
                       extra: [String] = []) {
        let app = launch(largeText: largeText, ax: ax, scan: scan, role: role, extra: extra)
        wait("\(ctx)：一共 \(items) 件（现在「\(el(app, "sell.itemCount").label)」）") {
            el(app, "sell.itemCount").label == "一共 \(items) 件"
        }
        let stepper = el(app, "sell.qty.focus"), basket = el(app, "sell.basket"), checkout = el(app, "sell.checkout")
        XCTAssertTrue(stepper.waitForExistence(timeout: 5), ctx)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        waitStable(app, checkout)
        shot(app, ctx)
        let s = stepper.frame, b = basket.frame, c = checkout.frame
        // 最上面那一行整行（名称、单价、加减、删）不滚动就露在结算条上面
        let row = topRow(app), r = row.frame
        XCTAssertGreaterThanOrEqual(r.minY, b.minY - 0.5, "\(ctx)：最上面那一行上沿在清单区里 \(r) / \(b)")
        XCTAssertLessThanOrEqual(r.maxY, c.minY + 0.5, "\(ctx)：最上面那一行整行在结算条上面 \(r) / 结算条 \(c)")
        XCTAssertTrue(row.buttons.matching(NSPredicate(format: "label BEGINSWITH '删掉 '")).firstMatch.isHittable, "\(ctx)：「删」能点")
        XCTAssertGreaterThanOrEqual(s.minY, r.minY - 0.5, "\(ctx)：加减按钮是最上面那一行的 \(s) / \(r)")
        // 清单 ≥ 2 行、不是辅助字号（iPhone 17 标准 / 大字模式）：前两行都整行在结算条上面，看得到这一单（H03 第二轮）。
        // iPhone SE 上大字模式放不下两行（t-20：最上面那一行名称已收到一行），只要求最上面那一行
        if Set(scan).count >= 2, !ax, !(isSmall(app) && largeText) {
            let rows = app.descendants(matching: .any).matching(identifier: "sell.line").allElementsBoundByIndex
                .sorted { $0.frame.minY < $1.frame.minY }
            XCTAssertGreaterThanOrEqual(rows.count, 2, ctx)
            if rows.count >= 2 {
                XCTAssertLessThanOrEqual(rows[1].frame.maxY, c.minY + 0.5, "\(ctx)：第二行整行在结算条上面 \(rows[1].frame) / \(c)")
                XCTAssertGreaterThanOrEqual(rows[1].frame.minY, b.minY - 0.5, ctx)
            }
        }
        XCTAssertGreaterThanOrEqual(s.minY, b.minY - 0.5, "\(ctx)：加减按钮上沿在购物篮区里 \(s) / \(b)")
        XCTAssertLessThanOrEqual(s.maxY, b.maxY + 0.5, "\(ctx)：加减按钮整个露在购物篮区里（不被结算条盖住）\(s) / 篮 \(b)")
        XCTAssertLessThanOrEqual(s.maxY, c.minY + 0.5, "\(ctx)：加减按钮在结算条上面 \(s) / 结算条 \(c)")
        XCTAssertGreaterThanOrEqual(s.height, 56 - 0.5, "\(ctx)：步进器不缩小 \(s)")
        // 相机区让高度也有底线：取景框最矮 72pt，手电筒、手输条码照样能点（§14 S16-13）
        let finder = el(app, "scanner.viewfinder").frame
        XCTAssertGreaterThanOrEqual(finder.height, 72 - 0.5, "\(ctx)：取景框最矮 72pt \(finder)")
        XCTAssertGreaterThanOrEqual(finder.minY, c.maxY - 0.5, "\(ctx)：取景框在结算条下面 \(finder) / \(c)")
        XCTAssertTrue(app.buttons["sell.torch"].isHittable && app.buttons["scanner.manual"].isHittable, "\(ctx)：相机按钮能点")
        // 名称所在的那一层整个在结算条上面（长名换行；屏幕矮放不下时收到两行、一行，尾巴省略，t-20）
        let name = row.staticTexts.allElementsBoundByIndex.first { $0.label.count > 1 } ?? row.staticTexts.firstMatch   // 前面可能有小图上的首字
        XCTAssertTrue(name.exists, ctx)
        XCTAssertGreaterThanOrEqual(name.frame.minY, b.minY - 0.5, "\(ctx)：名称在篮子区里")
        XCTAssertLessThanOrEqual(name.frame.maxY, c.minY + 0.5, "\(ctx)：名称整个在结算条上面")
        // 真点「+」（右端那个圆钮的中心）：数量加一
        let before = stepper.value as? String
        stepper.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: s.width - 28, dy: s.height / 2)).tap()
        wait("\(ctx)：点「+」后一共 \(items + 1) 件（现在「\(el(app, "sell.itemCount").label)」，步进器 \(before ?? "")）") {
            el(app, "sell.itemCount").label == "一共 \(items + 1) 件"
        }
        app.terminate()
    }

    /// 只有一样：长名两种 × 大字模式 / 标准 / 最大辅助字号
    func testFocusStepperFullyVisibleOneLine() {
        for (code, n) in [(Self.wrap, "water"), (Self.long, "maotai")] {
            check("\(n)-large", largeText: true, ax: false, scan: [code], items: 1)
            check("\(n)-standard", largeText: false, ax: false, scan: [code], items: 1)
            check("\(n)-axmax", largeText: true, ax: true, scan: [code], items: 1)
        }
    }

    /// 篮子里已经有别的（下面还有行；第 2 行起取景框收小）：最新扫的长名在最上面，整行照样露出来
    /// S23b-2：注销申请中卖出页的提示只在空篮时浮在虚线框上；篮里有货时价签和加减按钮照样整个露在结算条上面
    /// （Opus #62 建议 1：提示条放进布局时，iPhone SE 最大字号下加减按钮被挤到结算条后面）
    func testFocusStepperFullyVisibleWhileDeletePending() {
        let until = ["-uiDeletePending", "2099-01-01T00:00:00.000Z"]
        check("deleting-water-axmax", largeText: true, ax: true, scan: [Self.wrap], items: 1, extra: until)
        check("deleting-maotai-3lines-axmax", largeText: true, ax: true, scan: [Self.beer, Self.noodle, Self.long], items: 3, extra: until)
    }

    func testFocusStepperFullyVisibleWithOtherLines() {
        check("water-2lines-large", largeText: true, ax: false, scan: [Self.beer, Self.wrap], items: 2)
        check("water-3lines-standard", largeText: false, ax: false, scan: [Self.beer, Self.noodle, Self.wrap], items: 3)
        check("water-3lines-large", largeText: true, ax: false, scan: [Self.beer, Self.noodle, Self.wrap], items: 3)
        check("maotai-3lines-axmax", largeText: true, ax: true, scan: [Self.beer, Self.noodle, Self.long], items: 3)
    }

    /// 收银员、大字模式、普通长度的名字：最上面那一行黄底整行可见，名称不截断（原来是价签缩略图的回归，H03 没有大价签了）
    func testCashierTopRowFullyVisible() {
        check("cashier-noodle-large", largeText: true, ax: false, scan: [Self.noodle], items: 1, role: "cashier")
    }
}
