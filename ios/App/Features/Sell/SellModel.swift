import Foundation
import Observation
import ShopCore

/// 卖出页（03 系列）的状态和动作：扫码进购物篮、改件数、记账。不碰界面，单元测试直接测它。
///
/// - 扫到的码按 §14 S12-2 的合并键并进购物篮（同码再扫 = 那一行 +1）。清单是整单（§14 H03，黄总 11/28）：
///   最新扫的那一行在最上面（再扫已有的那一行也移到最上面），按扫的先后往下排（`displayLines`）。
/// - 步进器减到 0、点「删」都删掉这一行（同一条路：抹的零作废）。
/// - 点一行的单价可以本单临时改价（§14 H04）：只对这一单有效，改后的价当原价（不算优惠），抹的零同样作废。
/// - 「收好钱了，记账」：`LocalDB.recordSale` 一个事务写批次、各行流水和 `sale_batch` op；成功后清空购物篮、
///   显示「记好了 ¥xx」（03d），停在卖出页。正在记账时和购物篮为空时再按都不会多记一笔。
@MainActor @Observable
final class SellModel {
    /// 03d「记好了」黑卡上的内容
    struct Done: Equatable, Identifiable {
        let id: UUID          // 批次 id
        let paidFen: Int64
        let kinds: Int        // 卖出 3 样
        let items: Int64      // 6 件
    }

    /// 页面上方的一句提示（黄条），下一次扫码或几秒后消失
    enum Notice: Equatable {
        /// 没登记过、又进不了登记页的码（这台手机不能登记，或条码不合规；能登记的直接去 04a / 04c，§14 S16-3）
        case unknownBarcode(String)
        /// 收银员临时登记（04c）存好了
        case quickSaved
        /// 超出 §5.0 上限，篮子没变。原因是店里人看得懂的话（`limitReason`），不是 ShopCore 的内部原因（§14 S16-6）
        case rejected(String)
        /// 记账失败（本地库写不进去），购物篮原样留着
        case saveFailed(String)
        /// 抹零后篮子变了，抹的零作废、回到按原价收（§14 S16-1：不悄悄变）
        case paidCleared
        /// 相机一帧里有好几个码：一次只认一件（负责人 11/23 定），什么都没记
        case oneAtATime

        var text: String {
            switch self {
            case .unknownBarcode(let code): "这个码还没登记：\(code)"
            case .rejected(let why): "加不进去：\(why)"
            case .saveFailed(let why): "没记上，再按一次试试（\(why)）"
            case .paidCleared: "东西变了，刚才抹的零取消了，要抹请再抹一次"
            case .quickSaved: "已记下，回头让家里人补全"
            case .oneAtATime: "一次扫一件：镜头里有好几个码，先把别的挪开"
            }
        }

        /// 停几秒：「抹的零取消了」要让人看见，停 8 秒；其余 4 秒
        var seconds: Double { self == .paidCleared ? 8 : 4 }
    }

    /// 这台手机能怎么登记新商品（按能力表）：家用完整登记（04a / 04b / 05），收银员临时登记（04c），都不能就只出黄条
    enum Registration: Equatable { case none, quick, full }

    /// 扫到没登记的码、要去登记页（`navigationDestination(item:)` 绑它）
    struct RegisterRequest: Identifiable, Hashable {
        let code: String
        var id: String { code }
    }

    let db: LocalDB
    var registration: Registration
    /// 正在登记的码；登记页关掉（存好或返回）时清空
    var registerCode: RegisterRequest?
    private(set) var basket = Basket()
    /// 清单的显示顺序：行 id，最近扫的在前（扫到 / 再扫一次就挪到最前；改件数不挪）
    private(set) var order: [UUID] = []
    /// 每扫进一件加一（同一行再扫也加），界面按它把清单滚回顶
    private(set) var scanSeq = 0
    private(set) var done: Done?
    private(set) var notice: Notice?
    /// 每出一次黄条加一（同样的黄条再出一次也加），界面按它重新计时（Fable 8）
    private(set) var noticeSeq = 0
    /// 顶栏「N 笔待传」（来自本地库）
    private(set) var pendingCount: Int
    /// 记账次数（测试、调试探针用）
    private(set) var commitCount = 0
    private var committing = false
    /// 扫到的新码登记好、放进了篮子：接 `ScanHub.markRecorded`（算本页已记过）
    var onRegistered: ((String) -> Void)?
    /// 待传笔数变了（首页顶栏跟着变）
    var onPendingChange: ((Int) -> Void)?

    init(db: LocalDB, registration: Registration = .none) {
        self.db = db
        self.registration = registration
        pendingCount = (try? db.pendingOps().count) ?? 0
    }

    // MARK: - 读

    /// 清单从上到下：最近扫的在最上面；万一有不在 `order` 里的行（不该有），按加入顺序倒排接在后面
    var displayLines: [Basket.Line] {
        let byId = Dictionary(basket.lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let known = order.compactMap { byId[$0] }
        let rest = basket.lines.reversed().filter { !order.contains($0.id) }
        return known + rest
    }

    /// 最上面那一行（刚扫的，黄底高亮）；空篮是 nil
    var focusLine: Basket.Line? { displayLines.first }

    var itemCount: Int64 { basket.itemCount }
    var listTotalFen: Int64 { (try? basket.listTotal().raw) ?? 0 }
    var paidTotalFen: Int64 { (try? basket.paidTotal().raw) ?? 0 }
    /// 抹了多少（03b「优惠 ¥0.50」）；没改价是 nil。多收时为负
    var discountFen: Int64? {
        guard basket.paidOverrideFen != nil else { return nil }
        return listTotalFen - paidTotalFen
    }
    /// 空篮时记账按钮置灰
    var canCommit: Bool { !basket.isEmpty && !committing }
    /// 抹零 / 改总价：空篮、全是零价商品时不可用（§5.1 第 0 步）
    var canChangePaid: Bool { (try? basket.canChangePaid()) ?? false }

    static func lineAmountFen(_ l: Basket.Line) -> Int64 { (try? l.listAmount().raw) ?? 0 }
    static func unitPriceFen(_ l: Basket.Line) -> Int64 { (try? l.unitPrice().raw) ?? 0 }
    /// 这一件的卖价（商品资料），改过价时「原 ¥x」显示它
    static func listedUnitPriceFen(_ l: Basket.Line) -> Int64 { (try? l.listedUnitPrice().raw) ?? 0 }

    // MARK: - 动作

    /// 页面这会儿收不收码：推到手输条码 / 抹零页、被面板盖住时为假，扫到的码返回 `.ignored`（不出声）。
    /// 相机另由 `CameraViewfinder(paused:)` 停掉，这里只管扫码枪和已经排着的码（§14 S14-3 ⑨）
    var accepting = true

    /// 扫码层（`ScanHub.handler`）交来一个码：相机（已按 1.5 秒去重）、扫码枪、手输都走这里。
    /// 返回给扫码层决定提示音：进了购物篮 `.known`；没登记的码、超上限加不进去 `.unknown`（低音 + 警告触感，
    /// 收银员要看黄条）；页面不收码 `.ignored`。
    func handle(_ scan: Scan) -> ScanOutcome {
        guard accepting else { return .ignored }
        let code = scan.code
        done = nil
        notice = nil
        do {
            guard let conv = try db.lookup(barcode: code) else {
                // 能登记就直接去登记页（04a / 04c），黄条只留给进不了登记页的情况（§14 S16-3）。仍出低音：这不是认得的码
                if registration != .none, NewProduct.isRegistrable(code) {
                    registerCode = RegisterRequest(code: code)
                } else {
                    show(.unknownBarcode(code))
                }
                return .unknown
            }
            return add(conv) ? .known : .unknown
        } catch {
            show(.rejected(Self.describe(error)))
            return .unknown
        }
    }

    /// 把一个码放进购物篮（同码 +1）；超上限加不进去时出黄条、返回假
    @discardableResult
    private func add(_ conv: PackConversion) -> Bool {
        let reason = limitReason(adding: conv)
        let i: Int
        do {
            i = try basket.add(conv)
        } catch {
            show(.rejected(reason ?? "超出上限"))
            return false
        }
        let id = basket.lines[i].id
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        scanSeq &+= 1
        clearPaidOverride()
        return true
    }

    /// 登记页关掉：存好了就把它放进购物篮（04a「存好，接着卖」、05 存好后按整箱算）；返回的什么都不加。
    /// 收银员临时登记存好后出一句「已记下，回头让家里人补全」（04c）
    func finishRegistration(_ outcome: RegistrationOutcome?) {
        let code = registerCode?.code
        registerCode = nil
        guard let outcome else { return }
        if let code { onRegistered?(code) }
        done = nil
        notice = nil
        let added = add(outcome.conversion)
        if added, notice == nil, case .registered(_, quick: true) = outcome { show(.quickSaved) }
    }

    /// 某一行现在的件数；这一行已经删掉时是 0
    func count(lineId: UUID) -> Int64 {
        basket.lines.first { $0.id == lineId }?.packCount ?? 0
    }

    /// 改某一行的件数；0 = 删掉这一行
    func setCount(lineId: UUID, _ n: Int) {
        guard let i = basket.lines.firstIndex(where: { $0.id == lineId }) else { return }
        notice = nil
        let line = basket.lines[i]
        do {
            try basket.setCount(at: i, Int64(n))
            if n <= 0 { order.removeAll { $0 == lineId } }
            clearPaidOverride()
        } catch {
            show(.rejected(Self.limitReason(line.conversion, count: Int64(n), unitPriceFen: Self.unitPriceFen(line)) ?? "超出上限"))
        }
    }

    /// 本单临时改某一行的单价（§14 H04，黄总 11/28 第 3 项）：只对这一单有效，不改商品资料、不发 `product_edit`；
    /// nil = 恢复卖价。改后的价就当这一行的原价（口径 B，不算优惠）。价钱真变了时之前抹的零作废，和改件数同一套规则
    /// （ShopCore 清掉实收，这里出同一条黄条，§14 S16-1）；之后可以再抹零。超上限不改、出黄条。
    /// 收银员也能改（负责人定的 C，不加权限）
    func setUnitPrice(lineId: UUID, _ fen: Int64?) {
        guard basket.lines.contains(where: { $0.id == lineId }) else { return }
        notice = nil
        let hadPaid = basket.paidOverrideFen != nil
        do {
            try basket.setUnitPrice(lineId: lineId, fen.map(Fen.init))
            if hadPaid, basket.paidOverrideFen == nil { show(.paidCleared) }
        } catch {
            show(.rejected(Self.priceLimitReason(fen ?? 0, count: count(lineId: lineId)) ?? "超出上限"))
        }
    }

    /// 改成这个单价、这一行 `count` 件时会超哪条上限（店里人看得懂的话）；不超是 nil
    static func priceLimitReason(_ fen: Int64, count: Int64) -> String? {
        if fen > Limits.maxFen { return "一件最多 ¥\(Money.yuanString(Int(Limits.maxFen)))" }
        let (amount, o) = fen.multipliedReportingOverflow(by: max(count, 1))
        if o || amount > Limits.maxFen {
            return "这一行最多 ¥\(Money.yuanString(Int(Limits.maxFen)))，少卖几件或分两单记"
        }
        return nil
    }

    /// 点这一行的「删」：直接删（不二次确认），和件数减到 0 走同一条路（抹的零作废、出黄条）
    func remove(lineId: UUID) { setCount(lineId: lineId, 0) }

    /// 篮子一变（扫进新东西、改件数、删一行），之前抹的零作废，回到按原价收：抹零是对着当时的原价定的，
    /// 原价变了还留着旧实收，会把多出来的东西白送或把七折检查绕过去。作废的那一刻出黄条（§14 S16-1）
    private func clearPaidOverride() {
        guard basket.paidOverrideFen != nil else { return }
        try? basket.setPaid(nil)
        show(.paidCleared)
    }

    /// 扫码层说相机一帧里有好几个码（`ScanHub.onSeveralCodes`）：不盖掉别的提示
    func showOneAtATime() {
        guard notice == nil || notice == .oneAtATime else { return }
        show(.oneAtATime)
    }

    private func show(_ n: Notice) {
        notice = n
        noticeSeq &+= 1
    }

    /// 扫到 `conv` 时会超哪条 §5.0 上限，用店里人看得懂的话说（§14 S16-6）；不超是 nil
    private func limitReason(adding conv: PackConversion) -> String? {
        let same = basket.lines.first {
            $0.conversion.product.id == conv.product.id && $0.packQty == conv.packQty
                && $0.conversion.barcode.unitName == conv.barcode.unitName
                && (try? $0.listedUnitPrice()) == (try? conv.unitPrice())   // 合并键看卖价，不看本单改价（§14 H04）
        }
        if same == nil, basket.lines.count >= Limits.maxSaleLines {
            return "一单最多 \(Limits.maxSaleLines) 样，先把这一单记了再扫"
        }
        return Self.limitReason(conv, count: (same?.packCount ?? 0) + 1, unitPriceFen: same.map(Self.unitPriceFen))
    }

    /// 一行买 `count` 件时会超哪条上限：件数、按基本单位的数量、这一行的金额（按这一行现在的单价，改过价按改后的价；
    /// 不给就按卖价）
    static func limitReason(_ conv: PackConversion, count: Int64, unitPriceFen: Int64? = nil) -> String? {
        if count > Limits.maxPackCount { return "这一样最多 \(Limits.maxPackCount) 件" }
        let (base, o1) = conv.packQty.multipliedReportingOverflow(by: count)
        if o1 || base > Limits.maxBaseQty {
            return "这一样最多 \(Limits.maxBaseQty) \(conv.product.baseUnit)"
        }
        let price = unitPriceFen ?? (try? conv.unitPrice().raw) ?? 0
        let (amount, o2) = price.multipliedReportingOverflow(by: count)
        if o2 || amount > Limits.maxFen {
            return "这一行最多 ¥\(Money.yuanString(Int(Limits.maxFen)))，分两单记"
        }
        return nil
    }

    /// 抹零 / 改总价的结果（面板本身在 S17 做；这里只接住结果，03b 的显示和记账要用）
    func setPaid(_ fen: Int64?) throws {
        try basket.setPaid(fen.map(Fen.init))
    }

    /// 抹零面板（18 / 28）关掉时的结果：定了实收，或「不抹了」恢复原价。面板里已经按 §5.0 上限和七折规则把过关，
    /// 这里再交给 ShopCore 校验一次（校验不过就不改，按原价收）
    func applyDiscount(_ outcome: DiscountModel.Outcome) {
        notice = nil
        switch outcome {
        case .paid(let p): try? basket.setPaid(Fen(p))
        case .restore: try? basket.setPaid(nil)
        }
    }

    /// 「收好钱了，记账」。返回这一笔有没有记上。
    @discardableResult
    func commit(at now: Date = Date()) -> Bool {
        guard canCommit else { return false }
        committing = true
        defer { committing = false }
        do {
            let paid = try basket.paidTotal().raw
            let kinds = basket.lines.count, items = basket.itemCount
            let payload = try db.recordSale(basket, at: now)
            basket.clear()
            order = []
            notice = nil
            done = Done(id: payload.batchId, paidFen: paid, kinds: kinds, items: items)
            commitCount += 1
            refreshPending()
            return true
        } catch {
            show(.saveFailed(Self.describe(error)))
            return false
        }
    }

    func dismissDone(_ id: UUID) {
        if done?.id == id { done = nil }
    }

    func dismissNotice() { notice = nil }

    /// 计时到了收黄条：只收那一次的（期间又出了新黄条就不收）
    func dismissNotice(seq: Int) {
        if seq == noticeSeq { notice = nil }
    }

    func refreshPending() {
        pendingCount = (try? db.pendingOps().count) ?? pendingCount
        onPendingChange?(pendingCount)
    }

    static func describe(_ error: Error) -> String {
        if case ShopCoreError.invalid(let why) = error { return why }
        return String(describing: error)
    }
}
