/// 「每页打开一次」（`EveryPageOpensUITests`）要打开的全部路由名。
/// 界面测试进程读不到 App 里的 `Route`，所以名字抄在这里；这个文件同时编进单元测试和界面测试两个目标（`ios/project.yml`）：
/// - 界面测试照这份清单逐个打开；
/// - 单元测试 `RouteNamesTests` 拿它和 `Route.allCases` 对照（编译器生成的全集，不靠读源码；`allCases` 不能手写，见 `RouteNamesTests` 的说明），多一条少一条都红。
///   单元测试每个 iOS PR 都跑，所以 `Route` 加了路由没加到这里，那个 PR 自己就过不了。
enum RouteNames {
    static let all: [String] = [
        "sell", "manualCode", "discount", "stockIn", "reports", "products", "settings", "records", "undoLast", "expiry",
        "count", "pairing", "devices", "held", "deviceName", "scanner", "account", "deleteAccount", "logout", "pending",
    ]

    /// 一份清单和路由全集差在哪：`missing` 全集里有、清单里没有；`extra` 清单里有、全集里没有；`duplicated` 清单里写了不止一次。
    /// 三项都空才算一模一样。单独写成函数，是为了能用假清单证明它真的报得出来（`RouteNamesTests` 里的三条反例）。
    static func difference(list: [String], routes: [String]) -> (missing: [String], extra: [String], duplicated: [String]) {
        var seen = Set<String>(), duplicated = Set<String>()
        for name in list where !seen.insert(name).inserted { duplicated.insert(name) }
        return (Set(routes).subtracting(list).sorted(), Set(list).subtracting(routes).sorted(), duplicated.sorted())
    }
}
