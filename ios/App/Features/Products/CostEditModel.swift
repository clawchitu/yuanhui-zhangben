import Foundation
import ShopCore

/// 22「平均进价」下面的「进价记错了？点这里改」（§14 H11，黄总 12/6）：改最近一次带进价的进货 / 期初的单价。
/// 手机不算成本：只把新单价交给服务器（`reprice`），平均进价、货值、补记都是服务器算好下发的。
/// **必须联网**：先传完本机的账（`drain`），读本机基线里的目标行，和人看到的还是同一行、同一个账面版本才交；
/// 变了就换成新的给人重新看，不交。没连上、不知道成没成时，下一次点「确定改」原样重交同一个 op（服务器按 id 幂等）。
@MainActor @Observable
final class CostEditModel {
    enum Phase: Equatable {
        case editing
        case submitting
        /// 改好了：现在的平均进价（服务器下发的）；`held` = 这台手机被退出过，要等家里的手机确认
        case done(averageCost: String?, held: Bool)
    }

    let db: LocalDB
    let product: Product
    let backend: ReviewBackend?
    private(set) var target: RepriceTarget
    var cost = YuanInput() { didSet { error = nil; zeroAsk = false; zeroConfirmed = false } }
    private(set) var phase: Phase = .editing
    private(set) var error: String?
    /// 新进价填了 0：再问一句
    private(set) var zeroAsk = false
    private var zeroConfirmed = false
    /// 等人点「确定改」
    var asking: Ask?
    struct Ask: Identifiable, Equatable { let fen: Int64; var id: Int64 { fen } }
    /// 交过但不知道成没成的那个 op（和它的新单价）：同一个价再点就原样重交
    private var unsure: (op: Op, fen: Int64)?
    /// 「现在」（判 35 天、op 的时间）：夹具里是稿子上的时间
    let now: @Sendable () -> Date

    init(db: LocalDB, product: Product, target: RepriceTarget, backend: ReviewBackend?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.db = db; self.product = product; self.target = target; self.backend = backend; self.now = now
    }

    // MARK: 文案

    /// 单价是每什么的：整箱进的按当时录的单位（箱），否则按基本单位
    var perUnit: String { Self.perUnit(target, base: product.baseUnit) }
    var oldCostText: String { Money.yuanString(Int(target.unitCostFen.raw)) }
    /// 「11月25日 进的货 · 5 箱（共 120 罐）」/「11月21日 登记的进价」
    var summary: String { Self.summary(target, base: product.baseUnit) }
    /// 22 上入口下面的小字：「最近一次进货：11月25日，5 箱，每箱 ¥58.00」
    static func entryLine(_ t: RepriceTarget, base: String) -> String {
        let price = "每\(perUnit(t, base: base)) ¥\(Money.yuanString(Int(t.unitCostFen.raw)))"
        switch t.kind {
        case .stockIn: return "最近一次进货：\(day(t.firstDay))，\(quantity(t, base: base))，\(price)"
        case .opening: return "最近一次登记进价：\(day(t.firstDay))，\(price)"
        }
    }

    static func summary(_ t: RepriceTarget, base: String) -> String {
        switch t.kind {
        case .stockIn:
            let whole = (t.packQty ?? 1) > 1 ? "（共 \(t.qtyDelta) \(base)）" : ""
            return "\(day(t.firstDay)) 进的货 · \(quantity(t, base: base))\(whole)"
        case .opening: return "\(day(t.firstDay)) 登记的进价"
        }
    }

    static func perUnit(_ t: RepriceTarget, base: String) -> String {
        if t.kind == .stockIn, (t.packQty ?? 1) > 1, let u = t.unitName, !u.isEmpty { return u }
        return base
    }

    static func quantity(_ t: RepriceTarget, base: String) -> String { "\(t.packCount ?? t.qtyDelta) \(perUnit(t, base: base))" }

    /// 「2026-11-25」→「11月25日」
    static func day(_ ymd: String) -> String {
        let p = ymd.split(separator: "-").compactMap { Int($0) }
        return p.count == 3 ? "\(p[1])月\(p[2])日" : ymd
    }

    /// 改不了的那两种，22 上不给入口，写一句为什么
    static func blockedLine(_ b: RepriceTarget.Blocked) -> String {
        switch b {
        case .tooOld: "最近 35 天没进过货，进价改不了"
        case .lateCompensated: "最近这次进货是盘点以后才传上来的，进价改不了"
        }
    }

    /// 新价和原来差得很多（≥ 3 倍或 ≤ 三分之一）：确认框多一行提醒
    static func farOff(old: Int64, new: Int64) -> Bool {
        guard old > 0 else { return false }
        return new >= old * 3 || new * 3 <= old
    }

    var askFarOff: Bool { asking.map { Self.farOff(old: target.unitCostFen.raw, new: $0.fen) } ?? false }

    // MARK: 动作

    /// 「改成这个价」：只检查，过了弹确认框。`offline` 时不发任何请求
    func tapSave(offline: Bool) {
        guard phase == .editing else { return }
        error = nil
        guard let c = cost.fen else { error = "先填每\(perUnit)应该是多少钱"; return }
        guard c <= Limits.maxFen else { error = "进价最多 ¥\(Money.yuanString(Int(Limits.maxFen)))"; return }
        guard c != target.unitCostFen.raw else { error = "和原来记的一样，价钱没变"; return }
        if target.kind == .stockIn, let n = target.packCount, (try? Limits.lineAmount(unitFen: c, packCount: n)) == nil {
            error = "这次进货一共的钱超过上限了，看看是不是多打了一位"; return
        }
        guard backend != nil, !offline else { error = "要联网才能改进价，连上网再点"; return }
        if c == 0, !zeroConfirmed { zeroAsk = true; return }
        asking = Ask(fen: c)
    }

    func acceptZero(offline: Bool) { zeroConfirmed = true; zeroAsk = false; tapSave(offline: offline) }
    func cancelZero() { zeroAsk = false }
    func cancelAsk() { asking = nil }

    /// 确认框的「确定改」
    func confirm() async {
        guard phase == .editing, let ask = asking, let backend else { return }
        asking = nil
        phase = .submitting
        let db = db, expected = target, at = now(), pid = product.id
        var resume = false
        var sent = false
        do {
            // 先把本机的账传完、拉到底；之后本机的基线就是服务器现在的
            try await backend.drain()
            resume = true
            let op: Op
            if let u = unsure, u.fen == ask.fen {
                op = u.op
            } else {
                unsure = nil
                let prepared = try await Task.detached { try db.repriceOp(expected: expected, unitCostFen: Fen(ask.fen), at: at) }.value
                switch prepared {
                case .submit(let o): op = o
                case .changed, .gone:
                    await backend.finish()
                    await changed(pid)
                    return
                }
            }
            resume = false
            unsure = (op, ask.fen)
            sent = true
            let outcome = try await backend.submit(op)
            unsure = nil
            switch outcome {
            case .applied: phase = .done(averageCost: await Self.average(db, pid), held: false)
            case .held: phase = .done(averageCost: nil, held: true)
            case .stale: await changed(pid)
            case .rejected(let code, let reason):
                phase = .editing
                let why = RepriceRejection(reason: reason)
                error = Self.rejectMessage(code, why)
                if code == "invalid", why.shouldReload {
                    let before = target.entryId
                    await reloadTarget(pid)
                    // 重读还是同一行：服务器上最近那次进货手机上没有（时间太早，不在本地的 35 天里），再点也一样
                    if why == .notLatest, target.entryId == before, error == Self.rejectMessage(code, why) {
                        error = "这个商品最近一次进货太早了，手机上看不到，进价改不了"
                    }
                }
            }
        } catch OnlineSubmitError.outboxNotDrained {
            phase = .editing; error = "还有账没传上去，等传完再改（看看网）"
        } catch OnlineSubmitError.deletePending {
            unsure = nil; phase = .editing; error = "账号在注销中，不能记账"
        } catch OnlineSubmitError.resynced {
            unsure = nil; phase = .editing; error = "刚跟服务器重新对了一次账，看一眼再点「改成这个价」"
            await reloadTarget(pid)
        } catch let e as ShopCoreError {
            unsure = nil; phase = .editing; error = EditProductModel.describe(e)
        } catch {
            // 还没交出去（传本机的账那一步就断了）：什么都没改；交出去了没等到回话：不知道，同一个价再点是原样重交
            phase = .editing; self.error = sent ? "没连上，不知道改没改上。连上网再点一次" : "没连上，还没改。连上网再点一次"
        }
        if resume { await backend.finish() }
    }

    /// 账变了（别的手机又进了货、卖了货、撤销了）：换成现在的「最近一次」让人重新看，不交
    private func changed(_ pid: UUID) async {
        phase = .editing
        await reloadTarget(pid)
        if error == nil { error = "刚才别的手机又记了账。看一眼上面这次进货对不对，没错再点一次" }
    }

    private func reloadTarget(_ pid: UUID) async {
        let db = db, at = now()
        let t = await Task.detached { try? db.repriceTarget(pid, now: at) }.value
        if let t, t.blocked == nil { target = t } else {
            error = t?.blocked.map(Self.blockedLine) ?? "这个商品现在没有能改的进货了，回去看看"
        }
    }

    nonisolated private static func average(_ db: LocalDB, _ pid: UUID) async -> String? {
        await Task.detached {
            guard let v = try? db.productDetail(pid)?.private, v.costKnown, let u = try? v.unitCost() else { return nil }
            return Money.yuanString(Int(u.raw))
        }.value
    }

    static func rejectMessage(_ code: String?, _ why: RepriceRejection) -> String {
        if code == "forbidden" { return "这台手机不能改进价" }
        guard code == "invalid" else { return "服务器没收（\(code ?? "原因不明")），回头再试" }
        switch why {
        case .notLatest: return "这之后又进过货了，只能改最近那一次。回去重新点进来看看"
        case .targetVoided, .noTarget: return "这次进货已经撤销或者改过了，回去重新点进来看看"
        case .tooOld: return blockedLine(.tooOld)
        case .lateCompensated: return blockedLine(.lateCompensated)
        case .samePrice: return "和原来记的一样，价钱没变"
        case .overLimit: return "钱数超过上限了，看看是不是多打了一位"
        case .noProduct: return "这个商品不在了"
        case .idTaken, .other: return "服务器没收，再点一次试试"
        }
    }
}

#if DEBUG
extension ReviewBackend {
    /// `lost`：第一次服务器其实收了、应答丢了（抛网络错）；再交时**同一个 op id** 才回成功（幂等重放），换了 id 就拒 `not_latest`
    /// （真服务器上原行已被取代，新 op 会被这样拒）——证明「不知道成没成」之后是原样重交。
    /// UI 测试的假通道（`-uiRepriceOutcome applied|stale|notLatest|lost`）：不连服务器。`applied` 像服务器的拉取那样带回按新价的新行和商品
    /// （假服务器按「只进过这一次、一个没卖」算：平均进价 = 新单价 ÷ 每件个数）；`stale` 第一次回账面变了、再点成功
    static func repriceFixture(outcome: String, db: LocalDB) -> ReviewBackend {
        final class Count: @unchecked Sendable { var n = 0; var first: UUID? }
        let count = Count()
        return ReviewBackend(
            drain: {},
            submit: { op in
                count.n += 1
                guard let p = op.payload as? RepricePayload else { return .rejected(code: "invalid") }
                if outcome == "notLatest" { return .rejected(code: "invalid", reason: "not_latest") }
                if outcome == "stale", count.n == 1 { return .stale(stockQty: 0, stockVer: p.baseVer) }
                if outcome == "lost" {
                    if count.n == 1 {
                        count.first = op.id
                        try await Task.detached { try Self.markRepriced(db, p, seq: 9_000_001) }.value
                        throw URLError(.networkConnectionLost)
                    }
                    return op.id == count.first ? .applied : .rejected(code: "invalid", reason: "not_latest")
                }
                try await Task.detached { try Self.markRepriced(db, p, seq: 9_000_000 + count.n) }.value
                return .applied
            })
    }

    nonisolated private static func markRepriced(_ db: LocalDB, _ p: RepricePayload, seq: Int) throws {
        guard let prod = try db.product(p.productId), let v = try db.productDetail(p.productId)?.private,
              let t = try db.repriceTarget(p.productId) else { return }
        let per = max(1, t.packQty ?? 1)
        let unit = p.unitCostFen.raw / per
        let product: [String: Any] = [
            "id": prod.id.uuidString.lowercased(), "name": prod.name, "base_unit": prod.baseUnit, "price_fen": prod.priceFen.raw,
            "needs_review": prod.needsReview, "track_expiry": prod.trackExpiry, "image_ver": prod.imageVer, "archived": prod.archived, "rev": 1,
            "private": ["stock_qty": v.stockQty, "stock_value_fen": max(0, v.stockQty) * unit, "last_cost_fen": unit, "cost_known": true,
                        "stock_ver": p.baseVer + 1, "low_at": v.lowAt.map { $0 as Any } ?? NSNull(), "expiry_warn_days": v.expiryWarnDays,
                        "shelf_life_months": v.shelfLifeMonths.map { $0 as Any } ?? NSNull()] as [String: Any]]
        let total = (t.packCount ?? 0) * p.unitCostFen.raw
        let entry: [String: Any] = [
            "id": p.entryId.uuidString.lowercased(), "seq": seq, "op_id": UUID().uuidString.lowercased(), "batch_id": NSNull(),
            "type": t.kind.rawValue, "reverses_entry_id": NSNull(), "product_id": prod.id.uuidString.lowercased(), "name_snapshot": prod.name,
            "unit_name": t.unitName.map { $0 as Any } ?? NSNull(), "pack_qty": t.packQty.map { $0 as Any } ?? NSNull(),
            "pack_count": t.packCount.map { $0 as Any } ?? NSNull(), "qty_delta": t.qtyDelta, "amount_fen": total, "list_amount_fen": total,
            "cogs_fen": 0, "value_delta_fen": total, "unit_cost_fen": p.unitCostFen.raw,
            "device_id": (try db.currentSession()?.deviceId ?? UUID()).uuidString.lowercased(), "occurred_at": Op.formatTimestamp(Date()),
            "voided_at": NSNull(), "rev": seq,
            "flags": ["reprice": ["of": t.entryId.uuidString.lowercased(), "origin": t.entryId.uuidString.lowercased(),
                                  "old_unit_cost_fen": t.unitCostFen.raw, "first_occurred_at": t.firstOccurredAt]]]
        let cur = try db.meta(.catalogCursor).flatMap { Int($0) } ?? 0
        let led = try db.meta(.ledgerCursor).flatMap { Int($0) } ?? 0
        let obj: [String: Any] = [
            "results": [], "changes": ["products": [product], "barcodes": [], "removed": [], "entries": [entry], "batches": [], "lots": []],
            "cursors": ["catalog": cur, "ledger": led], "has_more": ["catalog": false, "ledger": false], "total_products": 0,
            "server_time": Op.formatTimestamp(Date()), "epoch": (try db.meta(.serverEpoch)) ?? UUID().uuidString, "min_build": 0,
            "device": ["role": "family", "label": "测试", "revoked": false], "store": ["name": "测试"]]
        try db.applySyncResponse(try SyncResponse.decode(try JSONSerialization.data(withJSONObject: obj)), sent: nil)
    }
}
#endif
