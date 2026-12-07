import Foundation
import SQLite3
import XCTest

/// H10 换购联调（REVIEW.md 12.3 第 8 条、12.6）：手机对本机服务端（SCRAM 临时 PG），平时跳过。由 `scripts/redeem-live.sh` 跑，
/// 脚本给每条用例新建一家「E2E-」临时店，跑完用 psql 再核对一遍 `redeems` 表、最后删库：
///   TEST_RUNNER_YH_LIVE_BASE / _USER / _PASSWORD   本机服务器、这条用例的店的家用号和密码（密码只从环境变量来）
///   TEST_RUNNER_YH_SIM_DATA                         这台模拟器的 data 目录（读 App 的本地库用）
///   TEST_RUNNER_YH_REDEEM_STATE                     test4a 写、test4b 读的状态文件（升级前的行数）
/// 手机上的事在界面上点；服务器上的事实由测试进程自己以另一台家用手机登录、走 API 核对；
/// 本机库里的事实（冲销行的 id、游标、待传笔数）直接只读打开模拟器里 App 的 sqlite 看。
/// 断网用 Debug 的 `-uiOffline`（请求一律连不上，同 S22b）。
/// test4a / test4b 是「先装旧版再覆盖安装」：脚本先用改过 `UITargetAppPath` 的 xctestrun 让 xcodebuild 装 origin/main 的 App
/// 跑 test4a，再用原样的 xctestrun（装本分支的 App，覆盖安装、不卸载）跑 test4b。
@MainActor
final class RedeemLiveUITests: XCTestCase {
    nonisolated static let beer = "6970000099010"
    nonisolated static let checkerLabel = "换购联调 核对"
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipIf(env["YH_LIVE_BASE"] == nil, "只在手工联调时跑（scripts/redeem-live.sh）")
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
    private func card(_ app: XCUIApplication, _ i: Int) -> XCUIElement { el(app, "records.card.\(i)") }
    private func inCard(_ app: XCUIApplication, _ i: Int, _ id: String) -> XCUIElement { card(app, i).descendants(matching: .any)[id].firstMatch }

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

    private func log(_ s: String) { print("REDEEM-LIVE \(s)") }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    /// 首次进入（16 / 16b）点完，到首页「已同步」
    private func toSyncedHome(_ app: XCUIApplication, timeout: TimeInterval = 90) {
        wait("首页或 16", timeout: timeout) { el(app, "page.home").exists || el(app, "page.onboarding").exists }
        if el(app, "page.onboarding").exists { app.buttons["onboarding.done"].tap() }
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 30))
        wait("已同步（现在「\(syncText(app))」）", timeout: timeout) { syncText(app).contains("已同步") }
    }

    /// 全新安装、账号密码登录（家用），到首页已同步
    private func freshLogin() {
        let app = launch(fresh: true)
        XCTAssertTrue(el(app, "page.login").waitForExistence(timeout: 20))
        let u = app.textFields["login.username"]; u.tap(); u.typeText(env["YH_LIVE_USER"]!)
        let p = app.secureTextFields["login.password"]; p.tap(); p.typeText(env["YH_LIVE_PASSWORD"]!)
        app.buttons["login.submit"].tap()
        toSyncedHome(app)
        app.terminate()
    }

    /// 首页点「换购」→ 快捷键 → 「记一笔」，等面板收起、「刚记的」是这一笔
    private func recordRedeem(_ app: XCUIApplication, yuan: Int) {
        let b = app.buttons["home.redeem"]
        XCTAssertTrue(b.waitForExistence(timeout: 10), "首页有「换购」")
        b.tap()
        XCTAssertTrue(el(app, "page.redeem").waitForExistence(timeout: 5), "面板弹出来")
        el(app, "redeem.quick.\(yuan)").tap()
        XCTAssertEqual(app.buttons["redeem.submit"].label, "记一笔 ¥\(yuan).00")
        app.buttons["redeem.submit"].tap()
        wait("面板收起，刚记的是换购 ¥\(yuan).00", timeout: 10) {
            !el(app, "page.redeem").exists && el(app, "home.records").exists
                && el(app, "home.records").label.contains("换购") && el(app, "home.records").label.contains("\(yuan).00")
        }
    }

    /// 卖一瓶测试啤酒（¥5）；`offline` 时断网记
    private func sellBeer(offline: Bool = false) {
        let app = launch((offline ? ["-uiOffline"] : []) + ["-uiRoute", "sell", "-uiScan", Self.beer, "-uiAutoCommit", "-uiProbe"])
        XCTAssertTrue(el(app, "sell.done").waitForExistence(timeout: 20), "记好了")
        app.terminate()
    }

    // MARK: - 本机库（只读打开模拟器里 App 的 sqlite）

    /// App 的数据目录：按容器元数据里的 bundle id 找（覆盖安装不换容器；卸载重装会换）
    private func appDatabasePath() throws -> String {
        let root = env["YH_SIM_DATA"].map { URL(fileURLWithPath: $0).appendingPathComponent("Containers/Data/Application") }
            ?? URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        for dir in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let meta = dir.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let d = NSDictionary(contentsOf: meta), d["MCMMetadataIdentifier"] as? String == "cn.yuanhuishop.zhangben" else { continue }
            let p = dir.appendingPathComponent("Library/Application Support/zhangben.sqlite").path
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        throw NSError(domain: "RedeemLive", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到 App 的本地库（\(root.path)）"])
    }

    /// 一条只读查询，每行按列顺序给字符串（NULL 为 nil）
    private func local(_ sql: String) throws -> [[String?]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(try appDatabasePath(), &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw NSError(domain: "RedeemLive", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw NSError(domain: "RedeemLive", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(sql)：\(String(cString: sqlite3_errmsg(db)))"])
        }
        defer { sqlite3_finalize(st) }
        var rows: [[String?]] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw NSError(domain: "RedeemLive", code: 4, userInfo: [NSLocalizedDescriptionKey: "\(sql)：\(String(cString: sqlite3_errmsg(db)))"])
            }
            rows.append((0..<sqlite3_column_count(st)).map { i in sqlite3_column_text(st, i).map { String(cString: $0) } })
        }
        return rows
    }

    private func localInt(_ sql: String) throws -> Int { Int(try XCTUnwrap(try local(sql).first?.first ?? nil)) ?? Int.min }
    private func localPending() throws -> Int { try localInt("SELECT count(*) FROM outbox WHERE status = 'pending'") }
    private func localHasRedeemTable() throws -> Bool { try localInt("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'redeem'") == 1 }
    private func localMigrations() throws -> [String] { try local("SELECT identifier FROM grdb_migrations ORDER BY rowid").map { $0[0] ?? "" } }
    private func localLedgerCursor() throws -> Int? { try local("SELECT value FROM meta WHERE key = 'cursor.ledger'").first?.first.flatMap { $0 }.flatMap(Int.init) }
    /// 本机当天（上海）换购合计的口径：未撤销的原行之和（同 `LocalDB.redeemOpenTotalFen`）
    private func localRedeemOpenTotal() throws -> Int {
        try localInt("SELECT COALESCE(SUM(amount_fen), 0) FROM redeem WHERE reverses_id IS NULL AND voided_at IS NULL")
    }

    // MARK: - 服务器核对（测试进程自己当另一台家用手机）

    struct Server {
        let base: String, token: String, epoch: String
        static func login(_ env: [String: String]) throws -> Server {
            let r = try call(env["YH_LIVE_BASE"]!, "POST", "/v1/auth/login", ["username": env["YH_LIVE_USER"]!, "password": env["YH_LIVE_PASSWORD"]!,
                                                                             "device_id": UUID().uuidString.lowercased(), "label": checkerLabel]).json
            return Server(base: env["YH_LIVE_BASE"]!, token: try XCTUnwrap(r["token"] as? String, "核对用的手机登录不上：\(r)"), epoch: r["epoch"] as! String)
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
        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) throws -> (status: Int, json: [String: Any]) {
            try Self.call(base, method, path, body, token: token)
        }
        /// 从头拉一遍：流水和换购（家用看全店）
        func pullAll() throws -> (entries: [[String: Any]], redeems: [[String: Any]]) {
            var cur: [String: Any] = ["catalog": 0, "ledger": 0]
            var e: [[String: Any]] = [], rd: [[String: Any]] = []
            for _ in 0..<50 {
                let r = try call("POST", "/v1/sync", ["epoch": epoch, "cursors": cur, "app_build": 1, "pull": true, "ops": []]).json
                let c = try XCTUnwrap(r["changes"] as? [String: Any], "\(r)")
                e += c["entries"] as! [[String: Any]]; rd += c["redeems"] as? [[String: Any]] ?? []
                cur = r["cursors"] as! [String: Any]
                let more = r["has_more"] as! [String: Bool]
                if !more["catalog"]! && !more["ledger"]! { break }
            }
            return (e, rd)
        }
        func redeems() throws -> [[String: Any]] { try pullAll().redeems }
        /// 推几个 op，都要 applied
        func push(_ ops: [[String: Any]], file: StaticString = #filePath, line: UInt = #line) throws {
            let r = try call("POST", "/v1/sync", ["epoch": epoch, "cursors": ["catalog": 0, "ledger": 0], "app_build": 1, "pull": false, "ops": ops])
            let results = r.json["results"] as? [[String: Any]] ?? []
            XCTAssertEqual(results.map { $0["status"] as? String }, ops.map { _ in "applied" }, "\(r)", file: file, line: line)
        }
        static func op(_ type: String, _ payload: [String: Any]) -> [String: Any] {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return ["id": UUID().uuidString.lowercased(), "type": type, "occurred_at": f.string(from: Date()), "payload": payload]
        }
        /// 用接口记一笔换购，返回它的 id
        @discardableResult func redeem(fen: Int) throws -> String {
            let id = UUID().uuidString.lowercased()
            try push([Self.op("redeem", ["redeem_id": id, "amount_fen": fen])])
            return id
        }
        func voidRedeem(_ id: String) throws { try push([Self.op("void", ["target": ["redeem_id": id]])]) }
        /// 铺一样测试啤酒：卖价 ¥5，期初 100 瓶 × ¥3
        func seedBeer() throws {
            let p = UUID().uuidString.lowercased()
            try push([Self.op("product_upsert", ["product_id": p, "barcode": RedeemLiveUITests.beer, "name": "E2E 测试啤酒", "price_fen": 500, "quick": false, "base_unit": "瓶"]),
                      Self.op("opening", ["entry_id": UUID().uuidString.lowercased(), "product_id": p, "counted_qty": 100, "unit_cost_fen": 300])])
        }
        func devices() throws -> [[String: Any]] { try call("GET", "/v1/devices").json["devices"] as? [[String: Any]] ?? [] }
        /// App 那台手机：最新的、不是核对用的
        func appDevice(role: String = "family") throws -> String {
            let ds = try devices().filter { $0["role"] as? String == role && $0["label"] as? String != RedeemLiveUITests.checkerLabel && $0["is_me"] as? Bool != true }
            return try XCTUnwrap(ds.max { ($0["created_at"] as! String) < ($1["created_at"] as! String) }?["id"] as? String)
        }
        func revoke(_ id: String) throws { XCTAssertEqual(try call("POST", "/v1/devices/\(id)/revoke").status, 204) }
        func pairCode(role: String, label: String) throws -> String {
            let r = try call("POST", "/v1/pairing-tokens", ["role": role, "label": label])
            XCTAssertEqual(r.status, 201)
            return "YHZB1:" + (r.json["code"] as! String)
        }
    }

    private func fen(_ r: [String: Any]) -> Int { (r["amount_fen"] as? NSNumber)?.intValue ?? Int.min }
    private func isNull(_ v: Any?) -> Bool { v == nil || v is NSNull }
    private func mine(_ rs: [[String: Any]], _ device: String) -> [[String: Any]] { rs.filter { $0["device_id"] as? String == device } }
    private func late(_ e: [String: Any]) -> Bool { (e["flags"] as? [String: Any])?["late_from_revoked"] as? Bool == true }

    // MARK: - 用例

    /// ① 家用：首页「换购」→ 8 元 → 记一笔 → 服务器一行 800；断网在首页点「记错了」撤销（本机先有一条临时冲销行）→ 联网：
    /// 服务器两行（原行带 voided_at + 一条 −800 冲销行）；手机再同步后本机的冲销行就是服务器派生的那一行（同 id、不重复），记的账里「已撤销」
    func test1FamilyRecordAndUndo() throws {
        freshLogin()
        let server = try Server.login(env)
        let device = try server.appDevice()
        let app = launch()
        toSyncedHome(app)
        recordRedeem(app, yuan: 8)
        shot(app, "1-home-recorded")
        try wait("服务器收到这笔换购") { try mine(server.redeems(), device).count == 1 }
        let orig = try XCTUnwrap(mine(server.redeems(), device).first)
        let origId = try XCTUnwrap(orig["id"] as? String)
        XCTAssertEqual(fen(orig), 800)
        XCTAssertTrue(isNull(orig["voided_at"]) && isNull(orig["reverses_id"]))
        try wait("手机拿到确认") { try localPending() == 0 && localInt("SELECT count(*) FROM redeem WHERE rev IS NOT NULL") == 1 }
        XCTAssertEqual(try local("SELECT lower(id), amount_fen FROM redeem"), [[origId, "800"]], "本机就是这一行")
        log("① 记一笔后：服务器 redeems 1 行 800（id \(origId.prefix(8))），本机 1 行、已确认")
        app.terminate()

        // 断网撤销：首页「记错了」→ 撤销这一笔
        let off = launch(["-uiOffline"])
        XCTAssertTrue(off.buttons["home.undo"].waitForExistence(timeout: 20))
        off.buttons["home.undo"].tap()
        XCTAssertTrue(el(off, "undo.all").waitForExistence(timeout: 5))
        XCTAssertTrue(el(off, "undo.subtitle").label.hasSuffix("记的换购，收了 ¥8.00"), el(off, "undo.subtitle").label)
        el(off, "undo.all").tap()
        XCTAssertTrue(inCard(off, 0, "records.voided").waitForExistence(timeout: 5))
        XCTAssertEqual(el(off, "records.notice").label, "撤销了")
        off.terminate()
        let temp = try local("SELECT lower(id), amount_fen, rev FROM redeem WHERE reverses_id IS NOT NULL")
        XCTAssertEqual(temp.count, 1)
        XCTAssertEqual(temp[0][1], "-800"); XCTAssertNil(temp[0][2], "本机临时冲销行还没有 rev")
        XCTAssertEqual(try localPending(), 1, "撤销待传")
        XCTAssertTrue(try mine(server.redeems(), device).allSatisfy { isNull($0["voided_at"]) }, "断网：服务器上还没撤")

        // 联网：推撤销、拉回服务器派生的冲销行
        let on = launch(["-uiRoute", "records"])
        XCTAssertTrue(el(on, "page.records").waitForExistence(timeout: 20))
        try wait("服务器上撤掉了") { try mine(server.redeems(), device).count == 2 }
        let rows = try mine(server.redeems(), device)
        let o = try XCTUnwrap(rows.first { $0["id"] as? String == origId })
        let rev = try XCTUnwrap(rows.first { $0["id"] as? String != origId })
        XCTAssertFalse(isNull(o["voided_at"]), "原行带 voided_at")
        XCTAssertEqual(fen(rev), -800); XCTAssertEqual(rev["reverses_id"] as? String, origId)
        let revId = try XCTUnwrap(rev["id"] as? String)
        try wait("本机的冲销行换成服务器那一行") {
            try localPending() == 0 && local("SELECT lower(id) FROM redeem WHERE reverses_id IS NOT NULL AND rev IS NOT NULL") == [[revId]]
        }
        XCTAssertNotEqual(temp[0][0], revId, "临时行的 id 是本机随便生成的，和服务器派生的不同")
        XCTAssertEqual(try localInt("SELECT count(*) FROM redeem"), 2, "原行 + 一条冲销行，不重复")
        XCTAssertEqual(try localInt("SELECT count(*) FROM redeem WHERE lower(id) = '\(origId)' AND voided_at IS NOT NULL"), 1)
        XCTAssertTrue(inCard(on, 0, "records.redeem").exists && inCard(on, 0, "records.voided").exists, "记的账里显示已撤销")
        XCTAssertFalse(card(on, 0).buttons["records.undo"].exists)
        XCTAssertFalse(card(on, 1).exists, "只有一张卡（冲销行不单独成卡）")
        shot(on, "1-records-voided")
        log("① 撤销后：服务器 2 行（原行 voided_at 有值；冲销行 \(revId.prefix(8)) −800）；本机临时行 \(temp[0][0]!.prefix(8)) 换成 \(revId.prefix(8))，共 2 行")
    }

    /// ② 收银员（同一台模拟器，全新安装后扫收银员码登录）：记换购 1 元、5 元；家用（接口）撤掉 5 元那笔；收银员同步后那笔显示「已撤销」
    /// （本机只收到 voided_at，没有冲销行），「我刚记的」回到 1 元那笔，本机当天合计只算 1 元
    func test2CashierSeesFamilyVoid() throws {
        let server = try Server.login(env)
        let code = try server.pairCode(role: "cashier", label: "收银甲")
        let app = launch(["-uiRedeemCode", code], fresh: true)
        toSyncedHome(app)
        let cashier = try server.appDevice(role: "cashier")
        XCTAssertFalse(app.buttons["home.stockIn"].exists, "收银员首页")
        recordRedeem(app, yuan: 1)
        recordRedeem(app, yuan: 5)
        try wait("服务器收到两笔") { try mine(server.redeems(), cashier).count == 2 }
        let five = try XCTUnwrap(mine(server.redeems(), cashier).first { fen($0) == 500 }?["id"] as? String)
        try wait("收银员拿到确认") { try localPending() == 0 }
        XCTAssertEqual(try localRedeemOpenTotal(), 600)
        try server.voidRedeem(five)
        let all = try server.redeems()
        XCTAssertEqual(all.map(fen).sorted(), [-500, 100, 500], "服务器（家用看）三行：1 元、5 元原行、−5 元冲销行")
        // 收银员下一趟同步（15 秒一趟）
        wait("「我刚记的」回到 1 元那笔", timeout: 45) { el(app, "home.records").label.contains("1.00") }
        XCTAssertTrue(app.buttons["home.undo"].exists)
        shot(app, "2-cashier-home-after-void")
        el(app, "home.records").tap()
        XCTAssertTrue(el(app, "page.records").waitForExistence(timeout: 5))
        XCTAssertEqual(inCard(app, 0, "records.amount").label, "5.00 元")
        XCTAssertTrue(inCard(app, 0, "records.redeem").exists && inCard(app, 0, "records.voided").exists, "5 元那笔显示已撤销")
        XCTAssertFalse(card(app, 0).buttons["records.undo"].exists)
        XCTAssertTrue(inCard(app, 1, "records.redeem").exists && card(app, 1).buttons["records.undo"].exists, "1 元那笔还能撤")
        shot(app, "2-cashier-records")
        let rows = try local("SELECT amount_fen, voided_at IS NOT NULL, reverses_id IS NOT NULL FROM redeem ORDER BY amount_fen")
        XCTAssertEqual(rows, [["100", "0", "0"], ["500", "1", "0"]], "本机只有两条原行，5 元那条只多了 voided_at，没有冲销行")
        XCTAssertEqual(try localRedeemOpenTotal(), 100, "本机当天合计不算撤掉的")
        log("② 服务器 3 行 \(all.map(fen).sorted())；收银员本机 2 行（5 元带 voided_at、无冲销行），未撤销合计 100 分")
    }

    /// ③ 断网记三笔（1、5、15 元）→ 顶栏和「待传的账」都是 3 笔 → 联网，响应到了、本地还没提交时强杀（服务器已有三行，本机三笔仍待传）
    /// → 重开原样重发 → 服务器还是正好三行
    func test3OfflineThreeThenReplay() throws {
        freshLogin()
        let server = try Server.login(env)
        let device = try server.appDevice()
        let app = launch(["-uiOffline"])
        XCTAssertTrue(el(app, "page.home").waitForExistence(timeout: 20))
        for y in [1, 5, 15] { recordRedeem(app, yuan: y) }
        wait("顶栏「3 笔待传」（现在「\(syncText(app))」）", timeout: 15) { syncText(app).contains("3 笔待传") }
        XCTAssertTrue(syncText(app).contains("没网"))
        shot(app, "3-home-offline-3-pending")
        el(app, "syncStatus").tap()
        XCTAssertTrue(el(app, "page.pending").waitForExistence(timeout: 5))
        XCTAssertTrue(el(app, "pending.headline").label.hasPrefix("没网"), el(app, "pending.headline").label)
        XCTAssertEqual(app.staticTexts.matching(identifier: "pending.row").count, 3)
        for a in ["1.00", "5.00", "15.00"] {
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "换购 ¥\(a)")).count, 1, a)
        }
        shot(app, "3-pending-panel")
        app.terminate()
        XCTAssertEqual(try localPending(), 3)
        XCTAssertTrue(try mine(server.redeems(), device).isEmpty, "断网：服务器上一行都没有")

        // 联网，响应到达后、本地提交前强杀：服务器已入账，本机还以为没传
        let dying = launch(["-uiCrashAt", "beforeCommit"])
        wait("在 beforeCommit 退出", timeout: 60) { dying.state == .notRunning }
        let first = try mine(server.redeems(), device)
        XCTAssertEqual(first.map(fen).sorted(), [100, 500, 1500], "服务器正好三行")
        XCTAssertEqual(try localPending(), 3, "本机三笔仍待传（下次原样重发）")

        let again = launch()
        toSyncedHome(again)
        try wait("重发的三笔拿到确认") { try localPending() == 0 }
        let second = try mine(server.redeems(), device)
        XCTAssertEqual(second.map(fen).sorted(), [100, 500, 1500], "重放后还是三行")
        XCTAssertEqual(Set(second.compactMap { $0["id"] as? String }), Set(first.compactMap { $0["id"] as? String }), "还是那三行")
        XCTAssertEqual(try server.redeems().count, 3, "全店也只有这三行")
        XCTAssertEqual(try local("SELECT amount_fen FROM redeem WHERE rev IS NOT NULL ORDER BY amount_fen"), [["100"], ["500"], ["1500"]])
        XCTAssertEqual(try localInt("SELECT count(*) FROM redeem"), 3)
        log("③ 断网 3 笔待传 → 强杀前服务器 3 行、本机仍 3 笔待传 → 重发后服务器仍 3 行 [100, 500, 1500]，本机待传 0")
    }

    private struct UpgradeState: Codable {
        var device: String, entries: Int, pending: Int, cursor: Int, redeemIds: [String], voidedSale: String
    }

    /// ④a（装着 origin/main 的旧版 App，本地库 v5）：店里先用接口记两笔换购；旧版登录、同步（`ledger` 游标越过这两笔，旧版不认识、
    /// 没存）；联网卖两瓶；断网再卖一瓶（待传的卖出）、撤掉第一瓶（在途撤销）。记下升级前的流水行数、待传笔数
    func test4aOldAppV5Prepare() throws {
        let server = try Server.login(env)
        try server.seedBeer()
        let r1 = try server.redeem(fen: 800), r2 = try server.redeem(fen: 1500)
        let maxRev = try XCTUnwrap(server.redeems().compactMap { ($0["rev"] as? NSNumber)?.intValue }.max())
        freshLogin()
        let device = try server.appDevice()
        XCTAssertEqual(try localMigrations().last, "v5-identity", "装的是旧版（本地库 v5）")
        XCTAssertFalse(try localHasRedeemTable())
        sellBeer(); sellBeer()
        toSyncedHome(launch()); XCUIApplication().terminate()
        try wait("两笔卖出传上去了") { try mine(server.pullAll().entries, device).filter { $0["type"] as? String == "sale" }.count == 2 }
        let cursor = try XCTUnwrap(try localLedgerCursor())
        XCTAssertGreaterThanOrEqual(cursor, maxRev, "ledger 游标已经越过那两笔换购")
        sellBeer(offline: true)
        // 在途撤销：断网撤掉最早那瓶（从新到旧：待传的、第二瓶、第一瓶）
        let app = launch(["-uiOffline", "-uiRoute", "records"])
        XCTAssertTrue(card(app, 2).waitForExistence(timeout: 20))
        let undo = card(app, 2).buttons["records.undo"]
        for _ in 0..<6 where !undo.isHittable { app.swipeUp() }
        undo.tap()
        XCTAssertTrue(el(app, "undo.all").waitForExistence(timeout: 5))
        el(app, "undo.all").tap()
        XCTAssertTrue(inCard(app, 2, "records.voided").waitForExistence(timeout: 5))
        shot(app, "4a-old-app-records")
        app.terminate()
        let voided = try XCTUnwrap(try local("SELECT lower(reverses_entry_id) FROM entry WHERE reverses_entry_id IS NOT NULL AND seq IS NULL").first?.first ?? nil)
        let state = UpgradeState(device: device, entries: try localInt("SELECT count(*) FROM entry"), pending: try localPending(),
                                 cursor: cursor, redeemIds: [r1, r2], voidedSale: voided)
        XCTAssertEqual(state.pending, 2, "待传：一笔卖出 + 一笔撤销")
        try JSONEncoder().encode(state).write(to: URL(fileURLWithPath: env["YH_REDEEM_STATE"]!))
        log("④a 旧版（\(try localMigrations().last ?? "?")）：流水 \(state.entries) 行、待传 \(state.pending) 笔、ledger 游标 \(cursor) ≥ 换购的 rev \(maxRev)；服务器已有 2 笔换购，本机没有 redeem 表")
    }

    /// ④b（xcodebuild 把本分支的 App 覆盖装上，没卸载）：没启动前库还是 v5、数据原样；断网启动一次 = 只跑迁移：流水行数、
    /// 待传笔数不变，`ledger` 游标清掉、`redeem` 表是空的；联网同步：待传的各落一条，服务器那两笔换购出现在记的账里
    func test4bUpgradeToV6Repull() throws {
        let state = try JSONDecoder().decode(UpgradeState.self, from: Data(contentsOf: URL(fileURLWithPath: env["YH_REDEEM_STATE"]!)))
        let server = try Server.login(env)
        // 覆盖安装之后、启动之前：还是旧库
        XCTAssertEqual(try localMigrations().last, "v5-identity", "覆盖安装没有动数据，库还是 v5")
        XCTAssertEqual(try localInt("SELECT count(*) FROM entry"), state.entries)
        XCTAssertEqual(try localPending(), state.pending)

        let off = launch(["-uiOffline"])
        XCTAssertTrue(el(off, "page.home").waitForExistence(timeout: 30), "升级后直接进首页（会话还在）")
        XCTAssertTrue(off.buttons["home.redeem"].exists, "是新版")
        wait("顶栏「\(state.pending) 笔待传」（现在「\(syncText(off))」）", timeout: 15) { syncText(off).contains("\(state.pending) 笔待传") }
        shot(off, "4b-upgraded-offline")
        off.terminate()
        XCTAssertEqual(try localMigrations().last, "v6-redeem")
        XCTAssertEqual(try localInt("SELECT count(*) FROM entry"), state.entries, "流水行数升级前后一致")
        XCTAssertEqual(try localPending(), state.pending, "待传笔数升级前后一致")
        XCTAssertNil(try localLedgerCursor(), "ledger 游标清掉了（等联网重拉）")
        XCTAssertEqual(try localInt("SELECT count(*) FROM redeem"), 0)
        XCTAssertEqual(try mine(server.pullAll().entries, state.device).count, 2, "服务器上还只有联网卖的两行")

        let on = launch()
        toSyncedHome(on)
        try wait("待传的传完、游标重新走到头") { try localPending() == 0 && (localLedgerCursor() ?? 0) >= state.cursor }
        let es = try server.pullAll().entries
        let my = mine(es, state.device)
        XCTAssertEqual(my.filter { $0["type"] as? String == "sale" && isNull($0["reverses_entry_id"]) }.count, 3, "三瓶各一行（待传那瓶只落一条）")
        let reversals = my.filter { !isNull($0["reverses_entry_id"]) }
        XCTAssertEqual(reversals.map { $0["reverses_entry_id"] as? String }, [state.voidedSale], "在途撤销只落一条冲销行")
        XCTAssertEqual(try localInt("SELECT count(*) FROM entry"), es.count, "本机流水和服务器一样多（重拉没有重复）")
        XCTAssertEqual(es.count, state.entries, "也和升级前一样多（两条本机临时行换成了服务器的行）")
        XCTAssertEqual(try localInt("SELECT count(*) FROM entry WHERE seq IS NULL"), 0)
        XCTAssertEqual(Set(try local("SELECT lower(id) FROM redeem WHERE rev IS NOT NULL").map { $0[0]! }), Set(state.redeemIds), "两笔换购补回来了")
        XCTAssertEqual(try server.redeems().count, 2)
        on.terminate()

        let rec = launch(["-uiRoute", "records"])
        XCTAssertTrue(el(rec, "page.records").waitForExistence(timeout: 20))
        XCTAssertTrue(card(rec, 5).waitForExistence(timeout: 10), "今天六张：三张卖出 + 两张换购 + 铺货的期初")
        XCTAssertFalse(card(rec, 6).exists)
        let redeemCards = (0..<6).filter { inCard(rec, $0, "records.redeem").exists }
        XCTAssertEqual(redeemCards.count, 2, "服务器那两笔换购出现在记的账里")
        XCTAssertEqual(Set(redeemCards.map { inCard(rec, $0, "records.amount").label }), ["8.00 元", "15.00 元"])
        XCTAssertEqual(inCard(rec, redeemCards[0], "records.device").label, Self.checkerLabel, "写着是哪台手机记的")
        XCTAssertEqual((0..<6).filter { inCard(rec, $0, "records.voided").exists }.count, 1, "撤掉的那瓶仍是已撤销")
        shot(rec, "4b-records-after-repull")
        log("④b 升级后（v6-redeem）：断网时流水 \(state.entries) 行、待传 \(state.pending) 笔不变、游标清空；联网后本机流水 \(es.count) 行 = 服务器，卖出 3 行、冲销 1 行，换购 2 笔进了记的账")
    }

    /// ⑤ 被踢的家用机：联网记一笔 8 元；断网再记一笔 5 元、撤掉 8 元那笔；家用（接口）把这台踢掉；联网补传：
    /// 5 元换购直接入账（带 late_from_revoked），撤销进暂存（held），8 元那笔在服务器上还没撤；家用确认后才撤
    func test5KickedFamilyLateRedeemAndHeldVoid() throws {
        freshLogin()
        let server = try Server.login(env)
        let device = try server.appDevice()
        let a = launch()
        toSyncedHome(a)
        recordRedeem(a, yuan: 8)
        try wait("服务器收到 8 元那笔") { try mine(server.redeems(), device).count == 1 }
        try wait("手机拿到确认") { try localPending() == 0 }
        a.terminate()

        let off = launch(["-uiOffline"])
        XCTAssertTrue(el(off, "page.home").waitForExistence(timeout: 20))
        recordRedeem(off, yuan: 5)
        el(off, "home.records").tap()
        XCTAssertTrue(el(off, "page.records").waitForExistence(timeout: 5))
        XCTAssertEqual(inCard(off, 1, "records.amount").label, "8.00 元")
        card(off, 1).buttons["records.undo"].tap()
        XCTAssertTrue(el(off, "undo.all").waitForExistence(timeout: 5))
        el(off, "undo.all").tap()
        XCTAssertTrue(inCard(off, 1, "records.voided").waitForExistence(timeout: 5))
        off.terminate()
        XCTAssertEqual(try localPending(), 2, "待传：一笔换购 + 一笔撤销")

        try server.revoke(device)
        let on = launch()
        XCTAssertTrue(el(on, "page.kicked").waitForExistence(timeout: 40), "进 25b")
        on.terminate()
        // 重开（联网）：启动时用旧令牌补传
        let again = launch()
        XCTAssertTrue(el(again, "page.kicked").waitForExistence(timeout: 20), "重启后仍是 25b")
        try wait("补传完", timeout: 40) { try !el(again, "kicked.pending").exists && mine(server.redeems(), device).count == 2 }
        shot(again, "5-kicked-drained")
        let rows = try mine(server.redeems(), device)
        let five = try XCTUnwrap(rows.first { fen($0) == 500 }), eight = try XCTUnwrap(rows.first { fen($0) == 800 })
        XCTAssertTrue(late(five), "5 元那笔直接入账，带 late_from_revoked：\(five)")
        XCTAssertFalse(late(eight))
        XCTAssertTrue(isNull(eight["voided_at"]), "撤销没有直接生效")
        let held = (try server.call("GET", "/v1/held-ops").json["held"] as? [[String: Any]] ?? []).filter { $0["device_id"] as? String == device }
        XCTAssertEqual(held.map { $0["type"] as? String }, ["void"], "撤销进暂存")
        log("⑤ 补传后：服务器 2 行（5 元带 late_from_revoked；8 元未撤）；暂存 1 笔 void")
        // 家用确认后才撤
        let id = try XCTUnwrap(held.first?["id"] as? String)
        XCTAssertEqual(try server.call("POST", "/v1/held-ops/\(id)/resolve", ["action": "accept"]).status, 200)
        let after = try mine(server.redeems(), device)
        XCTAssertEqual(after.map(fen).sorted(), [-800, 500, 800], "确认后多一条 −800 冲销行")
        XCTAssertFalse(isNull(after.first { fen($0) == 800 }?["voided_at"]))
    }

    /// ⑥ 看账：卖一瓶 ¥5、记一笔换购 ¥8 后，看账今天「卖了」= 服务器日报的 sold_fen = 1300（含换购 800）
    func test6ReportTodayIncludesRedeem() throws {
        let server = try Server.login(env)
        try server.seedBeer()
        freshLogin()
        let device = try server.appDevice()
        sellBeer()
        let app = launch()
        toSyncedHome(app)
        recordRedeem(app, yuan: 8)
        try wait("卖出和换购都传上去了") {
            try mine(server.redeems(), device).count == 1 && mine(server.pullAll().entries, device).count == 1 && localPending() == 0
        }
        let t = try server.call("GET", "/v1/reports/today").json
        XCTAssertEqual((t["sold_fen"] as? NSNumber)?.intValue, 1300, "\(t)")
        XCTAssertEqual((t["redeem_fen"] as? NSNumber)?.intValue, 800)
        app.buttons["home.reports"].tap()
        XCTAssertTrue(el(app, "page.reports").waitForExistence(timeout: 10))
        XCTAssertTrue(el(app, "reports.sold").waitForExistence(timeout: 20))
        XCTAssertEqual(el(app, "reports.sold").value as? String, "1300", "看账今天卖了 = 卖出 500 + 换购 800")
        XCTAssertEqual(el(app, "reports.sold").label, "¥13.00")
        let hasRow = el(app, "page.reports").staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "换购")).count > 0
        shot(app, "6-reports-today")
        log("⑥ 看账「今天卖了」\(el(app, "reports.sold").label)；服务器日报 sold_fen=1300、redeem_fen=800、profit_fen=\(t["profit_fen"] ?? "?")；看账页\(hasRow ? "有" : "还没有")「换购」一行")
    }
}
