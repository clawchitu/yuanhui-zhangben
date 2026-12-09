import XCTest
@testable import YuanhuiZhangben

/// 「每页打开一次」的路由清单（`ios/TestShared/RouteNames.swift`，界面测试 `EveryPageOpensUITests` 照它逐个打开）
/// 必须和 `Route` 的全部取值一模一样。`Route.allCases` 是编译器生成的全集，`Route.swift` 怎么排版都一样，加了路由这里就红。
/// 限度：只在 `allCases` 由编译器生成时成立（手写的可以漏；选测自检有一道绊线，App 里出现手写的 `allCases` 就红）；
/// 单元测试只在 Debug 配置下跑，用 `#if` 包起来、只在 Release 里才有的路由这里看不到。
final class RouteNamesTests: XCTestCase {
    func testEveryRouteIsInTheOpenEveryPageList() {
        let routes = Route.allCases.map(\.rawValue)
        XCTAssertFalse(routes.isEmpty)
        let diff = RouteNames.difference(list: RouteNames.all, routes: routes)
        XCTAssertEqual(diff.missing, [], "Route 里有、清单里没有：加到 ios/TestShared/RouteNames.swift，「每页打开一次」才会打开它")
        XCTAssertEqual(diff.extra, [], "清单里有 Route 没有的名字")
        XCTAssertEqual(diff.duplicated, [], "清单里有重复的路由")
    }

    // 下面三条用假清单证明上面的对照真的报得出来：少一条、多一条、重复一条
    func testDifferenceReportsARouteMissingFromTheList() {
        let diff = RouteNames.difference(list: ["sell"], routes: ["sell", "brandNew"])
        XCTAssertEqual(diff.missing, ["brandNew"])
        XCTAssertEqual(diff.extra, [])
        XCTAssertEqual(diff.duplicated, [])
    }

    func testDifferenceReportsANameThatIsNotARoute() {
        let diff = RouteNames.difference(list: ["sell", "gone"], routes: ["sell"])
        XCTAssertEqual(diff.missing, [])
        XCTAssertEqual(diff.extra, ["gone"])
        XCTAssertEqual(diff.duplicated, [])
    }

    func testDifferenceReportsADuplicatedName() {
        let diff = RouteNames.difference(list: ["sell", "reports", "sell"], routes: ["sell", "reports"])
        XCTAssertEqual(diff.missing, [])
        XCTAssertEqual(diff.extra, [])
        XCTAssertEqual(diff.duplicated, ["sell"])
    }
}
