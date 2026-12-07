import Foundation
import GRDB
import XCTest
@testable import ShopCore

/// H10 换购的同步：落库（按 id 覆盖、游标、旧服务器没有 `redeems` 键）、收银员只留本机的、换身份 / 被踢 / 换 epoch 清投影、
/// `redeem` 和撤换购的 `void` 的各种结果（applied / replayed / rejected invalid / id_conflict）、恢复队列、
/// 升 v6 后流水流重拉的幂等。用 `SyncEngineTests` 的假服务器。
extension SyncEngineTests {
    var otherPhone: UUID { uuid(0x5A2) }

    func page(_ data: Data) throws -> SyncResponse { try SyncResponse.decode(data) }

    func redeemCount(_ db: LocalDB, _ cond: String = "1") throws -> Int {
        try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM redeem WHERE \(cond)") ?? 0 }
    }

    /// 本机的换购原行原样变成服务器行
    func serverRedeem(_ db: LocalDB, _ id: UUID, rev: Int, voidedAt: String? = nil) throws -> [String: Any] {
        let r = try XCTUnwrap(try db.writer.read { try Row.fetchOne($0, sql: "SELECT * FROM redeem WHERE id = ?", arguments: [id.uuidString]) })
        return redeemJSON(id: id, op: try parseUUID(try XCTUnwrap(r["op_id"] as String?)), amount: r["amount_fen"],
                          device: try parseUUID(r["device_id"]), at: r["occurred_at"], rev: rev, voidedAt: voidedAt)
    }

    /// 记一笔换购并让服务器确认（带回服务器行）
    func confirmedRedeem(_ db: LocalDB, _ fen: Int64, at: Date = Date(), rev: Int = 5) throws -> RedeemRecord {
        let r = try db.recordRedeem(amountFen: Fen(fen), at: at)
        let b = try XCTUnwrap(try db.nextPushBatch())
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b, appBuild: 1)), cursor: rev,
                                                       redeems: [try serverRedeem(db, r.id, rev: rev)])), sent: b)
        XCTAssertEqual(try db.syncStatus().pendingCount, 0)
        return r
    }

    // MARK: 落库

    /// 只有换购的页：按 id 覆盖、游标照常前进、`has_more` 接着拉；同一页再来一遍不多不少
    func testPulledRedeemsUpsertAndRedeemOnlyPageAdvancesCursor() throws {
        let db = try makeDB()
        let a = uuid(0x701), b = uuid(0x702), c = uuid(0x703), voidOp = uuid(0x7F1)
        let p1 = try response(ops: [], cursor: 9, moreLedger: true, redeems: [
            redeemJSON(id: a, amount: 100, device: otherPhone, at: "2026-11-21T09:00:00.000Z", rev: 1, label: "小王的手机"),
            redeemJSON(id: b, amount: 500, device: otherPhone, at: "2026-11-21T09:05:00Z", rev: 2)], ledgerCursor: 2)
        try db.applySyncResponse(try page(p1), sent: nil)
        XCTAssertEqual(try db.meta(.ledgerCursor), "2", "只有换购的页游标也前进")
        XCTAssertEqual(try db.meta(.catalogCursor), "9")
        XCTAssertEqual(try redeemCount(db), 2)
        XCTAssertEqual(try db.count("entry"), 0)

        // 下一页：b 被那台手机撤了（冲销行 + 原行的新版本）
        let p2 = try response(ops: [], cursor: 9, redeems: [
            redeemJSON(id: c, op: voidOp, amount: -500, device: otherPhone, at: "2026-11-21T10:00:00.000Z", rev: 3, reverses: b),
            redeemJSON(id: b, amount: 500, device: otherPhone, at: "2026-11-21T09:05:00Z", rev: 4, voidedAt: "2026-11-21T10:00:00.000Z")],
                              ledgerCursor: 4)
        for _ in 0..<2 { try db.applySyncResponse(try page(p2), sent: nil) }      // 第二遍 = 重拉
        try db.applySyncResponse(try page(p1), sent: nil)                          // 旧页再来一遍也只是覆盖
        try db.applySyncResponse(try page(p2), sent: nil)
        XCTAssertEqual(try db.meta(.ledgerCursor), "4")
        XCTAssertEqual(try redeemCount(db), 3, "按 id 覆盖，不重复")
        let rows = try db.writer.read { try Row.fetchAll($0, sql: "SELECT * FROM redeem ORDER BY rev") }
        XCTAssertEqual(rows.map { $0["id"] as String }, [a, c, b].map(\.uuidString))
        XCTAssertEqual(rows[0]["occurred_at"] as String, "2026-11-21T17:00:00.000+08:00", "时间换成本地统一格式")
        XCTAssertEqual(rows[1]["reverses_id"] as String?, b.uuidString)
        XCTAssertEqual(rows[1]["amount_fen"] as Int64, -500)
        XCTAssertEqual(rows[2]["voided_at"] as String?, "2026-11-21T18:00:00.000+08:00")
        let day = try CalendarDate("2026-11-21")
        let list = try db.redeems(on: day)
        XCTAssertEqual(list.map(\.id), [b, a], "冲销行不成卡")
        XCTAssertEqual(list.map(\.voided), [true, false])
        XCTAssertEqual(list.map(\.deviceLabel), ["小王的手机", "小王的手机"])
        XCTAssertEqual(try db.redeemOpenTotalFen(on: day), 100)
    }

    /// H10 之前的服务器：响应里没有 `redeems` 这个键，照常处理
    func testResponseWithoutRedeemsKeyStillApplies() throws {
        let db = try makeDB()
        let mine = try db.recordRedeem(amountFen: Fen(100))
        let r = try page(try response(ops: [], cursor: 8))
        XCTAssertTrue(r.changes.redeems.isEmpty)
        try db.applySyncResponse(r, sent: nil)
        XCTAssertEqual(try db.meta(.ledgerCursor), "8")
        XCTAssertEqual(try redeemCount(db), 1, "本机记的还在")
        XCTAssertEqual(try db.lastRecordItem(), .redeem(mine))
    }

    /// 收银员：只留本机的（服务器本来就不发别的手机的；发了也不落库）
    func testCashierKeepsOnlyOwnRedeems() throws {
        let db = try LocalDB(writer: try DatabaseQueue(configuration: LocalDB.configuration()), faultHook: nil)
        try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: .cashier, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "小王的手机"))
        try db.setMeta(.serverEpoch, epoch.uuidString)
        let at = Op.formatTimestamp(Date())
        try db.applySyncResponse(try page(try response(ops: [], cursor: 6, redeems: [
            redeemJSON(id: uuid(0x711), amount: 100, device: me, at: at, rev: 1),
            redeemJSON(id: uuid(0x712), amount: 900, device: otherPhone, at: at, rev: 2, label: "柜台手机"),
            // 本机那笔被家里人撤了：冲销行记在家里人的手机上（服务器不会发给收银员），原行带 voided_at
            redeemJSON(id: uuid(0x713), amount: 300, device: me, at: at, rev: 4, voidedAt: at),
            redeemJSON(id: uuid(0x714), amount: -300, device: otherPhone, at: at, rev: 3, reverses: uuid(0x713))])), sent: nil)
        XCTAssertEqual(try redeemCount(db), 2)
        XCTAssertEqual(try redeemCount(db, "device_id <> '\(me.uuidString)'"), 0, "别的手机的一行都没有")
        XCTAssertEqual(try db.meta(.ledgerCursor), "6")
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(Date())), 100, "被别的手机撤掉的不算，虽然没有冲销行")
    }

    // MARK: 换身份、被踢、换 epoch、退出

    func testIdentityChangesClearRedeemsButKeepUnsentOps() throws {
        // 换角色（兑收银员码）
        var db = try makeDB()
        _ = try confirmedRedeem(db, 100)
        try db.recordRedeem(amountFen: Fen(200))
        XCTAssertEqual(try redeemCount(db), 2)
        try db.beginSession(try LocalSession(deviceId: uuid(0x5B1), storeId: DemoSeed.storeId, role: .cashier, tokenRef: "t2",
                                             storeName: "元辉烟酒店", deviceLabel: "小王的手机"))
        XCTAssertEqual(try redeemCount(db), 0, "换身份清投影带上换购")
        XCTAssertNil(try db.lastRecordItem())
        XCTAssertEqual(try db.recoveryPendingCount(), 1, "没传的那笔进恢复队列，不丢")
        XCTAssertEqual(try db.recoveryQueue().first?.ops.map(\.type), [.redeem])

        // 退出
        db = try makeDB()
        try db.recordRedeem(amountFen: Fen(200))
        try db.endSession(logoutPending: true)
        XCTAssertEqual(try redeemCount(db), 0)
        XCTAssertEqual(try db.recoveryPendingCount(), 1)

        // 换 epoch：投影清空，保留的已确认 op 重新待传
        db = try makeDB()
        _ = try confirmedRedeem(db, 100)
        XCTAssertEqual(try db.resetForEpoch(uuid(0xE1)), 1)
        XCTAssertEqual(try redeemCount(db), 0)
        XCTAssertNil(try db.meta(.ledgerCursor))
        XCTAssertEqual(try db.pendingOps().map(\.type), [.redeem], "服务器按 id 幂等，丢了的重新入账")

        // 被踢：这批的结果照记，投影清空
        db = try makeDB()
        try db.recordRedeem(amountFen: Fen(200))
        let engine = SyncEngine(db: db, appBuild: 1) { body in
            var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try self.response(ops: self.ops(body))) as? [String: Any])
            obj["device"] = ["role": "family", "label": "柜台手机", "revoked": true]
            return (200, try JSONSerialization.data(withJSONObject: obj))
        }
        XCTAssertThrowsError(try engine.sync()) { XCTAssertEqual($0 as? SyncError, .revoked(discardOutbox: false)) }
        XCTAssertNil(try db.currentSession())
        XCTAssertEqual(try redeemCount(db), 0)
        XCTAssertEqual(try db.allOutbox().map(\.status), [.applied], "被踢前记的换购直接入账")
    }

    /// 旧会话没传的换购：恢复队列用旧令牌、旧店传，收银员会话下拿到结果就删
    func testRecoveryQueueUploadsRedeemWithOldToken() throws {
        let db = try makeDB()
        let r = try db.recordRedeem(amountFen: Fen(200))
        let tokens = MemoryTokenStore()
        try tokens.save("token-old", ref: "t"); try tokens.save("token-new", ref: "t2")
        try db.beginSession(try LocalSession(deviceId: uuid(0x5B1), storeId: uuid(0x5B), role: .cashier, tokenRef: "t2",
                                             storeName: "别的店", deviceLabel: "小王的手机"))
        let sent = Box<[[String: Any]]>([])
        let up = RecoveryUploader(db: db, tokens: tokens, appBuild: 1) { call in
            guard case .sync(let token, let body) = call else { return (204, Data()) }
            XCTAssertEqual(token, "token-old")
            sent.value += self.ops(body)
            return (200, try self.response(ops: self.ops(body)))
        }
        let report = try up.run()
        XCTAssertEqual(report.resolved, 1); XCTAssertEqual(report.remaining, 0)
        XCTAssertEqual(sent.value.count, 1)
        XCTAssertEqual(sent.value.first?["type"] as? String, "redeem")
        XCTAssertEqual((sent.value.first?["payload"] as? [String: Any])?["redeem_id"] as? String, r.id.uuidString.lowercased())
        XCTAssertTrue(try db.allOutbox().isEmpty, "收银员会话下旧会话的 op 拿到结果就删")
        XCTAssertEqual(try redeemCount(db), 0, "旧店的换购不落进新会话的投影")
    }

    // MARK: op 结果

    /// 离线记三笔，联网时第一次回包丢了（服务器已入账），重发拿到 replayed：三笔各一条，不多不少
    func testThreeOfflineRedeemsLandOnceEachAcrossReplay() throws {
        let db = try makeDB()
        let at = Date().addingTimeInterval(-3 * 86_400)
        let recorded = try [100, 500, 1500].enumerated().map { (i, fen) in
            try db.recordRedeem(amountFen: Fen(Int64(fen)), at: at.addingTimeInterval(Double(i) * 60))
        }
        XCTAssertEqual(try db.syncStatus().pendingCount, 3)
        let server = Box<[String: [String: Any]]>([:]), calls = Box(0), pushed = Box(0)
        let engine = SyncEngine(db: db, appBuild: 1) { body in
            calls.value += 1
            var results: [[String: Any]] = []
            for o in self.ops(body) {
                pushed.value += 1
                let id = o["id"] as! String, p = o["payload"] as! [String: Any], rid = p["redeem_id"] as! String
                var res: [String: Any] = ["id": id, "status": "applied"]
                if server.value[rid] != nil { res["replayed"] = true } else {
                    server.value[rid] = redeemJSON(id: UUID(uuidString: rid)!, op: UUID(uuidString: id)!, amount: int64(p["amount_fen"])!,
                                                   device: self.me, at: o["occurred_at"] as! String, rev: server.value.count + 1)
                }
                results.append(res)
            }
            if calls.value == 1 { throw URLError(.networkConnectionLost) }     // 服务器处理了，回包没到
            var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try self.response(ops: [], redeems: Array(server.value.values))) as? [String: Any])
            obj["results"] = results
            return (200, try JSONSerialization.data(withJSONObject: obj))
        }
        XCTAssertThrowsError(try engine.sync())
        XCTAssertEqual(try db.syncStatus().pendingCount, 3, "没拿到结果：三笔都还待传")
        XCTAssertEqual(try redeemCount(db), 3)
        try engine.sync()
        try engine.sync()
        XCTAssertEqual(pushed.value, 6, "只重发了一轮，确认后不再发")
        XCTAssertEqual(try db.syncStatus().pendingCount, 0)
        XCTAssertEqual(try redeemCount(db), 3, "各一条")
        XCTAssertEqual(try redeemCount(db, "rev IS NULL"), 0, "本机行换成了服务器行")
        let day = LocalDB.shanghaiDay(at)
        XCTAssertEqual(Set(try db.redeems(on: day).map(\.id)), Set(recorded.map(\.id)))
        XCTAssertEqual(try db.redeemOpenTotalFen(on: day), 2100)
        XCTAssertEqual(try db.ledgerDays().first { $0.day == day }, LedgerDay(day: day, count: 3, saleFen: 2100))
        XCTAssertEqual(try db.rejectedUnseenCount(), 0)
    }

    /// 被拒（invalid、id_conflict）：行留着标「没记上」，合计和 07c 不算它，不再重发，首页提示；outbox 清掉后仍认得出
    func testRejectedRedeemMarkedNotCountedNotRetried() throws {
        for code in ["invalid", "id_conflict"] {
            let db = try makeDB()
            let at = Date().addingTimeInterval(-3 * 86_400), day = LocalDB.shanghaiDay(at)
            let r = try db.recordRedeem(amountFen: Fen(800), at: at)
            XCTAssertEqual(try db.ledgerDays().first { $0.day == day }?.saleFen, 800)
            let pushed = Box(0)
            let e = SyncEngine(db: db, appBuild: 1) { body in
                pushed.value += self.ops(body).count
                return (200, try self.response(ops: self.ops(body), status: "rejected", code: code))
            }
            try e.sync(); try e.sync()
            XCTAssertEqual(pushed.value, 1, "\(code) 被拒的不再重发")
            XCTAssertEqual(try db.allOutbox().map(\.rejectCode), [code])
            XCTAssertEqual(try db.syncStatus().pendingCount, 0)
            XCTAssertEqual(try db.rejectedUnseenCount(), 1, "首页「1 笔没记上」")
            let item = try XCTUnwrap(try db.recordItems(on: day).first)
            XCTAssertEqual(item.id, r.id.uuidString); XCTAssertTrue(item.rejected, "卡片标「没记上」")
            XCTAssertNil(try db.ledgerDays().first { $0.day == day }, "07c 不算它")
            XCTAssertEqual(try db.redeemOpenTotalFen(on: day), 0)
            XCTAssertFalse(try db.canVoid(item), "没记上的不用撤")
            XCTAssertInvalid(try db.void(.redeem(r.id)))
            XCTAssertEqual(try db.purgeConfirmed(now: Date().addingTimeInterval(20 * 86_400)), 1)
            XCTAssertEqual(try db.recordItems(on: day).first?.rejected, true, "outbox 清掉后靠行上的标记认")
        }
    }

    /// 撤换购的 void 被拒（比如收银员隔天才传上去）：撤销标记和临时冲销行退掉，服务器上这笔没撤，还能再撤
    func testRejectedVoidOfRedeemRestoresOriginal() throws {
        let db = try makeDB()
        let r = try confirmedRedeem(db, 800)
        guard case .voided = try db.void(.redeem(r.id)) else { return XCTFail() }
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(Date())), 0)
        let b = try XCTUnwrap(try db.nextPushBatch())
        XCTAssertEqual(b.items.map(\.type), [.void])
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b, appBuild: 1)), status: "rejected",
                                                       code: "forbidden")), sent: b)
        XCTAssertEqual(try redeemCount(db), 1, "临时冲销行删掉")
        let back = try XCTUnwrap(try db.redeems(on: LocalDB.shanghaiDay(Date())).first)
        XCTAssertFalse(back.voided); XCTAssertFalse(back.rejected, "被拒的是撤销，不是这笔换购")
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(Date())), 800)
        XCTAssertTrue(try db.canVoid(back))
        XCTAssertEqual(try db.rejectedUnseenCount(), 1)
    }

    /// 撤销被确认：本机临时冲销行按 op_id 换成服务器的那一行（id 是服务器派生的），不多算一次
    func testAppliedVoidReplacesLocalReversalWithServerRow() throws {
        let db = try makeDB()
        let at = Date().addingTimeInterval(-4 * 86_400), undoAt = at.addingTimeInterval(86_400)
        let r = try confirmedRedeem(db, 800, at: at)
        let voidOp = uuid(0x7F2), derived = uuid(0x7D1)
        try db.void(.redeem(r.id), opId: voidOp, at: undoAt)
        let before = try db.ledgerDays()
        let b = try XCTUnwrap(try db.nextPushBatch())
        let ts = Op.formatTimestamp(undoAt)
        // 流水流还有后页：这一页靠 op_id 认，不靠「拉到底」那一步兜底
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b, appBuild: 1)), moreLedger: true, redeems: [
            redeemJSON(id: derived, op: voidOp, amount: -800, device: me, at: ts, rev: 6, reverses: r.id),
            try serverRedeem(db, r.id, rev: 7, voidedAt: ts)])), sent: b)
        XCTAssertEqual(try redeemCount(db), 2)
        XCTAssertEqual(try redeemCount(db, "rev IS NULL"), 0)
        XCTAssertEqual(try redeemCount(db, "id = '\(derived.uuidString)' AND reverses_id = '\(r.id.uuidString)'"), 1)
        XCTAssertEqual(try db.ledgerDays(), before, "确认前后 07c 的数一样：记的那天 +8.00，撤的那天 −8.00")
        XCTAssertEqual(before.map(\.saleFen), [-800, 800]); XCTAssertEqual(before.map(\.count), [0, 1])
        XCTAssertEqual(try db.void(.redeem(r.id)), .alreadyVoided)
    }

    /// 两台手机撤同一笔，另一台先撤成：本机的 void 也回 applied，但服务器没为它派生冲销行。流水流拉到底时删掉本机的临时行；
    /// 没拉到底之前留着，outbox 那条也不能被 14 天清理带走
    func testVoidAppliedAfterOtherPhoneVoidedFirst() throws {
        let db = try makeDB()
        let at = Date().addingTimeInterval(-4 * 86_400)
        let r = try confirmedRedeem(db, 800, at: at)
        try db.void(.redeem(r.id), at: at.addingTimeInterval(60))
        let b = try XCTUnwrap(try db.nextPushBatch())
        let ts = Op.formatTimestamp(at.addingTimeInterval(30))
        let theirs = [redeemJSON(id: uuid(0x7D2), op: uuid(0x7F3), amount: -800, device: otherPhone, at: ts, rev: 6, reverses: r.id),
                      try serverRedeem(db, r.id, rev: 7, voidedAt: ts)]
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b, appBuild: 1)), moreLedger: true)), sent: b)
        XCTAssertEqual(try redeemCount(db, "rev IS NULL"), 1, "流水流没拉到底：临时行先留着")
        XCTAssertEqual(try db.purgeConfirmed(now: Date().addingTimeInterval(20 * 86_400)), 1, "只清了那条 redeem，void 留着认残留行")
        XCTAssertEqual(try db.allOutbox().map(\.type), [.void])
        try db.applySyncResponse(try page(try response(ops: [], redeems: theirs)), sent: nil)
        XCTAssertEqual(try redeemCount(db, "rev IS NULL"), 0, "拉到底：服务器没派生的临时行删掉")
        XCTAssertEqual(try redeemCount(db), 2)
        XCTAssertEqual(try db.writer.read { try Int64.fetchOne($0, sql: "SELECT SUM(amount_fen) FROM redeem") }, 0, "只冲销一次")
        XCTAssertEqual(try db.redeems(on: LocalDB.shanghaiDay(at)).map(\.voided), [true])
    }

    /// 换购的确认请求在途时撤销：旧响应带回「没撤」的原行不能冲掉本机的撤销（否则同一笔能撤两次）
    func testInFlightRedeemVoidSurvivesStaleRow() throws {
        let db = try makeDB()
        let r = try db.recordRedeem(amountFen: Fen(800))
        let b = try XCTUnwrap(try db.nextPushBatch())
        let stale = try serverRedeem(db, r.id, rev: 5)
        guard case .voided = try db.void(.redeem(r.id)) else { return XCTFail() }     // 请求在途时撤销
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b, appBuild: 1)), redeems: [stale])), sent: b)
        XCTAssertEqual(try redeemCount(db, "id = '\(r.id.uuidString)' AND voided_at IS NOT NULL AND rev = 5"), 1, "本机在途撤销优先")
        XCTAssertEqual(try db.void(.redeem(r.id)), .alreadyVoided, "不能再撤一次")
        XCTAssertEqual(try db.pendingOps().map(\.type), [.void])
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(Date())), 0)
    }

    // MARK: 升 v6 后流水流重拉

    /// v6 清掉 ledger 游标重拉一遍：已确认的流水和批次头按 id 覆盖，不重复；本机没传的卖出、在途的撤销原样不动；
    /// 顺带把旧版越过去的换购补回来
    func testLedgerRepullFromZeroIsIdempotent() throws {
        let db = try makeDB()
        // 已确认的一笔卖出（服务器行已落库）
        let (confirmed, _) = try sell(db)
        let cond = "batch_id = '\(confirmed.uuidString)'"
        let b1 = try XCTUnwrap(try db.nextPushBatch())
        let serverRows = try serverEntries(db, where: cond, seq: 1)
        let head = try XCTUnwrap(try db.writer.read { try Row.fetchOne($0, sql: "SELECT * FROM sale_batch WHERE id = ?", arguments: [confirmed.uuidString]) })
        let batchJSON: [String: Any] = ["id": confirmed.uuidString.lowercased(), "device_id": me.uuidString.lowercased(),
                                        "list_total_fen": head["list_total_fen"] as Int64, "paid_total_fen": head["paid_total_fen"] as Int64,
                                        "occurred_at": head["occurred_at"] as String, "received_at": head["occurred_at"] as String, "rev": 1]
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b1, appBuild: 1)), cursor: 40,
                                                       batches: [batchJSON], entries: serverRows)), sent: b1)
        // 保质期批次（服务器下发的，不受时间窗限制，重拉时全部再来一遍）：一个开着的，一个已经关了的
        let pid = DemoSeed.id(0x202)
        let lots: [[String: Any]] = [
            ["id": uuid(0x731).uuidString.lowercased(), "product_id": pid.uuidString.lowercased(), "expiry_date": "2027-03-01",
             "qty_in": 24, "qty_left": 20, "snoozed_until": NSNull(), "closed_at": NSNull(), "closed_reason": NSNull(), "handle_ver": 2, "rev": 20],
            ["id": uuid(0x732).uuidString.lowercased(), "product_id": pid.uuidString.lowercased(), "expiry_date": "2026-12-01",
             "qty_in": 24, "qty_left": 0, "snoozed_until": NSNull(), "closed_at": "2026-11-20T10:00:00.000Z", "closed_reason": "sold_out",
             "handle_ver": 3, "rev": 21]]
        let seededLots = try db.count("lot")       // 演示数据自带的批次
        try db.applySyncResponse(try page(try withLots(try response(ops: [], cursor: 40), lots)), sent: nil)
        XCTAssertEqual(try db.count("lot"), seededLots + 1, "开着的落库，关了的不留")
        // 本机还没传的：又一笔卖出、一笔进货，外加对已确认那笔的在途撤销
        _ = try sell(db)
        try db.recordStockIn(try StockInPayload(entryId: UUID(), productId: pid, barcode: "6901035600016", packQty: 1, packCount: 6,
                                                unitCostFen: Fen(350)), name: "青岛啤酒 500ml", unitName: "罐")
        guard case .voided = try db.void(.batch(confirmed)) else { return XCTFail() }
        func snapshot() throws -> [[String]] {
            try db.writer.read { d in
                try ["SELECT * FROM entry ORDER BY id", "SELECT * FROM sale_batch ORDER BY id", "SELECT * FROM outbox ORDER BY seq",
                     "SELECT * FROM outbox_effect ORDER BY op_id, product_id", "SELECT * FROM product_private ORDER BY product_id",
                     "SELECT * FROM lot ORDER BY id"].map { q in
                    try Row.fetchAll(d, sql: q).map { $0.description }
                }
            }
        }
        let before = try snapshot()
        XCTAssertEqual(try db.meta(.ledgerCursor), "40")

        // v6 迁移做的事：清 ledger 游标。然后服务器从头把这条流再发一遍（原行是「没撤」的旧样子），带上旧版越过的换购
        try db.setMeta(.ledgerCursor, nil)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try db.syncRequestBody(nil, appBuild: 1)) as? [String: Any])
        XCTAssertEqual((body["cursors"] as? [String: Int])?["ledger"], 0, "从头拉")
        XCTAssertEqual((body["cursors"] as? [String: Int])?["catalog"], 40, "商品流不重拉")
        let missed = redeemJSON(id: uuid(0x721), amount: 100, device: otherPhone, at: Op.formatTimestamp(Date()), rev: 30)
        for _ in 0..<2 {
            try db.applySyncResponse(try page(try withLots(try response(ops: [], cursor: 40, batches: [batchJSON], entries: serverRows,
                                                                        redeems: [missed]), lots)), sent: nil)
        }
        XCTAssertEqual(try snapshot(), before, "流水、批次头、outbox、库存增减、基线、保质期批次一行没变")
        XCTAssertEqual(try db.count("lot"), seededLots + 1)
        XCTAssertEqual(try db.pendingOps().map(\.type), [.saleBatch, .stockIn, .void], "待传的卖出、进货、撤销原样不动")
        XCTAssertEqual(try db.meta(.ledgerCursor), "40")
        XCTAssertEqual(try redeemCount(db), 1, "越过去的换购补回来了")
        XCTAssertEqual(try db.void(.batch(confirmed)), .alreadyVoided, "在途的撤销没被冲掉")
        XCTAssertEqual(try db.syncStatus().pendingCount, 3)
    }

    /// 给响应塞上保质期批次（`response` 默认不带）
    func withLots(_ data: Data, _ lots: [[String: Any]]) throws -> Data {
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var changes = try XCTUnwrap(obj["changes"] as? [String: Any])
        changes["lots"] = lots
        obj["changes"] = changes
        return try JSONSerialization.data(withJSONObject: obj)
    }

    /// 收银员会话升 v6 后重拉：服务器只发本机最近 2 天的卖出和换购；重拉后本机只有本机 2 天的，待传的卖出、换购、撤销原样不动。
    /// 服务器不该发的（别的手机的换购、进货流水、保质期批次）就算发了也不落库
    func testLedgerRepullFromZeroCashierKeepsOwnTwoDays() throws {
        let db = try LocalDB(writer: try DatabaseQueue(configuration: LocalDB.configuration()), faultHook: nil)
        try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: .cashier, tokenRef: "t",
                                             storeName: "元辉烟酒店", deviceLabel: "小王的手机"))
        try DemoSeed.install(into: db)
        try db.setMeta(.serverEpoch, epoch.uuidString)
        let now = Date(), old = now.addingTimeInterval(-3 * 86_400)
        // 已确认的：今天的一笔卖出、一笔换购；三天前的一笔换购（窗口外，重拉时服务器不再发）
        let (confirmed, _) = try sell(db)
        let r1 = try db.recordRedeem(amountFen: Fen(100), at: now)
        let rOld = try db.recordRedeem(amountFen: Fen(900), at: old)
        let b1 = try XCTUnwrap(try db.nextPushBatch())
        let saleRows = try serverEntries(db, where: "batch_id = '\(confirmed.uuidString)'", seq: 1)
        let head = try XCTUnwrap(try db.writer.read { try Row.fetchOne($0, sql: "SELECT * FROM sale_batch WHERE id = ?", arguments: [confirmed.uuidString]) })
        let batchJSON: [String: Any] = ["id": confirmed.uuidString.lowercased(), "device_id": me.uuidString.lowercased(),
                                        "list_total_fen": head["list_total_fen"] as Int64, "paid_total_fen": head["paid_total_fen"] as Int64,
                                        "occurred_at": head["occurred_at"] as String, "received_at": head["occurred_at"] as String, "rev": 1]
        let own = [try serverRedeem(db, r1.id, rev: 3)]
        try db.applySyncResponse(try page(try response(ops: ops(try db.syncRequestBody(b1, appBuild: 1)), cursor: 40, batches: [batchJSON],
                                                       entries: saleRows, redeems: own + [try serverRedeem(db, rOld.id, rev: 2)])), sent: b1)
        XCTAssertEqual(try db.syncStatus().pendingCount, 0)
        // 待传的：又一笔卖出、一笔换购、对已确认换购的在途撤销
        _ = try sell(db)
        let r2 = try db.recordRedeem(amountFen: Fen(500), at: now)
        guard case .voided = try db.void(.redeem(r1.id), at: now) else { return XCTFail() }
        func snapshot() throws -> [[String]] {
            try db.writer.read { d in
                try ["SELECT * FROM entry ORDER BY id", "SELECT * FROM sale_batch ORDER BY id", "SELECT * FROM outbox ORDER BY seq",
                     "SELECT * FROM outbox_effect ORDER BY op_id, product_id",
                     "SELECT * FROM redeem WHERE id <> '\(rOld.id.uuidString)' ORDER BY id"].map { q in
                    try Row.fetchAll(d, sql: q).map { $0.description }
                }
            }
        }
        let before = try snapshot()

        // v6 清 ledger 游标后重拉：本机今天的卖出和换购（换购原行是「没撤」的旧样子）；外加服务器不该发的三样
        try db.setMeta(.ledgerCursor, nil)
        let at = Op.formatTimestamp(now)
        var foreignStockIn = try XCTUnwrap(saleRows.first)
        foreignStockIn["id"] = uuid(0x741).uuidString.lowercased(); foreignStockIn["type"] = "stock_in"
        foreignStockIn["batch_id"] = NSNull(); foreignStockIn["device_id"] = otherPhone.uuidString.lowercased(); foreignStockIn["seq"] = 9
        let lot: [String: Any] = ["id": uuid(0x742).uuidString.lowercased(), "product_id": DemoSeed.id(0x202).uuidString.lowercased(),
                                  "expiry_date": "2027-03-01", "qty_in": 24, "qty_left": 20, "snoozed_until": NSNull(),
                                  "closed_at": NSNull(), "closed_reason": NSNull(), "handle_ver": 1, "rev": 8]
        for _ in 0..<2 {
            try db.applySyncResponse(try page(try withLots(try response(
                ops: [], cursor: 40, batches: [batchJSON], entries: saleRows + [foreignStockIn],
                redeems: own + [redeemJSON(id: uuid(0x743), amount: 700, device: otherPhone, at: at, rev: 7)]), [lot])), sent: nil)
        }
        try db.trimLedger(now: now)
        XCTAssertEqual(try snapshot(), before, "本机 2 天内的流水、批次头、换购和 outbox 一行没变")
        XCTAssertEqual(try redeemCount(db, "id = '\(rOld.id.uuidString)'"), 0, "窗口外的换购修剪掉，重拉也不会再来")
        XCTAssertEqual(try redeemCount(db, "device_id <> '\(me.uuidString)'"), 0, "别的手机的换购没落库")
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entry WHERE device_id <> ? OR type <> 'sale'", arguments: [self.me.uuidString]) }, 0)
        XCTAssertEqual(try db.count("lot"), 0, "收银员手机没有保质期批次")
        let cutoff = Op.formatTimestamp(now.addingTimeInterval(-2 * 86_400))
        XCTAssertEqual(try redeemCount(db, "occurred_at < '\(cutoff)'"), 0)
        XCTAssertEqual(try db.pendingOps().map(\.type), [.saleBatch, .redeem, .void], "待传的不动")
        XCTAssertEqual(try db.void(.redeem(r1.id)), .alreadyVoided, "在途的撤销没被冲掉")
        XCTAssertEqual(Set(try db.redeems(on: LocalDB.shanghaiDay(now)).map(\.id)), [r1.id, r2.id])
        XCTAssertEqual(try db.redeemOpenTotalFen(on: LocalDB.shanghaiDay(now)), 500)
    }

    // MARK: 被踢设备的撤销暂存

    /// 被踢的手机补传：换购直接入账（applied），撤换购的 void 暂存等家用确认（held，§4.5）。outbox 记成 held、
    /// 会话退役、投影清空；held 已经有服务器结果，不进恢复队列、不再重发
    func testKickedDeviceVoidOfRedeemIsHeldAndNotResent() throws {
        let db = try makeDB()
        let r = try db.recordRedeem(amountFen: Fen(800))
        let voidOp = uuid(0x7F4)
        try db.void(.redeem(r.id), opId: voidOp)
        XCTAssertEqual(try redeemCount(db), 2)
        let pushed = Box<[String]>([])
        let engine = SyncEngine(db: db, appBuild: 1) { body in
            let sent = self.ops(body)
            pushed.value += sent.compactMap { $0["id"] as? String }
            var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try self.response(ops: sent)) as? [String: Any])
            obj["results"] = sent.map { o -> [String: Any] in
                ["id": o["id"]!, "status": (o["type"] as? String) == "void" ? "held" : "applied"]
            }
            obj["device"] = ["role": "family", "label": "柜台手机", "revoked": true]
            return (200, try JSONSerialization.data(withJSONObject: obj))
        }
        XCTAssertThrowsError(try engine.sync()) { XCTAssertEqual($0 as? SyncError, .revoked(discardOutbox: false)) }
        XCTAssertNil(try db.currentSession())
        XCTAssertEqual(try db.signOutReason(), .kickedFamily)
        let out = Dictionary(uniqueKeysWithValues: try db.allOutbox().map { ($0.type, $0.status) })
        XCTAssertEqual(out, [.redeem: .applied, .void: .held])
        XCTAssertEqual(try redeemCount(db), 0, "投影清空")
        XCTAssertEqual(try db.recoveryPendingCount(), 0, "held 已经有结果，不算待传")
        XCTAssertEqual(try db.pendingTally().total, 0)

        // 之后的恢复上传：没有可发的，一个同步请求都不发
        let tokens = MemoryTokenStore(); try tokens.save("token-old", ref: "t")
        let calls = Box(0)
        let report = try RecoveryUploader(db: db, tokens: tokens, appBuild: 1) { call in
            if case .sync = call { calls.value += 1 }
            return (204, Data())
        }.run()
        XCTAssertEqual(calls.value, 0, "held 的不重发")
        XCTAssertEqual(report.resolved, 0)
        XCTAssertEqual(pushed.value.filter { $0 == voidOp.uuidString.lowercased() }.count, 1, "void 只发过一次")
        XCTAssertEqual(try db.allOutbox().first { $0.type == .void }?.status, .held)
    }
}
