import Foundation
import GRDB
import XCTest
@testable import ShopCore

/// PR #36 新加的本机表（v3-sync 的 product_remap、v4 的 barcode_pending / effect_hold）：main 上的老版本（迁移到 v2-records）
/// 已有本地库升上来，迁移要能跑、老数据不丢、新表能用。老库这样造：用当前代码记好账，再退回 v2-records 的结构，
/// 并和一个只迁到 v2-records 的空库比对表结构完全一致（证明就是老版本的库）。
final class MigrationTests: XCTestCase {
    func schema(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name")
    }

    func testUpgradeFromV2RecordsKeepsDataAndNewTablesWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yh-mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("local.sqlite").path
        let me = uuid(0x5A1)
        // 1. 老版本里的库：登录、铺货、卖一笔（待传）、再卖一笔并确认
        do {
            let db = try LocalDB(path: path)
            try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: .family, tokenRef: "t",
                                                 storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
            try DemoSeed.install(into: db)
            for _ in 0..<2 {
                var b = Basket()
                try b.add(try XCTUnwrap(try db.lookup(barcode: "6901035600016")))
                try db.recordSale(b, at: Date())
            }
            let first = try XCTUnwrap(try db.pendingOps().first)
            try db.recordResults([try OpResult(id: first.id, status: .applied, code: nil, raw: nil)], storeId: DemoSeed.storeId)
        }
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: """
                DROP TABLE effect_hold; DROP TABLE barcode_pending; DROP TABLE product_remap;
                ALTER TABLE session DROP COLUMN epoch; ALTER TABLE session DROP COLUMN logout_pending;
                ALTER TABLE session DROP COLUMN revoked; ALTER TABLE session DROP COLUMN logged_out;
                DROP TABLE redeem;
                DELETE FROM grdb_migrations WHERE identifier IN ('v3-sync', 'v4-sync-pending-barcode', 'v5-identity', 'v6-redeem');
                """)
        }
        let v2 = try DatabaseQueue()
        var m = LocalSchema.migrator()
        try m.migrate(v2, upTo: "v2-records")
        XCTAssertEqual(try old.read(schema), try v2.read(schema), "退回后就是 v2-records 的库")
        let before = try old.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entry")!, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox")!,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM barcode")!)
        }
        try old.close()

        // 2. 新版本打开：迁移跑完，老数据都在，外键检查干净
        let db = try LocalDB(path: path)
        let after = try db.writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entry")!, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox")!,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM barcode")!)
        }
        XCTAssertTrue(before == after, "老数据不丢")
        XCTAssertTrue(try db.writer.read { try LocalSchema.migrator().hasCompletedMigrations($0) })
        XCTAssertEqual(try db.writer.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.count, 0)
        XCTAssertEqual(try db.syncStatus().pendingCount, 1, "待传的那笔还在")
        let pid = try XCTUnwrap(try db.lookup(barcode: "6901035600016")).product.id
        let shown = try XCTUnwrap(try db.displayStock(pid))

        // 3. 新表能用：确认待传那笔、商品流还有后页（effect_hold）；条码先于商品到（barcode_pending）
        let late = UUID()
        let pending = try XCTUnwrap(try db.nextPushBatch())
        let json: [String: Any] = [
            "results": [["id": pending.items[0].id.uuidString.lowercased(), "status": "applied"]],
            "changes": ["products": [], "barcodes": [["barcode": "6999000000001", "product_id": late.uuidString.lowercased(), "pack_qty": 1,
                                                      "unit_name": "瓶", "pack_price_fen": NSNull(), "rev": 1]],
                        "removed": [], "entries": [], "batches": [], "lots": []],
            "cursors": ["catalog": 5, "ledger": 5], "has_more": ["catalog": true, "ledger": false], "total_products": 312,
            "server_time": "2026-11-22T10:00:00.000Z", "epoch": UUID().uuidString.lowercased(), "min_build": 0,
            "device": ["role": "family", "label": "柜台手机", "revoked": false], "store": ["name": "元辉烟酒店"]]
        try db.applySyncResponse(try SyncResponse.decode(try JSONSerialization.data(withJSONObject: json)), sent: pending)
        XCTAssertEqual(try db.syncStatus().pendingCount, 0)
        XCTAssertEqual(try db.displayStock(pid)?.qty, shown.qty, "确认后基线没到，增减留着（effect_hold）")
        XCTAssertEqual(try db.count("effect_hold"), 1)
        XCTAssertEqual(try db.count("barcode_pending"), 1)
        XCTAssertNil(try db.lookup(barcode: "6999000000001"))
    }

    /// H10：v5（0.1.0 的库）升 v6。现有数据一行不丢；`ledger` 游标清掉（重拉一遍把旧版越过的换购补回来），`catalog` 游标、
    /// epoch 不动；`redeem` 表能用；再打开不再清游标（迁移只跑一次）。老库这样造：当前代码记好账，退回 v5 的结构，
    /// 并和只迁到 v5-identity 的空库比对表结构完全一致。
    func testUpgradeFromV5AddsRedeemAndClearsOnlyLedgerCursor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yh-mig6-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("local.sqlite").path
        let me = uuid(0x5A1), epoch = uuid(0xE0)
        let tables = ["session", "meta", "product", "product_private", "barcode", "sale_batch", "entry", "lot", "outbox",
                      "outbox_effect", "device_label", "product_remap", "barcode_pending", "effect_hold"]
        func dump(_ w: any DatabaseWriter) throws -> [String: [String]] {
            try w.read { db in
                var out: [String: [String]] = [:]
                for t in tables {
                    let skip = t == "meta" ? "WHERE key <> 'cursor.ledger'" : ""
                    out[t] = try Row.fetchAll(db, sql: "SELECT * FROM \(t) \(skip) ORDER BY 1").map(\.description)
                }
                return out
            }
        }
        // 1. 0.1.0 里的库：登录、铺货、卖两笔（一笔确认、一笔待传）、撤一笔（在途）、进货、同步过（两条游标都走到 77）
        do {
            let db = try LocalDB(path: path)
            try db.beginSession(try LocalSession(deviceId: me, storeId: DemoSeed.storeId, role: .family, tokenRef: "t",
                                                 storeName: "元辉烟酒店", deviceLabel: "柜台手机"))
            try DemoSeed.install(into: db)
            var batches: [UUID] = []
            for _ in 0..<2 {
                var b = Basket()
                try b.add(try XCTUnwrap(try db.lookup(barcode: "6901035600016")))
                let id = UUID(); batches.append(id)
                try db.recordSale(b, batchId: id, at: Date())
            }
            let first = try XCTUnwrap(try db.pendingOps().first)
            try db.recordResults([try OpResult(id: first.id, status: .applied, code: nil, raw: nil)], storeId: DemoSeed.storeId)
            try db.void(.batch(batches[1]))
            try db.setDeviceLabels([uuid(0x5A2): "小王的手机"])
            for (k, v) in [(MetaKey.catalogCursor, "77"), (.ledgerCursor, "77"), (.serverEpoch, epoch.uuidString.lowercased()), (.catalogDone, "1")] {
                try db.setMeta(k, v)
            }
        }
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: "DROP TABLE redeem; DELETE FROM grdb_migrations WHERE identifier = 'v6-redeem';")
        }
        let v5 = try DatabaseQueue()
        var m = LocalSchema.migrator()
        try m.migrate(v5, upTo: "v5-identity")
        XCTAssertEqual(try old.read(schema), try v5.read(schema), "退回后就是 v5-identity 的库")
        let before = try dump(old)
        XCTAssertGreaterThan(before["entry"]!.count, 2); XCTAssertEqual(before["outbox"]!.count, 3)
        XCTAssertEqual(try old.read { try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = 'cursor.ledger'") }, "77")
        try old.close()

        // 2. 新版本打开
        do {
            let db = try LocalDB(path: path)
            XCTAssertTrue(try dump(db.writer) == before, "现有数据一行不丢、一列没变")
            XCTAssertNil(try db.meta(.ledgerCursor), "ledger 游标已清，下次同步从头拉")
            XCTAssertEqual(try db.meta(.catalogCursor), "77", "catalog 游标没动")
            XCTAssertEqual(try db.meta(.serverEpoch), epoch.uuidString.lowercased())
            XCTAssertEqual(try db.meta(.catalogDone), "1", "不用重新等首次同步")
            XCTAssertTrue(try db.writer.read { try LocalSchema.migrator().hasCompletedMigrations($0) })
            XCTAssertEqual(try db.writer.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.count, 0)
            XCTAssertEqual(try db.syncStatus().pendingCount, 2, "待传的卖出和撤销还在")
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try db.syncRequestBody(nil, appBuild: 1)) as? [String: Any])
            XCTAssertEqual(body["cursors"] as? [String: Int], ["catalog": 77, "ledger": 0])
            // 新表能用：记一笔换购，同步把游标推到 90
            try db.recordRedeem(amountFen: Fen(100))
            XCTAssertEqual(try db.count("redeem"), 1)
            try db.setMeta(.ledgerCursor, "90")
        }
        // 3. 再打开：迁移不再跑，游标和换购都在
        for _ in 0..<2 {
            let db = try LocalDB(path: path)
            XCTAssertEqual(try db.meta(.ledgerCursor), "90", "第二次打开不再清游标")
            XCTAssertEqual(try db.count("redeem"), 1)
            XCTAssertEqual(try db.syncStatus().pendingCount, 3)
        }
        // 全新的库：一路迁到 v6，没有游标可清
        let fresh = try LocalDB.inMemory()
        XCTAssertEqual(try fresh.count("redeem"), 0)
        XCTAssertNil(try fresh.meta(.ledgerCursor))
    }
}
