import ShopCore
import SwiftUI

/// 22「平均进价」没填时点开的「补进价」（T40，黄总 11/28 反馈第 1 项，§14 H05）：每个基本单位进价多少（必填，0 要再问一句）、
/// 现在店里有几个（默认账上的数，负数按 0；步进器加减，也能点数字用键盘填）、「存好」。
/// 和 22b 走同一条路（`ReviewProductModel`，`purpose: .costFill`）：必须联网，先传完本机的账，带 `base_ver` 单独交
/// `product_review_complete`；账面数变了（`stale`）弹面板让人重新确认；别的手机已经补了进价就不交。仅家用（22 本来只有家用有）。
struct CostFillLoader: View {
    @Environment(AppModel.self) private var model
    let detail: ProductDetail
    @State private var fill: ReviewProductModel?

    var body: some View {
        Group {
            if let fill { CostFillView(fill: fill) } else { Tokens.Palette.paper.ignoresSafeArea() }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task {
            guard fill == nil else { return }
            fill = ReviewProductModel(db: model.db, detail: detail, backend: model.makeReviewBackend(), purpose: .costFill)
        }
    }
}

struct CostFillView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var fill: ReviewProductModel
    @FocusState private var focus: Field?
    enum Field: Hashable { case cost, counted }

    var body: some View {
        VStack(spacing: 0) {
            ModeBar(title: "补进价", pendingCount: model.figures.pendingCount, offline: model.offline, onBack: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    nameRow
                    VStack(alignment: .leading, spacing: 6) {
                        Text("每\(fill.unit)进价多少钱").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                        YuanField(text: Binding(get: { fill.cost.text }, set: { fill.cost = YuanInput($0) }), prompt: "要填",
                                  focused: focus == .cost, id: "costFill.cost")
                            .focused($focus, equals: .cost)
                    }
                    countRow
                    Text("账上现在是 \(fill.detail.stockQty ?? 0) \(fill.unit)，不对就改成店里实际有的")
                        .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("costFill.book")
                    Text("填了以后，之前没进价卖掉的那些也会补上成本")
                        .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("costFill.note")
                    if model.offline {
                        Text("要联网才能补进价，连上网再点")
                            .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
                            .accessibilityIdentifier("costFill.offline")
                    }
                    if case .alreadyFilled(let u) = fill.phase {
                        Text("别的手机已经补过进价了，现在平均进价 ¥\(u)，不用再填")
                            .font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("costFill.already")
                    }
                    if let e = fill.error {
                        Text(e).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.sell)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("costFill.error")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("好了") { focus = nil }.font(TypeScale.body.weight(.bold)).accessibilityIdentifier("costFill.keyboardDone")
                }
            }
            PrimaryButton(saveTitle, mode: .neutral, style: .dark) {
                focus = nil
                if case .alreadyFilled = fill.phase { dismiss(); return }
                Task { await fill.confirm(offline: model.offline) }
            }
            .disabled(fill.phase == .submitting)
            .accessibilityIdentifier("costFill.save")
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Tokens.Palette.paper)
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .onChange(of: fill.phase) { _, p in if p == .done { dismiss() } }
        .alert("进价是 0 元，确定吗？", isPresented: Binding(get: { fill.confirmZero != nil }, set: { if !$0 { fill.cancelZero() } })) {
            Button("确定，是 0 元") {
                fill.acceptZero()
                Task { await fill.confirm(offline: model.offline) }
            }
            Button("再改改", role: .cancel) { fill.cancelZero() }
        } message: { Text("店里这些按 0 元进价记账，之前卖掉的也按 0 元算成本") }
        .confirmSheet(item: Binding(get: { staleAsk }, set: { if $0 == nil { fill.recount() } }), page: .products) { a in
            ConfirmPanel(title: "账上现在是 \(a.qty) \(fill.unit)",
                         message: "刚才别的手机又记了账。你数的 \(fill.counted) \(fill.unit)还对吗？",
                         confirmTitle: "对，就是 \(fill.counted) \(fill.unit)", cancelTitle: "再数一下", mode: .neutral,
                         confirmStyle: .dark, confirmId: "costFill.stale.ok", cancelId: "costFill.stale.recount",
                         busy: fill.phase == .submitting,
                         onConfirm: { Task { await fill.confirmStale() } },
                         onCancel: { fill.recount() })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.costFill")
    }

    private var saveTitle: String {
        switch fill.phase {
        case .submitting: "正在存…"
        case .alreadyFilled: "知道了，回去"
        default: "存好"
        }
    }

    private var staleAsk: ReviewProductView.StaleAsk? {
        if case .stale(let q, let v) = fill.phase { return .init(qty: q, ver: v) }
        return nil
    }

    private var nameRow: some View {
        HStack(spacing: 12) {
            Thumb(initial: ProductNaming.isPlaceholder(fill.product.name) ? nil : fill.product.name.first.map(String.init),
                  ref: Thumb.ref(fill.product), size: 64, fill: Tokens.Palette.line.opacity(0.6))
            Text(fill.product.name)
                .font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 「现在店里有几瓶」：－ 数字 ＋。数字是输入框（数字键盘），点了直接填；加减一个
    private var countRow: some View {
        let title = Text("现在店里有几\(fill.unit)").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
        return ViewThatFits(in: .horizontal) {
            HStack {
                title
                Spacer(minLength: 8)
                counter
            }
            VStack(alignment: .leading, spacing: 6) {
                title
                counter
            }
        }
    }

    private var counter: some View {
        HStack(spacing: 6) {
            stepButton("minus", label: "少一\(fill.unit)", id: "costFill.counted.minus", enabled: fill.counted > 0) { if fill.counted > 0 { fill.counted -= 1 } }
            TextField("", text: Binding(get: { fill.countedText }, set: { fill.countedText = $0 }))
                .font(TypeScale.number(Tokens.FixedFontSize.stepperCompact))
                .foregroundStyle(Tokens.Palette.ink)
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .focused($focus, equals: .counted)
                .frame(minWidth: 72, maxWidth: 170, minHeight: Tokens.Size.minHitTarget)
                .minimumScaleFactor(0.6)
                .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(focus == .counted ? Tokens.Palette.ink : Tokens.Palette.line, lineWidth: 2))
                .accessibilityLabel("现在店里有几\(fill.unit)")
                .accessibilityIdentifier("costFill.counted")
            stepButton("plus", label: "多一\(fill.unit)", id: "costFill.counted.plus",
                       enabled: fill.counted < ReviewProductModel.maxCounted) {
                if fill.counted < ReviewProductModel.maxCounted { fill.counted += 1 }
            }
        }
    }

    private func stepButton(_ symbol: String, label: String, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        let d = QuantityStepper.diameter(compact: true)
        return Button { focus = nil; action() } label: {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Tokens.Palette.ink)
                .frame(width: d, height: d)
                .background(Circle().fill(Tokens.Palette.card))
                .overlay(Circle().strokeBorder(Tokens.Palette.ink, lineWidth: 2))
                .frame(width: QuantityStepper.hitSize(compact: true), height: QuantityStepper.hitSize(compact: true))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        // 到头了只变淡、不置灰（按了什么都不做；全页面遍历不把它当成点不了的入口）
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}
