import XCTest

/// PR 上每次都跑的「每页打开一次」（docs/ci-slim-plan.md 3.4 节第 2 条，决定 2）。
/// 家用身份，用 `-uiRoute` 把每条路由直接塞进导航栈：页面标识出现、不是「用不了」页、停 1 秒页面还在、App 还活着。
/// 它只证明「每条路由都开得出页面」。`discount` 直接打开时 App 出的是说明页（抹零面板要对着一个购物篮，只能从卖出页弹出，
/// 标识同样是 `page.discount`），所以这一条证明的是说明页；抹零面板本身由卖出那一组测试（S18 / S19 等）证明。页面里的每个入口点一遍、点到的地方都有 `page.*` 标识，仍由
/// `S15UITests.testFamilyTraversalReachesEveryPage` 证明：那一条在全量（合并后、每晚）和改到首页 / 设置 / 首次进入 / 换购 / 导航的 PR 上跑。
@MainActor
final class EveryPageOpensUITests: XCTestCase {
    /// `Route` 的全部取值（`ios/App/Features/Navigation/Route.swift`）。界面测试进程读不到 App 里的类型，所以抄一份；
    /// `scripts/ci/ios-select-tests.sh --self-test` 逐条对照两边，加了路由没加到这里，每个 iOS PR 的「选测」一步就会红。
    static let routes: [String] = [
        "sell", "manualCode", "discount", "stockIn", "reports", "products", "settings", "records", "undoLast", "expiry",
        "count", "pairing", "devices", "held", "deviceName", "scanner", "account", "deleteAccount", "logout", "pending",
    ]

    func testFamilyOpensEveryPage() throws {
        let pages = Set(Self.routes.map { "page.\($0)" })
        XCTAssertEqual(pages.count, Self.routes.count, "清单里有重复的路由")
        // 和遍历对照同一份清单：遍历断言过的页（收银员的禁区 = 家用专有的页，加上收银员也该到的页）这里一页不少
        let walked = S15UITests.cashierForbidden.union(S15UITests.cashierReachable).subtracting(["page.home"])
        XCTAssertTrue(pages.isSuperset(of: walked), "遍历里有、这里没打开的页：\(walked.subtracting(pages).sorted())")

        for route in Self.routes {
            let app = XCUIApplication()
            app.launchArguments = ["-uiFixture", "home", "-uiRole", "family", "-uiLargeText", "off", "-uiRoute", route]
            app.launch()
            let page = app.descendants(matching: .any).matching(identifier: "page.\(route)").firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 10), "\(route)：没出现 page.\(route)")
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "page.denied").firstMatch.exists,
                           "\(route)：家用身份出了「用不了」页")
            // 页面出现时才启动的加载（读库、连服务器）出错会在出现之后才崩：停 1 秒再看页面还在、App 还在前台
            Thread.sleep(forTimeInterval: 1)
            XCTAssertTrue(page.exists, "\(route)：页面出现 1 秒后不见了")
            XCTAssertEqual(app.state, .runningForeground, "\(route)：打开 1 秒后 App 不在前台（崩了？）")
            app.terminate()
        }
    }
}
