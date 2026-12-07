import Foundation
import Observation
import ShopCore

/// 换购面板的状态（§14 H10）：不扫码、不选商品，只记一笔收了多少钱。
/// 金额全程是整数分（输入的字自己按位拆成元和分，不经浮点）。
@MainActor @Observable
final class RedeemModel {
    /// 四个快捷键（元）。只填数、替换当前输入，不直接记账
    static let quickYuan = [1, 5, 8, 15]
    /// 整数位最多 4 位（≤ ¥9999.99，§5.0）
    nonisolated static let maxIntegerDigits = 4
    /// 满这么多（分）记之前先问一句
    static let confirmFromFen: Int64 = 100_00

    let db: LocalDB
    private let clock: () -> Date

    /// 输入框里的字：「8」「2.5」「0.」
    private(set) var text = ""
    /// 没记上时的一句话
    private(set) var error: String?
    /// 满 ¥100：等人点「记上」/「再改改」
    var confirming = false
    /// 这块面板已经记上一笔了：之后再点「记一笔」「记上」都不再记（老人连点两下、抽屉收起动画里又点到，只能有一笔）
    private(set) var saved = false
    /// 当前的数是快捷键填的：接着按数字是换成那个数，不是接在后面（「8 元」再按 5 是 ¥5，不是 ¥85）
    private var fromQuick = false

    init(db: LocalDB, clock: @escaping () -> Date) {
        self.db = db
        self.clock = clock
    }

    var fen: Int64? { Self.parseFen(text) }
    /// 空和 0 元不能记
    var canSubmit: Bool { !saved && (fen ?? 0) > 0 }
    var amountText: String { "¥" + Money.yuanString(Int(fen ?? 0)) }
    var submitTitle: String { canSubmit ? "记一笔 \(amountText)" : "记一笔" }
    var confirmTitle: String { "换购 \(amountText)，确定吗？" }

    func isQuick(_ yuan: Int) -> Bool { fen == Int64(yuan) * 100 }

    /// 快捷键：换成这个数（不累加）
    func quick(_ yuan: Int) {
        text = String(yuan)
        fromQuick = true
        error = nil
    }

    func key(_ k: Keypad.Key) {
        error = nil
        let replace = fromQuick
        fromQuick = false
        switch k {
        case .delete:
            if !text.isEmpty { text.removeLast() }
        case .dot:
            if text.contains(".") { return }
            text = text.isEmpty ? "0." : text + "."
        case .digit(let d):
            if replace { text = "" }
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 2 {
                if parts[1].count >= 2 { return }
            } else if text == "0" {
                text = ""
            } else if text.count >= Self.maxIntegerDigits {
                return
            }
            text += String(d)
        }
    }

    /// 「记一笔」。满 ¥100 先问（返回 nil，等 `confirm`）；记上了返回这一笔
    func submit() -> RedeemRecord? {
        guard !saved, let f = fen, f > 0 else { return nil }
        if f >= Self.confirmFromFen {
            confirming = true
            return nil
        }
        return save(f)
    }

    /// 「记上」
    func confirm() -> RedeemRecord? {
        confirming = false
        guard !saved, let f = fen, f > 0 else { return nil }
        return save(f)
    }

    /// 本地行 + 待传队列一个事务（断网照常）。和卖出记账一样是一个短的写事务，在主线程调
    private func save(_ f: Int64) -> RedeemRecord? {
        do {
            let r = try db.recordRedeem(amountFen: Fen(f), at: clock())
            error = nil
            saved = true
            return r
        } catch {
            self.error = Self.failureText(error)
            return nil
        }
    }

    /// 输入框里的字 → 分。「8」「8.」「2.5」「2.50」「0.5」都认；空是 nil。`key` 已经保证只有数字、最多一个小数点、
    /// 整数 ≤ 4 位、小数 ≤ 2 位，这里照样全查一遍（不合规矩的一律 nil，不猜）
    nonisolated static func parseFen(_ s: String) -> Int64? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let yuanPart = parts[0], centPart = parts.count == 2 ? parts[1] : ""
        guard !yuanPart.isEmpty, yuanPart.count <= maxIntegerDigits, centPart.count <= 2,
              (yuanPart + centPart).allSatisfy({ $0.isASCII && $0.isNumber }), let yuan = Int64(yuanPart) else { return nil }
        let cents = centPart.isEmpty ? 0 : (Int64(centPart) ?? 0) * (centPart.count == 1 ? 10 : 1)
        return yuan * 100 + cents
    }

    static func failureText(_ error: Error) -> String {
        // 和卖出页记账失败是同一句话
        if case ShopCoreError.invalid(let why) = error { return "没记上，再按一次试试（\(why)）" }
        return "没记上，再按一次试试"
    }
}
