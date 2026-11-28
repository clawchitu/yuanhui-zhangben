import Observation
import ShopCore
import SwiftUI

/// 本单临时改单价（§14 H04，黄总 11/28 第 3 项）的面板状态。不碰界面，单元测试直接测它。
///
/// - 只对这一单有效，不改商品资料（不发 `product_edit`）。改后的价就当这一行的原价（负责人定的口径 B：不算优惠，
///   「本月优惠」只算整单抹零）。收银员也能改（口径 C）。
/// - 输入是「元」，和抹零面板同一套自家键盘规则（`DiscountModel.edited`），全程整数分。
/// - 「就按这个价」：改成 0 元、低于卖价七折、或高于卖价时先问一次（判断用 ShopCore 的
///   `Basket.Line.needsUnitPriceConfirmation`）；改成和卖价一样当作「恢复原价」。
/// - 超出 §5.0 上限（单价、单行金额）的数不让定，提示用店里人看得懂的话。
@MainActor @Observable
final class LinePriceModel {
    enum Stage: Equatable {
        case input
        case confirm(fen: Int64, kind: ConfirmKind)
    }

    enum ConfirmKind: Equatable { case zero, below, over }

    enum Outcome: Equatable {
        /// 这一单按这个单价（分）卖
        case price(Int64)
        /// 恢复卖价
        case restore
    }

    let basket: Basket
    let line: Basket.Line
    /// 这一件的卖价（商品资料）
    let listedFen: Int64
    private(set) var text: String
    private(set) var stage: Stage = .input

    init(basket: Basket, line: Basket.Line) {
        self.basket = basket
        self.line = line
        listedFen = SellModel.listedUnitPriceFen(line)
        text = line.unitPriceOverrideFen.map { DiscountModel.yuanText($0.raw) } ?? ""
    }

    // MARK: 读

    var fen: Int64? { DiscountModel.parseFen(text) }

    var title: String { "这一单 \(line.name) 卖多少钱一\(line.unitName)" }

    /// 超上限时的一句话；没超是 nil
    var limitMessage: String? {
        guard let p = fen else { return nil }
        return SellModel.priceLimitReason(p, count: line.packCount)
    }

    var canSubmit: Bool { fen != nil && limitMessage == nil }

    /// 「恢复原价」只在改过价时能按
    var canRestore: Bool { line.isPriceOverridden }

    /// 输入的价 × 件数（面板上「这一行 ¥x」）；没输是 nil
    var lineFen: Int64? {
        guard let p = fen, limitMessage == nil else { return nil }
        return p * line.packCount
    }

    // MARK: 动作

    func key(_ k: Keypad.Key) {
        guard stage == .input else { return }
        text = DiscountModel.edited(text, k)
    }

    /// 「就按这个价」。要先问一次时返回 nil、`stage` 变成 `.confirm`
    func submit() -> Outcome? {
        guard stage == .input, canSubmit, let p = fen else { return nil }
        if p == listedFen { return .restore }
        var b = basket
        do {
            try b.setUnitPrice(lineId: line.id, Fen(p))
            if try line.needsUnitPriceConfirmation(Fen(p)) {
                stage = .confirm(fen: p, kind: p == 0 ? .zero : (p > listedFen ? .over : .below))
                return nil
            }
        } catch {
            return nil
        }
        return .price(p)
    }

    /// 「确定，就卖 ¥x」
    func confirm() -> Outcome? {
        guard case .confirm(let p, _) = stage else { return nil }
        return .price(p)
    }

    /// 「再改改」：回到键盘，清掉刚才输的
    func refill() {
        stage = .input
        text = ""
    }

    // MARK: 文案

    func confirmTitle(_ p: Int64, _ kind: ConfirmKind) -> String {
        if kind == .zero { return "卖价是 0 元，确定吗？" }
        return "卖价 \(DiscountModel.yuan(listedFen))，\n这一单\(kind == .over ? "要" : "只")卖 \(DiscountModel.yuan(p))？"
    }

    func confirmDetail(_ p: Int64, _ kind: ConfirmKind) -> String {
        let listed = DiscountModel.yuan(listedFen)
        switch kind {
        case .zero: return "\(line.name) 这一单不要钱、白送，是不是按错了？"
        case .over: return "比卖价 \(listed) 多了 \(DiscountModel.yuan(p - listedFen))，是不是多按了一位？"
        case .below:
            if p * 2 < listedFen { return "比卖价 \(listed) 少了一大半，是不是少按了一位？" }
            return "比卖价 \(listed) 少了 \(DiscountModel.yuan(listedFen - p))，不到七折，是不是按错了？"
        }
    }
}

/// 本单改价面板（§14 H04）：卖出页点一行的单价弹出。样式照抹零面板（18 / 28）：键盘阶段占满，要再问一次时收成半屏。
/// 全是自家键盘，不弹系统键盘，扫码枪的按键不会被它截走（关面板时卖出页会抢回）。
struct LinePricePanel: View {
    @State private var model: LinePriceModel
    var mode: ShopMode = .sell
    let onDone: (LinePriceModel.Outcome?) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(basket: Basket, line: Basket.Line, mode: ShopMode = .sell, onDone: @escaping (LinePriceModel.Outcome?) -> Void) {
        _model = State(initialValue: LinePriceModel(basket: basket, line: line))
        self.mode = mode
        self.onDone = onDone
    }

    var body: some View {
        Group {
            switch model.stage {
            case .input: inputStage
            case .confirm(let p, let kind): confirmStage(p, kind)
            }
        }
        .background(Tokens.Palette.card.ignoresSafeArea())
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(Tokens.Radius.sheet)
        .animation(.easeOut(duration: 0.2), value: model.stage)
    }

    private var detents: Set<PresentationDetent> {
        if case .confirm = model.stage, !typeSize.isAccessibilitySize { return [.medium] }
        return [.large]
    }

    private var inputStage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.title)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 22)
                    .accessibilityIdentifier("linePrice.title")
                HStack(alignment: .firstTextBaseline) {
                    Text("原卖价").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
                        .dynamicTypeSize(...DiscountPanel.labelCap)
                    Spacer(minLength: 8)
                    PriceText(cents: Int(model.listedFen), size: 34)
                        .accessibilityIdentifier("linePrice.listed")
                }
                HStack(spacing: 10) {
                    QuickKey(title: "恢复原价", selected: false) { onDone(.restore) }
                        .disabled(!model.canRestore)
                        .accessibilityIdentifier("linePrice.restore")
                    QuickKey(title: "不改了", selected: false) { onDone(nil) }
                        .accessibilityIdentifier("linePrice.cancel")
                }
                Text("这一单卖多少（只这一单，不改商品资料）").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .dynamicTypeSize(...DiscountPanel.labelCap)
                inputField
                summaryRow
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                Keypad { model.key($0) }
                    .accessibilityIdentifier("linePrice.keypad")
                    .padding(.bottom, 2)
                PrimaryButton("就按这个价", mode: mode) {
                    if let r = model.submit() { onDone(r) }
                }
                .disabled(!model.canSubmit)
                .accessibilityIdentifier("linePrice.submit")
                Text("比卖价少太多（不到七折）、多了或者 0 元，会再问一次")
                    .font(TypeScale.secondary)
                    .foregroundStyle(Tokens.Palette.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .background(Tokens.Palette.card)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.linePrice")
    }

    private var inputField: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text("¥").font(TypeScale.number(28))
            Text(model.text).font(TypeScale.number(48))
            Rectangle().fill(mode.color).frame(width: 2.5, height: 44).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
            Spacer(minLength: 0)
            Text("一\(model.line.unitName)").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
        }
        .foregroundStyle(Tokens.Palette.ink)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 18)
        .frame(height: 84)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(mode.color, lineWidth: 2.5))
        .background(RoundedRectangle(cornerRadius: Tokens.Radius.card + 4).fill(mode.tint).padding(-5))
        .padding(.horizontal, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.text.isEmpty ? "单价还没输" : "单价 \(model.text) 元")
        .accessibilityIdentifier("linePrice.input")
    }

    /// 「这一行 ×2 ¥40.00」；超上限时换成红字
    @ViewBuilder private var summaryRow: some View {
        if let msg = model.limitMessage {
            Text(msg)
                .font(TypeScale.body.weight(.semibold))
                .foregroundStyle(Tokens.Palette.sell)
                .fixedSize(horizontal: false, vertical: true)
                .dynamicTypeSize(...DiscountPanel.labelCap)
                .accessibilityIdentifier("linePrice.limit")
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text("这一行 \(model.line.packCount) \(model.line.unitName)")
                    .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
                    .dynamicTypeSize(...DiscountPanel.labelCap)
                Spacer(minLength: 8)
                if let d = model.lineFen {
                    PriceText(cents: Int(d), size: 30)
                } else {
                    Text("—").font(TypeScale.number(30)).foregroundStyle(Tokens.Palette.mute)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("linePrice.lineAmount")
        }
    }

    private func confirmStage(_ p: Int64, _ kind: LinePriceModel.ConfirmKind) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.confirmTitle(p, kind))
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("linePrice.confirm.title")
                Text(model.confirmDetail(p, kind))
                    .font(TypeScale.body)
                    .foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("linePrice.confirm.detail")
                PrimaryButton("再改改", mode: mode) { model.refill() }
                    .accessibilityIdentifier("linePrice.refill")
                    .padding(.top, 6)
                PrimaryButton("确定，就卖 \(DiscountModel.yuan(p))", mode: mode, style: .ghost) {
                    if let r = model.confirm() { onDone(r) }
                }
                .accessibilityIdentifier("linePrice.confirm")
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.linePriceConfirm")
    }
}
