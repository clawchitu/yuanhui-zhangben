import ShopCore
import SwiftUI

/// 22「进价记错了？点这里改」点开的「改进价」（§14 H11）：上面一张卡写清楚改的是哪一次进货（哪天、几箱、当时记的每箱多少钱），
/// 下面填应该是多少钱（不预填旧价），点「改成这个价」→ 确认框 →「确定改」。必须联网。仅家用（22 只有家用有）。
struct CostEditLoader: View {
    @Environment(AppModel.self) private var model
    let product: Product
    let target: RepriceTarget
    @State private var edit: CostEditModel?

    var body: some View {
        Group {
            if let edit { CostEditView(edit: edit) } else { Tokens.Palette.paper.ignoresSafeArea() }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task {
            guard edit == nil else { return }
            let fixed = model.fixedNow
            edit = CostEditModel(db: model.db, product: product, target: target, backend: model.makeRepriceBackend(),
                                 now: { fixed ?? Date() })
        }
    }
}

struct CostEditView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var edit: CostEditModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ModeBar(title: "改进价", pendingCount: model.figures.pendingCount, offline: model.offline, onBack: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    nameRow
                    if case .done(let avg, let held) = edit.phase { doneCard(avg, held: held) } else { form }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("好了") { focused = false }.font(TypeScale.body.weight(.bold)).accessibilityIdentifier("costEdit.keyboardDone")
                }
            }
            PrimaryButton(saveTitle, mode: .neutral, style: .dark) {
                focused = false
                if case .done = edit.phase { dismiss(); return }
                edit.tapSave(offline: model.offline)
            }
            .disabled(edit.phase == .submitting)
            .accessibilityIdentifier("costEdit.save")
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Tokens.Palette.paper)
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .alert("进价是 0 元，确定吗？", isPresented: Binding(get: { edit.zeroAsk }, set: { if !$0 { edit.cancelZero() } })) {
            Button("确定，是 0 元") { edit.acceptZero(offline: model.offline) }
            Button("再改改", role: .cancel) { edit.cancelZero() }
        } message: { Text("这次进的货按 0 元进价算") }
        .confirmSheet(item: Binding(get: { edit.asking }, set: { if $0 == nil { edit.cancelAsk() } }), page: .products) { a in
            ConfirmPanel(title: "每\(edit.perUnit) ¥\(edit.oldCostText) 改成 ¥\(Money.yuanString(Int(a.fen)))？",
                         message: edit.summary + (edit.askFarOff ? "\n和原来差得很多，再看一眼有没有打错" : ""),
                         confirmTitle: "确定改", cancelTitle: "不改了", mode: .neutral,
                         confirmStyle: .dark, confirmId: "costEdit.confirm.ok", cancelId: "costEdit.confirm.cancel",
                         onConfirm: { Task { await edit.confirm() } },
                         onCancel: { edit.cancelAsk() })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.costEdit")
    }

    private var saveTitle: String {
        switch edit.phase {
        case .submitting: "正在改…"
        case .done: "好了，回去"
        case .editing: "改成这个价"
        }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(edit.summary).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text("当时记的每\(edit.perUnit) ¥\(edit.oldCostText)").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.line, lineWidth: 2))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("costEdit.target")
        VStack(alignment: .leading, spacing: 6) {
            Text("每\(edit.perUnit)应该是多少钱").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
            YuanField(text: Binding(get: { edit.cost.text }, set: { edit.cost = YuanInput($0) }), prompt: "要填",
                      focused: focused, id: "costEdit.cost")
                .focused($focused)
        }
        Text("改了以后，店里现有的货按新价算。已经卖掉的，少算的成本补记在今天。以前的账不动。")
            .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("costEdit.note")
        if model.offline {
            Text("要联网才能改进价，连上网再点")
                .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
                .accessibilityIdentifier("costEdit.offline")
        }
        if let e = edit.error {
            Text(e).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.sell)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("costEdit.error")
        }
    }

    private func doneCard(_ avg: String?, held: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 28, weight: .bold)).accessibilityHidden(true)
                Text(held ? "交上去了" : "改好了").font(TypeScale.title.weight(.bold))
            }
            .foregroundStyle(Tokens.Palette.ink)
            Text(held ? "这台手机被退出过，要等家里的手机点了确认才算数"
                      : (avg.map { "平均进价现在是 ¥\($0)" } ?? "进价已经按新的算了"))
                .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.ink, lineWidth: 2.5))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("costEdit.done")
    }

    private var nameRow: some View {
        HStack(spacing: 12) {
            Thumb(initial: ProductNaming.isPlaceholder(edit.product.name) ? nil : edit.product.name.first.map(String.init),
                  ref: Thumb.ref(edit.product), size: 64, fill: Tokens.Palette.line.opacity(0.6))
            Text(edit.product.name)
                .font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
