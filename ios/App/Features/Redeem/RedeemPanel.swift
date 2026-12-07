import ShopCore
import SwiftUI

/// 换购面板（§14 H10）：首页「换购」点开的底部抽屉。从上到下：标题、金额、四个快捷键、数字键盘、「记一笔 ¥X」、「不记了」。
///
/// 面板里的字和键全是固定尺寸（同 18 的键盘区），系统字号开到最大也不变形；屏幕矮放不下时换成矮一号的排法，
/// 再放不下整块可以滚动，「记一笔」始终点得到。全是自家键盘，不弹系统键盘。
struct RedeemPanel: View {
    @State private var model: RedeemModel
    /// 记上了：把这一笔交给首页（收面板、刷新「刚记的」）
    let onSaved: (RedeemRecord) -> Void
    let onCancel: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(db: LocalDB, clock: @escaping () -> Date, fixtureKeys: String? = nil,
         onSaved: @escaping (RedeemRecord) -> Void, onCancel: @escaping () -> Void) {
        let m = RedeemModel(db: db, clock: clock)
        #if DEBUG
        // 截图夹具（-uiRedeemOpen）：开面板后按这几个键；末尾「=」再按一下「记一笔」（满 ¥100 时出确认）
        for ch in fixtureKeys ?? "" {
            if ch == "." { m.key(.dot) } else if let d = ch.wholeNumberValue { m.key(.digit(d)) } else if ch == "=" { _ = m.submit() }
        }
        #endif
        _model = State(initialValue: m)
        self.onSaved = onSaved
        self.onCancel = onCancel
    }

    /// 一套尺寸：`regular` 是正常的，`compact` 给矮屏幕（iPhone SE）
    struct Metrics {
        var top: CGFloat, titleSize: CGFloat, gap: CGFloat, amountHeight: CGFloat, amountSize: CGFloat
        var quickHeight: CGFloat, keyHeight: CGFloat, submit: PrimaryButton.Size, cancel: PrimaryButton.Size, bottom: CGFloat

        static let regular = Metrics(top: 30, titleSize: 30, gap: 12, amountHeight: 84, amountSize: 48, quickHeight: 58,
                                     keyHeight: Tokens.Size.key, submit: .regular, cancel: .medium, bottom: 10)
        static let compact = Metrics(top: 26, titleSize: 26, gap: 8, amountHeight: 66, amountSize: 40, quickHeight: Tokens.Size.minHitTarget,
                                     keyHeight: 46, submit: .medium, cancel: .small, bottom: 6)

        /// 整块的高（标题按一行算）
        var height: CGFloat {
            top + titleSize * 1.25 + amountHeight + quickHeight + Keypad.height(key: keyHeight, spacing: 8)
                + submit.height + cancel.height + gap * 5 + bottom
        }
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            layout(.regular)
            layout(.compact)
            ScrollView { layout(.compact) }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Tokens.Palette.card.ignoresSafeArea())
        // 抽屉是新的呈现层，不继承根视图上大字模式夹的字号范围（同 `ConfirmSheetModifier`）
        .dynamicTypeSize(typeSize)
        .presentationDetents([.height(Metrics.regular.height)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(Tokens.Radius.sheet)
        .alert(model.confirmTitle, isPresented: $model.confirming) {
            Button("记上") { finish(model.confirm()) }
            Button("再改改", role: .cancel) {}
        } message: {
            Text("钱数比较大，看一眼有没有多按")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Self.pageId)
    }

    /// 面板没有路由（只能从首页弹出），标识照 `page.*` 的规矩起，遍历靠它认页
    static let pageId = "page.redeem"

    private func finish(_ r: RedeemRecord?) {
        guard let r else { return }
        // 成功音和触感：和卖出页扫到商品是同一声（全 App 共用一个音频引擎）
        ScanFeedback.shared.play(.known)
        onSaved(r)
    }

    private func layout(_ m: Metrics) -> some View {
        VStack(alignment: .leading, spacing: m.gap) {
            title(m)
            if let e = model.error {
                Text(e)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.sell)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("redeem.error")
            }
            amountField(m)
            HStack(spacing: 8) {
                ForEach(RedeemModel.quickYuan, id: \.self) { y in
                    quickKey(y, height: m.quickHeight)
                }
            }
            Keypad(keyHeight: m.keyHeight) { model.key($0) }
                .accessibilityIdentifier("redeem.keypad")
            PrimaryButton(model.submitTitle, systemImage: "checkmark", mode: .sell, size: m.submit) { finish(model.submit()) }
                .disabled(!model.canSubmit)
                .accessibilityIdentifier("redeem.submit")
            PrimaryButton("不记了", style: .ghost, size: m.cancel, action: onCancel)
                .accessibilityIdentifier("redeem.cancel")
        }
        .padding(.horizontal, 20)
        .padding(.top, m.top)
        .padding(.bottom, m.bottom)
    }

    /// 快捷键：描边，金额正好是它时价签黄底（样子同 18 上面那排快捷键）。字号固定
    private func quickKey(_ yuan: Int, height: CGFloat) -> some View {
        let selected = model.isQuick(yuan)
        return Button { model.quick(yuan) } label: {
            Text("\(yuan) 元")
                .font(.system(size: 24, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .foregroundStyle(Tokens.Palette.ink)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(selected ? Tokens.Palette.tag : Color.clear, in: RoundedRectangle(cornerRadius: Tokens.Radius.button))
                .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.button).strokeBorder(Tokens.Palette.ink, lineWidth: 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("redeem.quick.\(yuan)")
    }

    private func title(_ m: Metrics) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("换购").font(.system(size: m.titleSize, weight: .bold)).foregroundStyle(Tokens.Palette.ink)
            Text("收了多少钱？").font(.system(size: m.titleSize - 6, weight: .medium)).foregroundStyle(Tokens.Palette.ink2)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("redeem.title")
    }

    /// 金额框：朱红描边 + 光标（样子同 18 的「实收多少」）
    private func amountField(_ m: Metrics) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text("¥").font(TypeScale.number(m.amountSize * 0.6))
            Text(model.text).font(TypeScale.number(m.amountSize))
            Rectangle().fill(Tokens.Palette.sell).frame(width: 2.5, height: m.amountSize - 4)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Tokens.Palette.ink)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 18)
        .frame(height: m.amountHeight)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.sell, lineWidth: 2.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.text.isEmpty ? "还没输金额" : model.amountText)
        .accessibilityIdentifier("redeem.amount")
    }
}
