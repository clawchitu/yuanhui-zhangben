import Foundation
import XCTest

/// H11 改进价联调（REVIEW.md 12.3 第 8 条、12.6；口径 plan-v2 §5.2「改进价」）：手机对本机服务端（SCRAM 临时 PG），平时跳过。
/// 由 `scripts/reprice-live.sh` 跑，脚本给每条用例新建一家「E2E-」临时店，跑完用 psql 再核对一遍这家店的商品和流水、最后删库：
///   TEST_RUNNER_YH_LIVE_BASE / _USER / _PASSWORD   本机服务器、这条用例的店的家用号和密码（密码只从环境变量来）
/// 数据由测试进程自己以「另一台家用手机」的身份走接口铺好（建商品、进货、卖出；进货记在上海的昨天凌晨，UTC 还是前天，
/// 顺带看手机上写的「哪天进的货」是按上海算的）；手机上只做改价这一步：22「进价记错了？点这里改」→ 填新价 → 确定改。
/// 服务器上的事实由测试进程走接口核对一遍，脚本再用 psql 读一遍。
@MainActor
final class CostEditLiveUITests: XCTestCase {
    nonisolated static let checkerLabel = "改进价联调 另一台"
    /// 0.1.0 认识的流水类型（§3.3）：改进价不许下发这以外的
    nonisolated static let oldTypes: Set<String> = ["sale", "stock_in", "opening", "count", "cost_adjust", "cost_fix", "expire_loss", "supplier_return"]
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipIf(env["YH_LIVE_BASE"] == nil, "只在手工联调时跑（scripts/reprice-live.sh）")
        continueAfterFailure = false
    }

    // MARK: - 小工具

    private func launch(_ extra: [String] = [], fresh: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiAPIBase", env["YH_LIVE_BASE"]!, "-uiLargeText", "on"]
            + (fresh ? ["-uiFreshInstall", "-uiResetStoredAPIBase"] : []) + extra
        app.launch()
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func wait(_ what: @autoclosure () -> String, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line,
                      _ ok: () throws -> Bool) rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try ok() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTFail("等不到：\(what())", file: file, line: line)
    }

    private func syncText(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any).matching(identifier: "syncStatus").allElementsBoundByIndex.map(\.label).joined(separator: " ")
    }

    private func log(_ s: String) { print("REPRICE-LIVE \(s)") }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func reveal(_ app: XCUIApplication, _ e: XCUIElement) {
        let win = app.windows.firstMatch.frame
        for _ in 0..<10 where !(e.exists && e.isHittable && win.contains(e.frame)) { app.swipeUp(velocity: .slow) }
    }

    /// 全新安装、账号密码登录（家用），到首页已同步
    private func freshLogin() {
        let app = launch(fresh: true)
        XCTAssertTrue(el(app, "page.login").waitForExistence(timeout: 20))
        let u = app.textFields["login.username"]; u.tap(); u.typeText(env["YH_LIVE_USER"]!)
        let p = app.secureTextFields["login.password"]; p.tap(); p.typeText(env["YH_LIVE_PASSWORD"]!)
        app.buttons["login.submit"].tap()
        wait("首页或 16", timeout: 90) { el(app, "page.home").exists || el(app, "page.onboarding").exists }
        if el(app, "page.onboarding").exists { app.buttons["onboarding.done"].tap() }
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))
        wait("已同步（现在「\(syncText(app))」）", timeout: 90) { syncText(app).contains("已同步") }
        app.terminate()
    }

    /// 重开 App 直接到 11（搜好这个商品）→ 点「改」进 22 → 滑到「进价记错了？点这里改」
    private func openEntry(_ g: Goods) -> (XCUIApplication, XCUIElement) {
        let app = launch(["-uiRoute", "products", "-uiProductsQuery", g.name])
        let row = el(app, "products.row.\(g.id.uppercased())")
        XCTAssertTrue(row.waitForExistence(timeout: 30), "11 上有这个商品")
        let edit = row.buttons["products.row.edit"]
        reveal(app, edit)
        edit.tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 10))
        let entry = el(app, "edit.reprice")
        XCTAssertTrue(entry.waitForExistence(timeout: 10), "22 上有改进价的入口")
        reveal(app, entry)
        return (app, entry)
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

    /// 「改成这个价」→ 确认框「确定改」
    private func saveAndConfirm(_ app: XCUIApplication, title: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        el(app, "costEdit.save").tap()
        let ok = el(app, "costEdit.confirm.ok")
        XCTAssertTrue(ok.waitForExistence(timeout: 10), el(app, "costEdit.error").exists ? el(app, "costEdit.error").label : "没弹确认框", file: file, line: line)
        if let title { XCTAssertTrue(app.staticTexts[title].exists, "确认框写着「\(title)」", file: file, line: line) }
        ok.tap()
    }

    private func waitDone(_ app: XCUIApplication, average: String, file: StaticString = #filePath, line: UInt = #line) {
        let done = el(app, "costEdit.done")
        if !done.waitForExistence(timeout: 30) {
            XCTFail("没改成：\(el(app, "costEdit.error").exists ? el(app, "costEdit.error").label : "没有提示")", file: file, line: line)
            return
        }
        XCTAssertTrue(done.label.contains("改好了"), done.label, file: file, line: line)
        XCTAssertTrue(done.label.contains("平均进价现在是 ¥\(average)"), done.label, file: file, line: line)
    }

    private func waitLabel(_ e: XCUIElement, _ label: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !(e.exists && e.label == label) { RunLoop.current.run(until: Date().addingTimeInterval(0.3)) }
        XCTAssertEqual(e.exists ? e.label : "（没有这个元素）", label, file: file, line: line)
    }

    // MARK: - 服务器（测试进程自己当另一台家用手机）

    struct Goods { let id: String, name: String, barcode: String, base: String, priceFen: Int }

    struct Server {
        let base: String, token: String, epoch: String
        static func login(_ env: [String: String], label: String = checkerLabel) throws -> Server {
            let r = try call(env["YH_LIVE_BASE"]!, "POST", "/v1/auth/login", ["username": env["YH_LIVE_USER"]!, "password": env["YH_LIVE_PASSWORD"]!,
                                                                             "device_id": UUID().uuidString.lowercased(), "label": label]).json
            return Server(base: env["YH_LIVE_BASE"]!, token: try XCTUnwrap(r["token"] as? String, "另一台手机登录不上：\(r)"), epoch: r["epoch"] as! String)
        }
        static func call(_ base: String, _ method: String, _ path: String, _ body: [String: Any]? = nil, token: String? = nil) throws -> (status: Int, json: [String: Any]) {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = method
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var out: (Data?, URLResponse?, Error?)
            URLSession.shared.dataTask(with: req) { d, r, e in out = (d, r, e); sem.signal() }.resume()
            sem.wait()
            if let e = out.2 { throw e }
            let status = (out.1 as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: out.0 ?? Data())) as? [String: Any] ?? [:]
            return (status, json)
        }
        typealias Cursors = [String: Any]
        static var start: Cursors { ["catalog": 0, "ledger": 0] }
        /// 从 `from` 拉到底：这期间的流水、商品（按 id 留最新的一份）和新游标
        func pull(from: Cursors = start) throws -> (entries: [[String: Any]], products: [String: [String: Any]], cursors: Cursors) {
            var cur = from
            var e: [[String: Any]] = [], ps: [String: [String: Any]] = [:]
            for _ in 0..<50 {
                let r = try Self.call(base, "POST", "/v1/sync", ["epoch": epoch, "cursors": cur, "app_build": 1, "pull": true, "ops": []], token: token).json
                let c = try XCTUnwrap(r["changes"] as? [String: Any], "\(r)")
                e += c["entries"] as! [[String: Any]]
                for p in c["products"] as! [[String: Any]] { ps[p["id"] as! String] = p }
                cur = r["cursors"] as! [String: Any]
                let more = r["has_more"] as! [String: Bool]
                if !more["catalog"]! && !more["ledger"]! { break }
            }
            return (e, ps, cur)
        }
        /// 推几个 op，都要 applied
        func push(_ ops: [[String: Any]], file: StaticString = #filePath, line: UInt = #line) throws {
            let r = try Self.call(base, "POST", "/v1/sync", ["epoch": epoch, "cursors": Self.start, "app_build": 1, "pull": false, "ops": ops], token: token)
            let results = r.json["results"] as? [[String: Any]] ?? []
            XCTAssertEqual(results.map { $0["status"] as? String }, ops.map { _ in "applied" }, "\(r)", file: file, line: line)
        }
        static func op(_ type: String, at: Date = Date(), _ payload: [String: Any]) -> [String: Any] {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return ["id": UUID().uuidString.lowercased(), "type": type, "occurred_at": f.string(from: at), "payload": payload]
        }
        func newGoods(_ name: String, barcode: String, base: String, priceFen: Int) throws -> Goods {
            let g = Goods(id: UUID().uuidString.lowercased(), name: name, barcode: barcode, base: base, priceFen: priceFen)
            try push([Self.op("product_upsert", ["product_id": g.id, "barcode": barcode, "name": name, "price_fen": priceFen, "quick": false, "base_unit": base])])
            return g
        }
        /// 进货：`packs` 件 × 每件 `unitCostFen`；`barcode` / `packQty` 不给就是单件码
        @discardableResult func stockIn(_ g: Goods, packs: Int, unitCostFen: Int, barcode: String? = nil, packQty: Int = 1, at: Date = Date()) throws -> String {
            let id = UUID().uuidString.lowercased()
            try push([Self.op("stock_in", at: at, ["entry_id": id, "product_id": g.id, "barcode": barcode ?? g.barcode, "pack_qty": packQty,
                                                   "pack_count": packs, "unit_cost_fen": unitCostFen])])
            return id
        }
        func sell(_ g: Goods, _ n: Int, at: Date = Date()) throws {
            try push([Self.op("sale_batch", at: at, ["batch_id": UUID().uuidString.lowercased(), "paid_total_fen": n * g.priceFen, "lines": [
                ["entry_id": UUID().uuidString.lowercased(), "product_id": g.id, "barcode": g.barcode, "name": g.name, "unit_name": g.base,
                 "pack_qty": 1, "pack_count": n, "unit_price_fen": g.priceFen] as [String: Any]]])])
        }
    }

    private func num(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? Int.min }
    private func isNull(_ v: Any?) -> Bool { v == nil || v is NSNull }
    /// 这个商品的流水，按 seq 排
    private func rows(_ es: [[String: Any]], _ g: Goods) -> [[String: Any]] {
        es.filter { $0["product_id"] as? String == g.id }.sorted { num($0["seq"]) < num($1["seq"]) }
    }
    /// 「stock_in +10 金额 85000 货值 +85000」这样一行一句（记录里用）
    private func describe(_ e: [String: Any]) -> String {
        var s = "\(e["type"] as? String ?? "?")\(isNull(e["reverses_entry_id"]) ? "" : "(冲销)") 数量 \(num(e["qty_delta"])) 金额 \(num(e["amount_fen"])) 货值变动 \(num(e["value_delta_fen"])) cogs \(num(e["cogs_fen"]))"
        if !isNull(e["voided_at"]) { s += " 已撤" }
        return s
    }
    private func stock(_ s: Server, _ g: Goods) throws -> (qty: Int, value: Int, last: Int, ver: Int) {
        let p = try XCTUnwrap(try s.pull().products[g.id]?["private"] as? [String: Any], "拉不到商品的进价信息")
        return (num(p["stock_qty"]), num(p["stock_value_fen"]), num(p["last_cost_fen"]), num(p["stock_ver"]))
    }

    /// 上海的昨天 02:30（UTC 是前天 18:30）和它在手机上应该写成的「12月6日」
    private func yesterdayEarly() -> (at: Date, day: String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let y = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: Date()))!
        let c = cal.dateComponents([.month, .day], from: y)
        return (y.addingTimeInterval(2.5 * 3600), "\(c.month!)月\(c.day!)日")
    }

    /// 新品「进 10 个 × ¥58（每件 1 个）、卖 6 个」：进货在上海的昨天凌晨，卖出在那之后一小时
    private func seedTenSoldSix(_ server: Server, name: String, barcode: String) throws -> (goods: Goods, stockIn: String, day: String) {
        let y = yesterdayEarly()
        let g = try server.newGoods(name, barcode: barcode, base: "个", priceFen: 10000)
        let id = try server.stockIn(g, packs: 10, unitCostFen: 5800, at: y.at)
        try server.sell(g, 6, at: y.at.addingTimeInterval(3600))
        let s = try stock(server, g)
        XCTAssertEqual([s.qty, s.value], [4, 23200], "铺好：4 个、货值 232.00")
        return (g, id, y.day)
    }

    // MARK: - 用例

    /// A. 新品进 10 个 × ¥58，卖 6 个，手机上改成 ¥85 →「改好了，平均进价现在是 ¥85.00」；回 22 平均进价 85.00、入口小字换成新价、
    /// 日期还是进货那天；服务器：4 个、货值 34000，多四行（新行 +85000、冲销行 −58000、cost_adjust −16200、cost_fix cogs 16200）；
    /// 记的账今天那张进货卡写着「改进价 · ¥58.00 → ¥85.00 · X月X日 进的货」，昨天原来那张是已撤销
    func testA_newGoodsRepriceTo85() throws {
        let server = try Server.login(env)
        let (g, target, day) = try seedTenSoldSix(server, name: "E2E 改价花生油", barcode: "6970000110011")
        freshLogin()
        let (app, entry) = openEntry(g)
        XCTAssertEqual(el(app, "edit.averageCost").label, "平均进价 58.00 元")
        XCTAssertTrue(entry.label.contains("进价记错了？点这里改"), entry.label)
        XCTAssertTrue(entry.label.contains("最近一次进货：\(day)，10 个，每个 ¥58.00"), entry.label)
        shot(app, "A-1-entry")
        let before = entry.label
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 10))
        let card = el(app, "costEdit.target")
        XCTAssertTrue(card.label.contains("\(day) 进的货 · 10 个"), card.label)
        XCTAssertTrue(card.label.contains("当时记的每个 ¥58.00"), card.label)
        fill(app, "85")
        saveAndConfirm(app, title: "每个 ¥58.00 改成 ¥85.00？")
        waitDone(app, average: "85.00")
        shot(app, "A-2-done")
        let doneText = el(app, "costEdit.done").label
        el(app, "costEdit.save").tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 10))
        waitLabel(el(app, "edit.averageCost"), "平均进价 85.00 元")
        let again = el(app, "edit.reprice")
        reveal(app, again)
        XCTAssertTrue(again.label.contains("最近一次进货：\(day)，10 个，每个 ¥85.00"), again.label)
        shot(app, "A-3-back")
        log("A 手机：入口「\(before)」→「\(doneText)」→ 回 22「\(el(app, "edit.averageCost").label)」、入口「\(again.label)」")
        app.terminate()

        // 服务器（接口，另一台家用手机看）
        let s = try stock(server, g)
        XCTAssertEqual([s.qty, s.value, s.last], [4, 34000, 8500], "4 个、货值 340.00、最近进价 85.00")
        let es = rows(try server.pull().entries, g)
        XCTAssertEqual(es.count, 6, "进货、卖出 + 改价的四行：\(es.map(describe))")
        let orig = es[0], added = Array(es.suffix(4))
        XCTAssertEqual(orig["id"] as? String, target)
        XCTAssertFalse(isNull(orig["voided_at"]), "原来那次进货是撤销状态")
        XCTAssertEqual(added.map { $0["type"] as? String }, ["stock_in", "stock_in", "cost_adjust", "cost_fix"])
        XCTAssertEqual([num(added[0]["qty_delta"]), num(added[0]["amount_fen"]), num(added[0]["value_delta_fen"]), num(added[0]["unit_cost_fen"])], [10, 85000, 85000, 8500])
        let flag = try XCTUnwrap((added[0]["flags"] as? [String: Any])?["reprice"] as? [String: Any], "新行带 flags.reprice")
        XCTAssertEqual([flag["of"] as? String, flag["origin"] as? String], [target, target])
        XCTAssertEqual(num(flag["old_unit_cost_fen"]), 5800)
        XCTAssertEqual(added[1]["reverses_entry_id"] as? String, target)
        XCTAssertEqual([num(added[1]["qty_delta"]), num(added[1]["amount_fen"]), num(added[1]["value_delta_fen"])], [-10, -58000, -58000])
        XCTAssertEqual(num(added[2]["value_delta_fen"]), -16200, "cost_adjust")
        XCTAssertEqual([num(added[3]["cogs_fen"]), num(added[3]["amount_fen"]), num(added[3]["value_delta_fen"])], [16200, 0, 0], "cost_fix")
        XCTAssertEqual(Set(added.map { num($0["seq"]) }).count, 4)
        XCTAssertEqual(num(added[3]["seq"]) - num(added[0]["seq"]), 3, "四行 seq 相邻")
        log("A 服务器（接口）：\(s.qty) 个、货值 \(s.value)、last_cost \(s.last)；流水 \(es.map(describe).joined(separator: "；"))")

        // 记的账：今天有一张带「改进价」的进货卡；昨天原来那张是已撤销
        let rec = launch(["-uiRoute", "records"])
        XCTAssertTrue(el(rec, "page.records").waitForExistence(timeout: 20))
        let note = el(rec, "record.reprice")
        XCTAssertTrue(note.waitForExistence(timeout: 20), "今天有改进价的进货卡")
        let noteText = note.label
        XCTAssertEqual(noteText, "改进价 · ¥58.00 → ¥85.00 · \(day) 进的货")
        XCTAssertEqual(rec.descendants(matching: .any).matching(identifier: "record.reprice").count, 1)
        let todayCards = (0..<8).map { el(rec, "records.card.\($0)") }.filter(\.exists)
        let repriceCard = try XCTUnwrap(todayCards.first { $0.descendants(matching: .any)["record.reprice"].exists })
        XCTAssertTrue(repriceCard.staticTexts["进货"].exists, "是一张进货卡")
        XCTAssertEqual(repriceCard.descendants(matching: .any)["records.amount"].firstMatch.label, "850.00 元")
        XCTAssertFalse(repriceCard.descendants(matching: .any)["records.voided"].exists)
        shot(rec, "A-4-records-today")
        let todayKinds = todayCards.map { c in ["进货", "卖出", "调整", "补记进价", "期初"].first { c.staticTexts[$0].exists } ?? "?" }
        el(rec, "records.tab.yesterday").tap()
        let old = rec.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'records.card.'"))
            .containing(NSPredicate(format: "identifier == 'records.voided'")).firstMatch
        XCTAssertTrue(old.waitForExistence(timeout: 10), "昨天原来那张进货卡是已撤销")
        XCTAssertTrue(old.staticTexts["进货"].exists)
        XCTAssertEqual(old.descendants(matching: .any)["records.amount"].firstMatch.label, "580.00 元")
        XCTAssertFalse(old.buttons["records.undo"].exists)
        XCTAssertFalse(el(rec, "record.reprice").exists, "昨天那张不写改进价")
        shot(rec, "A-5-records-yesterday")
        log("A 记的账：今天 \(todayKinds)，改价卡「\(noteText)」金额 850.00 元；昨天原来那张进货 580.00 元「已撤销」")
    }

    /// B. 整箱进货：进 5 箱 × ¥48（1 箱 24 罐），入口写「5 箱，每箱 ¥48.00」，改成 ¥52.80 → 平均进价 ¥2.20；服务器 120 罐、货值 26400
    func testB_wholeCaseRepriceTo5280() throws {
        let server = try Server.login(env)
        let y = yesterdayEarly()
        let g = try server.newGoods("E2E 改价雪花啤酒", barcode: "6970000110021", base: "罐", priceFen: 400)
        let pack = "6970000110022"
        try server.push([Server.op("barcode_link", ["barcode": pack, "product_id": g.id, "pack_qty": 24, "unit_name": "箱", "pack_price_fen": 8800])])
        let target = try server.stockIn(g, packs: 5, unitCostFen: 4800, barcode: pack, packQty: 24, at: y.at)
        freshLogin()
        let (app, entry) = openEntry(g)
        XCTAssertEqual(el(app, "edit.averageCost").label, "平均进价 2.00 元")
        XCTAssertTrue(entry.label.contains("最近一次进货：\(y.day)，5 箱，每箱 ¥48.00"), entry.label)
        shot(app, "B-1-entry")
        let before = entry.label
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 10))
        let card = el(app, "costEdit.target")
        XCTAssertTrue(card.label.contains("\(y.day) 进的货 · 5 箱（共 120 罐）"), card.label)
        XCTAssertTrue(card.label.contains("当时记的每箱 ¥48.00"), card.label)
        let cardText = card.label
        fill(app, "52.8")
        saveAndConfirm(app, title: "每箱 ¥48.00 改成 ¥52.80？")
        waitDone(app, average: "2.20")
        shot(app, "B-2-done")
        el(app, "costEdit.save").tap()
        XCTAssertTrue(el(app, "page.productEdit").waitForExistence(timeout: 10))
        waitLabel(el(app, "edit.averageCost"), "平均进价 2.20 元")
        let again = el(app, "edit.reprice")
        reveal(app, again)
        XCTAssertTrue(again.label.contains("最近一次进货：\(y.day)，5 箱，每箱 ¥52.80"), again.label)
        log("B 手机：入口「\(before)」，卡片「\(cardText)」→ 改好了，回 22「\(el(app, "edit.averageCost").label)」、入口「\(again.label)」")

        let s = try stock(server, g)
        XCTAssertEqual([s.qty, s.value], [120, 26400], "120 罐、货值 264.00")
        let es = rows(try server.pull().entries, g)
        XCTAssertEqual(es.count, 3, "没卖过：只有新行和冲销行，没有 cost_adjust / cost_fix：\(es.map(describe))")
        XCTAssertEqual(es[0]["id"] as? String, target)
        XCTAssertEqual([num(es[1]["pack_qty"]), num(es[1]["pack_count"]), num(es[1]["qty_delta"]), num(es[1]["amount_fen"]), num(es[1]["unit_cost_fen"])], [24, 5, 120, 26400, 5280])
        XCTAssertEqual(es[1]["unit_name"] as? String, "箱")
        XCTAssertEqual([num(es[2]["qty_delta"]), num(es[2]["amount_fen"])], [-120, -24000])
        log("B 服务器（接口）：\(s.qty) 罐、货值 \(s.value)；流水 \(es.map(describe).joined(separator: "；"))")
    }

    /// C. 手机开着改进价页时，另一台设备（接口）给同一商品卖了 1 个；手机点「确定改」→ 不交，提示「刚才别的手机又记了账…」；
    /// 再点一次成功。服务器只有一次改价（脚本用 psql 数 ops）：3 个、货值 25500
    func testC_staleThenApplied() throws {
        let server = try Server.login(env)
        let (g, _, day) = try seedTenSoldSix(server, name: "E2E 改价酱油", barcode: "6970000110031")
        freshLogin()
        let (app, entry) = openEntry(g)
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 10))
        fill(app, "85")
        let verBefore = try stock(server, g).ver
        try server.sell(g, 1)
        XCTAssertEqual(try stock(server, g).ver, verBefore + 1, "另一台卖了 1 个，账面版本 +1")
        saveAndConfirm(app)
        let err = el(app, "costEdit.error")
        XCTAssertTrue(err.waitForExistence(timeout: 30), "第一次没改")
        XCTAssertEqual(err.label, "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")
        XCTAssertFalse(el(app, "costEdit.done").exists)
        XCTAssertTrue(el(app, "costEdit.target").label.contains("\(day) 进的货 · 10 个"), "还是那次进货")
        shot(app, "C-1-stale")
        let mid = try stock(server, g)
        XCTAssertEqual([mid.qty, mid.value, mid.ver], [3, 17400, verBefore + 1], "第一次点完服务器上没有改价")
        XCTAssertEqual(rows(try server.pull().entries, g).count, 3, "流水还是进货、卖 6 个、卖 1 个")
        // 新价还在框里，再点一次
        XCTAssertEqual(app.textFields["costEdit.cost"].value as? String, "85")
        saveAndConfirm(app, title: "每个 ¥58.00 改成 ¥85.00？")
        waitDone(app, average: "85.00")
        shot(app, "C-2-done")
        let s = try stock(server, g)
        XCTAssertEqual([s.qty, s.value, s.ver], [3, 25500, verBefore + 2], "3 个、货值 255.00，只改了一次")
        let es = rows(try server.pull().entries, g)
        XCTAssertEqual(es.suffix(4).map { $0["type"] as? String }, ["stock_in", "stock_in", "cost_adjust", "cost_fix"])
        XCTAssertEqual(es.count, 7)
        XCTAssertEqual(num(es[6]["cogs_fen"]), 18900, "卖掉的 7 个每个补 27.00")
        log("C 手机：第一次「\(err.exists ? err.label : "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")」（服务器仍 3 个、货值 17400、流水 3 行），第二次「\(el(app, "costEdit.done").label)」；服务器（接口）\(s.qty) 个、货值 \(s.value)，流水 \(es.count) 行，cost_fix cogs \(num(es[6]["cogs_fen"]))")
    }

    /// D. 手机开着改进价页时，另一台设备（接口）又进了一次货（3 个 × ¥60）；手机点「确定改」→ 不交，提示看一眼，
    /// 卡片换成新的那次进货（今天、3 个、每个 ¥60.00）。服务器上没有改价
    func testD_notLatestSwitchesTarget() throws {
        let server = try Server.login(env)
        let (g, _, day) = try seedTenSoldSix(server, name: "E2E 改价陈醋", barcode: "6970000110041")
        freshLogin()
        let (app, entry) = openEntry(g)
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 10))
        let card = el(app, "costEdit.target")
        XCTAssertTrue(card.label.contains("\(day) 进的货 · 10 个"), card.label)
        fill(app, "85")
        let at = Date()
        try server.stockIn(g, packs: 3, unitCostFen: 6000, at: at)
        saveAndConfirm(app, title: "每个 ¥58.00 改成 ¥85.00？")
        let err = el(app, "costEdit.error")
        XCTAssertTrue(err.waitForExistence(timeout: 30), "没改")
        XCTAssertEqual(err.label, "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次")
        XCTAssertFalse(el(app, "costEdit.done").exists)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let c = cal.dateComponents([.month, .day], from: at)
        let today = "\(c.month!)月\(c.day!)日"
        XCTAssertTrue(card.label.contains("\(today) 进的货 · 3 个"), card.label)
        XCTAssertTrue(card.label.contains("当时记的每个 ¥60.00"), card.label)
        shot(app, "D-1-switched")
        let s = try stock(server, g)
        // 4 个货值 232.00 + 3 个 × 60.00
        XCTAssertEqual([s.qty, s.value], [7, 41200], "服务器上没有改价")
        let es = rows(try server.pull().entries, g)
        XCTAssertEqual(es.map { $0["type"] as? String }, ["stock_in", "sale", "stock_in"])
        XCTAssertTrue(es.allSatisfy { isNull($0["voided_at"]) && isNull(($0["flags"] as? [String: Any])?["reprice"]) })
        log("D 手机：「\(err.label)」，卡片换成「\(card.label)」；服务器（接口）\(s.qty) 个、货值 \(s.value)，流水 \(es.count) 行、没有改价")
    }

    /// E. 第二台设备在改价前拉到底、记下游标；手机改价后它接着拉：拿到的流水（被取代的原行 + 改价的四行）`type` 全是旧类型（0.1.0 认识的），
    /// 商品是新货值；从头再拉一遍全店的流水也没有新类型
    func testE_secondDeviceSeesOnlyOldTypes() throws {
        let server = try Server.login(env)
        let (g, target, _) = try seedTenSoldSix(server, name: "E2E 改价白糖", barcode: "6970000110051")
        let second = try Server.login(env, label: "改进价联调 第二台")
        let was = try second.pull()
        XCTAssertEqual(rows(was.entries, g).count, 2)
        freshLogin()
        let (app, entry) = openEntry(g)
        entry.tap()
        XCTAssertTrue(el(app, "page.costEdit").waitForExistence(timeout: 10))
        fill(app, "85")
        saveAndConfirm(app)
        waitDone(app, average: "85.00")
        app.terminate()

        let got = try second.pull(from: was.cursors)
        let es = rows(got.entries, g)
        let types = es.map { $0["type"] as? String ?? "?" }
        // 原来那次进货换了 rev（多了 voided_at）重新下发一遍，后面是改价的四行
        XCTAssertEqual(types, ["stock_in", "stock_in", "stock_in", "cost_adjust", "cost_fix"], "增量拉到：被取代的原行 + 改价的四行")
        XCTAssertTrue(Set(types).isSubset(of: Self.oldTypes))
        XCTAssertEqual(es[0]["id"] as? String, target)
        XCTAssertFalse(isNull(es[0]["voided_at"]), "原行带 voided_at")
        XCTAssertEqual(es[2]["reverses_entry_id"] as? String, target)
        XCTAssertEqual([num(es[1]["amount_fen"]), num(es[2]["amount_fen"]), num(es[3]["value_delta_fen"]), num(es[4]["cogs_fen"])], [85000, -58000, -16200, 16200])
        let p = try XCTUnwrap(got.products[g.id]?["private"] as? [String: Any], "增量里带这个商品")
        XCTAssertEqual([num(p["stock_qty"]), num(p["stock_value_fen"]), num(p["last_cost_fen"])], [4, 34000, 8500])
        let all = try second.pull().entries
        let allTypes = Set(all.map { $0["type"] as? String ?? "?" })
        XCTAssertTrue(allTypes.isSubset(of: Self.oldTypes), "\(allTypes)")
        XCTAssertFalse(isNull(all.first { $0["id"] as? String == target }?["voided_at"]), "从头拉：原来那次进货带 voided_at")
        log("E 第二台设备增量拉到 \(es.count) 行，type = \(types)；商品 \(num(p["stock_qty"])) 个、货值 \(num(p["stock_value_fen"]))；从头拉全店 \(all.count) 行，type 只有 \(allTypes.sorted())")
    }
}
