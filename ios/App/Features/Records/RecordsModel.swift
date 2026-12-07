import Foundation
import Observation
import ShopCore

/// 记的账（07a / 07b / 07c）和撤销（08）的状态。数全部来自本地库（S20）。
@MainActor @Observable
final class RecordsModel {
    enum Tab: String, CaseIterable, Hashable { case today, yesterday, earlier }

    let db: LocalDB
    /// 收银员版式：只有「我今天记的」，没有日期切换（07b）
    let cashier: Bool
    private let clock: () -> Date

    var tab: Tab = .today { didSet { if tab != oldValue { openDay = nil; reload() } } }
    /// 07c 里点开的那一天
    var openDay: CalendarDate? { didSet { if openDay != oldValue { reload() } } }
    /// 这一天的列表：流水卡和换购按时间混排，新的在前（H10）
    private(set) var items: [RecordItem] = []
    /// 只要流水卡的那几张（不含换购）
    var cards: [RecordCard] { items.compactMap { if case .card(let c) = $0 { c } else { nil } } }
    private(set) var days: [LedgerDay] = []
    /// 07c 一次显示几天（「再往前 7 天」）
    private(set) var shownDays = 7
    /// 08 正在撤的这张卡
    var undoCard: RecordCard?
    /// 08 正在撤的这笔换购（单笔样式）
    var undoRedeem: RedeemRecord?
    private(set) var notice: String?
    private(set) var pendingCount = 0
    var onChange: (() -> Void)?

    init(db: LocalDB, cashier: Bool, clock: @escaping () -> Date) {
        self.db = db
        self.cashier = cashier
        self.clock = clock
        reload()
    }

    var now: Date { clock() }

    /// 正在看的那一天
    var day: CalendarDate {
        let today = LocalDB.shanghaiDay(now)
        if cashier { return today }
        switch tab {
        case .today: return today
        case .yesterday: return LocalDB.shanghaiDay(now.addingTimeInterval(-86_400))
        case .earlier: return openDay ?? today
        }
    }

    /// 07c 的日列表（不是点开某一天时）
    var showsDayList: Bool { !cashier && tab == .earlier && openDay == nil }
    var visibleDays: [LedgerDay] { Array(days.prefix(shownDays)) }
    var hasMoreDays: Bool { days.count > shownDays }

    func moreDays() { shownDays += 7 }

    func reload() {
        do {
            items = showsDayList ? [] : try db.recordItems(on: day)
            days = cashier ? [] : try db.ledgerDays(now: now)
            pendingCount = try db.pendingOps().count
        } catch {
            notice = SellModel.describe(error)
        }
    }

    func canUndo(_ card: RecordCard) -> Bool { (try? db.canVoid(card, now: now)) ?? false }
    func canUndo(_ redeem: RedeemRecord) -> Bool { (try? db.canVoid(redeem, now: now)) ?? false }

    /// 点卡上的「撤销」：打开 08
    func askUndo(_ item: RecordItem) {
        switch item {
        case .card(let c): undoCard = c
        case .redeem(let r): undoRedeem = r
        }
    }

    /// 首页「记错了」：最近一项（流水卡或换购）能撤的话，直接打开 08
    func openLatestUndo() {
        guard let last = try? db.lastRecordItem(), (try? db.canVoid(last, now: now)) == true else { return }
        if !cashier { tab = .today; openDay = nil }
        if !cashier, last.day != LocalDB.shanghaiDay(now).description {
            if last.day == LocalDB.shanghaiDay(now.addingTimeInterval(-86_400)).description { tab = .yesterday }
            else { tab = .earlier; openDay = try? CalendarDate(last.day) }
        }
        askUndo(last)
    }

    /// 「整笔都撤销」/「只撤这样」
    func undo(_ target: VoidTarget) {
        do {
            switch try db.void(target, at: now) {
            case .voided:
                // 换购不动库存，不说「库存已加回」
                if case .redeem = target { notice = "撤销了" } else { notice = "撤销了，库存已加回" }
            case .alreadyVoided: notice = "这笔已经撤过了"
            }
        } catch {
            notice = SellModel.describe(error)
        }
        undoCard = nil
        undoRedeem = nil
        reload()
        onChange?()
    }

    /// 整笔撤：卖出按批次撤（只撤还没撤的行）；别的类型按那一行撤
    func undoAll(_ card: RecordCard) {
        if let b = card.batchId { undo(.batch(b)) } else if let l = card.openLines.first { undo(.entry(l.id)) }
    }

    func dismissNotice() { notice = nil }

    // MARK: 文字

    /// 带千分位的金额「1,102.00」「-53.00」（整数分，不经浮点）
    static func grouped(_ fen: Int64) -> String {
        let sign = fen < 0 ? "-" : ""
        let m = fen.magnitude
        var yuan = String(m / 100)
        var parts: [String] = []
        while yuan.count > 3 { parts.insert(String(yuan.suffix(3)), at: 0); yuan.removeLast(3) }
        parts.insert(yuan, at: 0)
        let cents = m % 100
        return sign + parts.joined(separator: ",") + "." + (cents < 10 ? "0" : "") + String(cents)
    }

    static func dayTitle(_ d: CalendarDate) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = cal.date(from: DateComponents(year: d.year, month: d.month, day: d.day))!
        let wd = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][cal.component(.weekday, from: date) - 1]
        return "\(d.month)月\(d.day)日 \(wd)"
    }

    /// 08 的副标题「19:32 柜台手机记的卖出，实收 ¥53.00」
    static func undoSubtitle(_ c: RecordCard) -> String {
        var s = "\(c.time) \(c.deviceLabel)记的\(c.kindText)"
        if let a = c.amountFen, c.type == .sale { s += "，实收 ¥\(Money.yuanString(Int(a)))" }
        return s
    }

    /// 换购的 08 副标题「19:40 柜台手机记的换购，收了 ¥8.00」
    static func undoSubtitle(_ r: RedeemRecord) -> String {
        "\(r.time) \(r.deviceLabel)记的换购，收了 ¥\(Money.yuanString(Int(r.amountFen)))"
    }

    /// 08 的黄条：「这笔抹了 ¥0.50，撤一样按比例退」；多收「这笔多收了 ¥x」；没改价、只有一行不显示
    static func discountNote(_ c: RecordCard) -> String? {
        guard c.type == .sale, c.openLines.count > 1, c.discountFen != 0 else { return nil }
        let d = Money.yuanString(Int(abs(c.discountFen)))
        return c.discountFen > 0 ? "这笔抹了 ¥\(d)，撤一样按比例退" : "这笔多收了 ¥\(d)，撤一样按比例退"
    }
}
