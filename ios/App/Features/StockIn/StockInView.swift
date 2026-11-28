import ShopCore
import SwiftUI
import UIKit

/// 进货页（06a / 06b / 06c；布局按扫码页布局方案改过）。
///
/// 从上到下：靛青顶栏（返回、进货、N 笔待传）→ 上方内容区 → 底部相机区（取景框 + 手电筒 / 手输条码）。
/// - 还没扫到：内容区一句「扫一下送来的货」
/// - 扫到了：内容区变商品卡（品名、规格、「－ 数量 ＋」、进价、蓝卡、到期日区）+ 钉在卡片下沿的「确认入库」；
///   相机区压暗写「已扫到，先确认上面这件」，相机来的码不收；确认入库或「重新扫」后自动恢复
/// - 要填数（点进价、数量旁的键盘、年月日）：换成键盘表单，相机区收起让位；「收起」回到商品卡。
///   「确认入库」任何字号下都固定在底部可见；填年月日时换成「填好了」（06c），按了收起键盘。
/// 扫码枪随时可扫：换一个码就换一个商品（没记的输入作废）。页面上没有系统键盘的输入框，扫码枪的数字不会打进框里。
struct StockInView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var model: StockInModel
    @State private var permission: CameraPermission
    @State private var hub = ScanHub(feedback: ScanFeedback.shared)
    @State private var torchOn = false
    @State private var showManual = false
    /// S22d：商品卡上点了商品图，换图的页
    @State private var replaceImage = false
    @State private var fedFixture = false
    /// 商品卡态要露全的高度：顶栏、商品卡 +「进了几箱」+ 进价、钉在下面的蓝卡 +「确认入库」（黄总 11/28：蓝卡被按钮挡住半截，
    /// 进价也露不全）。取景框按 `ScanLayout.minTop` 往下沉、收矮（最矮 72pt）给它们让地方，和卖出页同一套
    @State private var modeBarHeight: CGFloat = 0
    @State private var cardEssentialHeight: CGFloat = 0
    @State private var cardBottomHeight: CGFloat = 0
    private let fixture: SellFixture

    init(db: LocalDB, clock: @escaping () -> Date, fixture: SellFixture) {
        _model = State(initialValue: StockInModel(db: db, clock: clock))
        _permission = State(initialValue: CameraPermission(forced: fixture.camera))
        self.fixture = fixture
    }

    private var covered: Bool { showManual || model.registerCode != nil || model.confirmZeroCost || model.confirmDate || replaceImage }

    /// 商品卡在、还没确认：相机区压暗、相机来的码不收（扫码页布局方案第 4 条；扫码枪、手输照常换商品）
    private var holding: Bool { model.conversion != nil }
    /// 相机区收起让位：自家键盘出来时（填数量 / 单价 / 年月日）；系统辅助字号下商品卡在的时候也收起（卡上的东西放不下）。
    /// 收起只是高度变 0、相机暂停，不从视图树里拿掉：再展开时不用重建相机会话
    private var cameraCollapsed: Bool { holding && (model.active != nil || typeSize.isAccessibilitySize) }

    var body: some View {
        GeometryReader { geo in
            // 商品卡在的时候取景框压暗、不识别，收小到屏高 16%（连同按钮沉到底部），给上面的卡片多留地方
            let cardTop = holding && model.active == nil ? modeBarHeight + cardEssentialHeight + cardBottomHeight : 0
            let layout = ScanLayout(size: geo.size, insets: geo.safeAreaInsets, compact: holding || typeSize.isAccessibilitySize,
                                    minTop: cardTop.rounded(.up))
            // 取景框收到最矮还放不下（大字、屏幕矮）：相机区整个收起，和辅助字号一样；扫码枪照常换商品，「重新扫」回来
            let collapsed = cameraCollapsed || (cardTop > 0 && cardTop > geo.size.height - layout.bandHeight)
            VStack(spacing: 0) {
                ModeBar(title: "进货", mode: .stock, pendingCount: app.figures.pendingCount, onBack: { dismiss() })
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { modeBarHeight = $0 }
                if model.conversion == nil {
                    emptyHint.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.active == nil {
                    card
                } else {
                    form
                }
                CameraStrip(hub: hub, permission: permission, paused: covered || collapsed, torchOn: torchOn,
                            layout: layout, holding: holding, onTorch: toggleTorch, onManual: { showManual = true })
                    .frame(height: collapsed ? 0 : nil, alignment: .top)
                    .opacity(collapsed ? 0 : 1)
                    .accessibilityHidden(collapsed)
                    .allowsHitTesting(!collapsed)
            }
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .overlay(alignment: .top) { if let n = model.notice { noticeBanner(n).padding(.top, 60) } }
        .overlay(alignment: .bottomLeading) { probe }
        .scannerInput(hub, active: !covered)
        .refreshesCameraPermission(permission)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Route.stockIn.pageId)
        .navigationDestination(isPresented: $showManual) {
            ManualCodeView(db: model.db, mode: .stock, pendingCount: app.figures.pendingCount, fixture: fixture.manual) { code in
                showManual = false
                model.accepting = true
                hub.receive(code, from: .manual)
            }
        }
        // 进货中遇到新商品：04a → 必须走完 04b（从进货进来没有「存好，接着卖」）；或 05 挂成整箱后接着进货
        .navigationDestination(item: $model.registerCode) { req in
            NewProductView(db: model.db, barcode: req.code, mode: .stock, quick: false,
                           canLinkPack: app.capabilities.canSend(.barcodeLink),
                           lookup: app.nameLookup(offline: fixture.offline), pendingCount: app.figures.pendingCount,
                           suggestedProduct: nil, fixture: fixture.newProduct,
                           changes: app.imageChanges) { outcome in
                model.finishRegistration(outcome)
            }
        }
        .sheet(isPresented: $replaceImage) {
            if let conv = model.conversion, let changes = app.imageChanges {
                ReplaceImageSheet(productId: conv.product.id, barcode: conv.barcode.barcode, changes: changes)
            }
        }
        .alert("进价是 0 元，确定吗？", isPresented: Binding(get: { model.confirmZeroCost },
                                                       set: { if !$0 { model.cancelZeroCost() } })) {
            Button("确定，是 0 元") { model.commit(confirmedZero: true) }
            Button("再改改", role: .cancel) { model.cancelZeroCost() }
        } message: {
            Text("这批货按 0 元进价记账")
        }
        .alert("日子对吗？", isPresented: Binding(get: { model.confirmDate }, set: { if !$0 { model.cancelDate() } })) {
            Button("没错，就这样记") { model.commit(confirmedZero: true, confirmedDate: true) }
            Button("再改改", role: .cancel) { model.cancelDate() }
        } message: {
            Text(model.dateWarning ?? "")
        }
        .onAppear {
            let appModel = app
            model.onPendingChange = { _ in appModel.refreshPending() }
            model.canRegister = appModel.capabilities.has(.fullRegister)
            let model = model
            hub.handler = { model.handle($0) }
            hub.onSeveralCodes = { model.showOneAtATime() }
            model.onRegistered = { [weak hub] in hub?.markRecorded($0) }
            model.onCardClosed = { [weak hub] in hub?.inputResumed() }
            model.accepting = !covered
        }
        .onChange(of: covered) { _, c in model.accepting = !c }
        .onDisappear { if torchOn { _ = Torch.set(false); torchOn = false } }
        .task { await feedFixture() }
        .task(id: model.noticeSeq) { await autoDismissNotice() }
    }

    private var emptyHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "shippingbox").font(.system(size: 40, weight: .semibold)).foregroundStyle(Tokens.Palette.stock)
                .accessibilityHidden(true)
            Text("扫一下送来的货").font(TypeScale.title).foregroundStyle(Tokens.Palette.ink)
            Text("整箱、整条的码按整箱算；扫码枪也行").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stockIn.empty")
    }

    // MARK: 商品卡（扫到之后、键盘没出来时；下面是压暗的取景框）

    /// 扫码页布局方案第 4 条：上方内容区变商品卡片——品名、规格、大号「－ 数量 ＋」、进价、蓝卡（管保质期的还有到期日区），
    /// 「确认入库」钉在卡片下沿、取景框上面。点进价 / 数量旁的键盘 / 年月日，换成下面的键盘表单，相机区收起
    private var card: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 12) {
                        productCard
                        stepperRow
                        costBox
                    }
                    // 上下留白（14 + 10）一起算进去
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { cardEssentialHeight = $0 + 24 }
                    if model.showsExpiry { expirySection }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("stockIn.scroll")
            // 蓝卡钉在滚动区外、「确认入库」上面：任何字号下都整块看得见，不会被按钮挡住半截（黄总 11/28 测试反馈）
            VStack(spacing: 0) {
                // 记不上的原因（例如没填进价）跟着钉在底部，点了「确认入库」一定看得见
                if let p = model.problem {
                    Text(p).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.sell)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("stockIn.problem")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.top, 6)
                }
                blueCardView(compact: true)
                    .dynamicTypeSize(...DiscountPanel.labelCap)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                commitButton
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
            }
            .background(Tokens.Palette.paper)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { cardBottomHeight = $0 }
        }
    }

    /// 「进了几箱　－ 5 ＋　⌨」：步进器加减一箱；键盘按钮打开自家键盘直接填（第一个数字替换原来的数）
    private var stepperRow: some View {
        let stepper = HStack(spacing: 8) {
            QuantityStepper(value: Binding(get: { Int(model.qtyText) ?? 0 }, set: { model.setPackCount($0) }),
                            range: 1...Int(Limits.maxPackCount))
                .accessibilityIdentifier("stockIn.stepper")
            Button { model.focus(.qty) } label: {
                Image(systemName: "keyboard").font(.system(size: 22, weight: .semibold)).foregroundStyle(Tokens.Palette.stock)
                    .frame(width: Tokens.Size.minHitTarget, height: Tokens.Size.minHitTarget)
                    .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.key).strokeBorder(Tokens.Palette.stock, lineWidth: 2))
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .accessibilityLabel("键盘填\(model.qtyLabel.dropFirst(2))")
            .accessibilityIdentifier("stockIn.qty")
        }
        return ViewThatFits(in: .horizontal) {
            HStack { Text(model.qtyLabel).font(TypeScale.title.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                Spacer(minLength: 8); stepper }
            VStack(alignment: .leading, spacing: 6) {
                Text(model.qtyLabel).font(TypeScale.title.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                stepper
            }
        }
    }

    private var commitButton: some View {
        PrimaryButton("确认入库", systemImage: "checkmark", mode: .stock) { model.commit() }
            .disabled(!model.canCommit)
            .accessibilityIdentifier("stockIn.commit")
    }

    // MARK: 表单

    private var form: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    productCard
                    fields.id("fields")
                    if let p = model.problem {
                        Text(p).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.sell)
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("stockIn.problem")
                    }
                    if model.showsExpiry { expirySection }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("stockIn.scroll")
            // 放不下时把正在填的那一格滚到看得见的地方（商品卡往上滚，「记好了」里会再报一次商品名）：
            // 填数量 / 单价时是这两格，填年月日时是日期格
            .onAppear { scroll(proxy) }
            .onChange(of: model.active) { _, _ in scroll(proxy) }
            .onChange(of: model.conversion) { _, _ in scroll(proxy) }
            }
            // 蓝卡钉在键盘上面：任何字号下填数时都看得见一共多少、入账多少（06a）
            if !model.editingDate {
                blueCard
                    .dynamicTypeSize(...DiscountPanel.labelCap)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
            }
            if model.active != nil {
                Keypad(showsDot: model.keypadShowsDot) { model.key($0) }
                    .accessibilityIdentifier("stockIn.keypad")
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }
            Group {
                if model.editingDate {
                    PrimaryButton("填好了", mode: .stock) { model.doneEditing() }
                        .accessibilityIdentifier("stockIn.doneEditing")
                } else {
                    // 填数量 / 单价：「收起」回到商品卡（相机区重新展开、仍压暗），或者直接「确认入库」
                    HStack(spacing: 12) {
                        PrimaryButton("收起", mode: .stock, style: .ghost, size: .regular) { model.doneEditing() }
                            .frame(width: 120)
                            .accessibilityIdentifier("stockIn.hideKeypad")
                        commitButton
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Tokens.Palette.paper)
            // 底部按钮的高度先保住，放不下时让上面的表单滚动、压缩（PR #31 Codex 2）
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let f = model.active else { return }
        let target = [.qty, .cost].contains(f) ? "fields" : "dates"
        DispatchQueue.main.async { proxy.scrollTo(target, anchor: .bottom) }
    }

    private var productCard: some View {
        HStack(alignment: .top, spacing: 14) {
            productThumb
            VStack(alignment: .leading, spacing: 4) {
                Text(model.product?.name ?? "").font(.system(size: 26, weight: .bold)).foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stockIn.name")
                Text(model.cardSubtitle).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stockIn.subtitle")
                if let b = model.packBadge {
                    Text(b).font(TypeScale.secondary.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Tokens.Palette.tag, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
                        .accessibilityIdentifier("stockIn.badge")
                }
            }
            Spacer(minLength: 0)
            Button { model.clear() } label: {
                Text("重新扫").font(TypeScale.secondary.weight(.semibold)).foregroundStyle(Tokens.Palette.stock)
                    .frame(minWidth: Tokens.Size.minHitTarget, minHeight: Tokens.Size.minHitTarget)
            }
            .accessibilityIdentifier("stockIn.rescan")
        }
        .padding(14)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.ink, lineWidth: 2.5))
    }

    /// 商品图：家用、开关开着时点一下换图（重新选、重新拍、从相册选，S22d）；右下角一个小相机
    @ViewBuilder private var productThumb: some View {
        let thumb = Thumb(initial: model.product.flatMap { ProductNaming.isPlaceholder($0.name) ? nil : $0.name.first.map(String.init) },
                          ref: Thumb.ref(model.product), size: 64)
        if app.imageChanges != nil, model.conversion != nil {
            Button { replaceImage = true } label: {
                thumb.overlay(alignment: .bottomTrailing) {
                    Image(systemName: "camera.circle.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white, Tokens.Palette.stock)
                        .offset(x: 6, y: 6)
                }
                .frame(minWidth: Tokens.Size.minHitTarget, minHeight: Tokens.Size.minHitTarget)
            }
            .buttonStyle(PressDimStyle())
            .accessibilityLabel("换商品图")
            .accessibilityIdentifier("stockIn.image")
        } else {
            thumb
        }
    }

    private var fields: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 14) { qtyBox; costBox }
            VStack(alignment: .leading, spacing: 12) { qtyBox; costBox }
        }
    }

    private var qtyBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            label(model.qtyLabel)
            inputBox(model.qtyText, field: .qty, placeholder: "0").accessibilityIdentifier("stockIn.qty")
        }
    }

    private var costBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            label(model.costLabel)
            inputBox(model.cost.text, field: .cost, placeholder: "¥0", prefix: "¥").accessibilityIdentifier("stockIn.cost")
        }
    }

    private func inputBox(_ text: String, field: StockInModel.Field, placeholder: String, prefix: String? = nil) -> some View {
        let on = model.active == field
        return Button { model.focus(field) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                if let prefix, !text.isEmpty { Text(prefix).font(TypeScale.number(24)) }
                Text(text.isEmpty ? placeholder : text).font(TypeScale.number(40))
                    .foregroundStyle(text.isEmpty ? Tokens.Palette.mute : Tokens.Palette.ink)
                if on { Rectangle().fill(Tokens.Palette.stock).frame(width: 2.5, height: 36).accessibilityHidden(true) }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Tokens.Palette.ink)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(on ? Tokens.Palette.stock : Tokens.Palette.line, lineWidth: on ? 2.5 : 2))
        }
        .buttonStyle(.plain)
        .accessibilityValue(text)
    }

    /// 蓝卡：一共 / 入账多少、每个进价 / 加上原来的平均（预计）
    private var blueCard: some View { blueCardView(compact: false) }

    /// `compact`：商品卡态钉在「确认入库」上方时用，省掉顶上的商品名（商品卡就在上面）和没填时的说明行，
    /// 给上面的数量、进价多留地方
    private func blueCardView(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // 大字 / 最大辅助字号下商品卡会滚出首屏：蓝卡顶上带一行商品名，填钱时看得见是哪一样（PR #31 Fable 建议 1，同 S18-3）
            if !compact, typeSize >= .xxxLarge, let p = model.product {
                Text(p.name).font(TypeScale.secondary.weight(.semibold)).foregroundStyle(Tokens.Palette.ink2)
                    .lineLimit(2).truncationMode(.middle)
                    .accessibilityIdentifier("stockIn.cardName")
            }
            HStack(alignment: .lastTextBaseline) {
                Text("一共").font(TypeScale.title).foregroundStyle(Tokens.Palette.ink)
                Spacer(minLength: 8)
                Text(model.totalText ?? "¥0.00").font(TypeScale.price).minimumScaleFactor(0.6).lineLimit(1)
                    .foregroundStyle(model.totalText == nil ? Tokens.Palette.mute : Tokens.Palette.ink)
                    .accessibilityIdentifier("stockIn.total")
            }
            if let l = model.entryLine {
                Text(l).font(TypeScale.body).foregroundStyle(Tokens.Palette.ink).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stockIn.entryLine")
            } else if !compact {
                Text("填上\(model.qtyLabel.dropFirst(2))和进价，这里算总价")
                    .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if let a = model.averageLine {
                Text(a).font(TypeScale.body).foregroundStyle(Tokens.Palette.ink).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stockIn.average")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.stockTint, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    // MARK: 保质期（06b / 06c）

    private var expirySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().overlay(Tokens.Palette.line)
            ViewThatFits(in: .horizontal) {
                HStack { expiryTitle; Spacer(); unknownButton }
                VStack(alignment: .leading, spacing: 6) { expiryTitle; unknownButton }
            }
            if model.expiryUnknown {
                Text("这批的到期日先不填，以后进货时再填").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("stockIn.expiryUnknownNote")
            } else {
                if !model.editingDate { modePicker }
                dateBoxes.id("dates")
                if model.editingDate {
                    Text("年份默认今年；月、日填满两位自动跳下一格").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.expiryMode == .produced && !model.editingDate || model.active == .months { monthsRow }
                if model.expiryMode == .produced && !model.editingDate { computedRow }
            }
        }
    }

    private var expiryTitle: some View {
        Text("这批的保质期").font(TypeScale.title.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
    }

    private var unknownButton: some View {
        Button { model.expiryUnknown.toggle(); if model.expiryUnknown { model.doneEditing() } } label: {
            Text(model.expiryUnknown ? "还是填一下" : "不知道，先不填").font(TypeScale.body.weight(.semibold)).underline()
                .foregroundStyle(Tokens.Palette.ink).frame(minHeight: Tokens.Size.minHitTarget)
        }
        .accessibilityIdentifier("stockIn.expiryUnknown")
    }

    private var modePicker: some View {
        HStack(spacing: 4) {
            modeChip("直接填到期日", .direct)
            modeChip("填生产日期", .produced)
        }
        .padding(4)
        .background(Tokens.Palette.line.opacity(0.7), in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    private func modeChip(_ title: String, _ m: StockInModel.ExpiryMode) -> some View {
        let on = model.expiryMode == m
        return Button { model.expiryMode = m } label: {
            Text(title).font(TypeScale.body.weight(on ? .bold : .regular)).foregroundStyle(Tokens.Palette.ink)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: Tokens.Size.minHitTarget)
                .background(on ? Tokens.Palette.card : .clear, in: RoundedRectangle(cornerRadius: Tokens.Radius.card - 4))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(m == .direct ? "stockIn.modeDirect" : "stockIn.modeProduced")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var dateBoxes: some View {
        HStack(spacing: 10) {
            dateBox(model.year, "年", .year, placeholder: "年")
            dateBox(model.month, "月", .month, placeholder: "")
            dateBox(model.day, "日", .day, placeholder: "")
        }
    }

    private func dateBox(_ text: String, _ unit: String, _ field: StockInModel.Field, placeholder: String) -> some View {
        let on = model.active == field
        return Button { model.focus(field) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(text.isEmpty ? placeholder : text).font(TypeScale.number(36)).foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1).minimumScaleFactor(0.6)
                if on { Rectangle().fill(Tokens.Palette.stock).frame(width: 2.5, height: 30).accessibilityHidden(true) }
                Text(unit).font(.system(size: 17)).foregroundStyle(Tokens.Palette.ink2)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(on ? Tokens.Palette.stock : Tokens.Palette.line, lineWidth: on ? 2.5 : 2))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("stockIn.\(field)")
        .accessibilityValue(text)
    }

    private var monthsRow: some View {
        HStack {
            Text(model.monthsText.isEmpty ? "保质期还没填几个月" : "保质期 \(model.monthsText) 个月")
                .font(TypeScale.body).foregroundStyle(Tokens.Palette.ink).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("stockIn.months")
            Spacer()
            Button { model.focus(.months) } label: {
                Text("改").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                    .frame(minWidth: Tokens.Size.minHitTarget, minHeight: Tokens.Size.minHitTarget)
                    .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.key).strokeBorder(Tokens.Palette.ink, lineWidth: 2))
            }
            .accessibilityIdentifier("stockIn.editMonths")
        }
    }

    private var computedRow: some View {
        HStack {
            Text("算出来到期").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink)
            Spacer()
            Text(model.computedExpiry?.description ?? "—").font(TypeScale.number(34)).foregroundStyle(Tokens.Palette.ink)
                .accessibilityIdentifier("stockIn.computed")
        }
        .padding(.horizontal, 18)
        .frame(minHeight: 64)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.stock, lineWidth: 2))
    }

    private func label(_ s: String) -> some View {
        Text(s).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2).fixedSize(horizontal: false, vertical: true)
    }

    private func noticeBanner(_ n: StockInModel.Notice) -> some View {
        Banner(kind: n.isError ? .alert : .soft, text: n.text,
               systemImage: n.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
            .padding(.horizontal, 20)
            .accessibilityIdentifier("stockIn.notice")
    }

    private func toggleTorch() {
        if let now = Torch.set(!torchOn) { torchOn = now }
    }

    private func autoDismissNotice() async {
        guard model.notice != nil, !fixture.holdDone else { return }
        let seq = model.noticeSeq
        try? await Task.sleep(for: .seconds(4))
        if !Task.isCancelled { model.dismissNotice(seq: seq) }
    }

    @ViewBuilder private var probe: some View {
        #if DEBUG
        if fixture.probe {
            let text = StockInProbe.describe(db: model.db, commits: model.commitCount)
            Text(text)
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .frame(width: 1, height: 1)
                .accessibilityLabel(text)
                .accessibilityIdentifier("debug.ledger")
        }
        #endif
    }

    /// 测试夹具（只在 Debug 有内容）：喂码、预填数量 / 单价 / 到期日、选中某一格、自动按「记进货」
    private func feedFixture() async {
        guard !fedFixture else { return }
        fedFixture = true
        let (fixture, hub, model) = (fixture, hub, model)
        Task { @MainActor in
            #if DEBUG
            if let scanner = fixture.scanner { await scanner.run(into: hub) }
            let f = fixture.stockIn
            if model.conversion != nil {
                model.fill(qty: f.qty, cost: f.cost)
                if let m = f.expiryMode { model.expiryMode = m == "direct" ? .direct : .produced }
                if let d = f.date { model.fillDate(d, months: f.months) } else if let m = f.months { model.fillDate("", months: m) }
                if f.unknown { model.expiryUnknown = true }
                if let fld = f.field { model.active = fld == "none" ? nil : StockInFixture.field(fld) }
                if f.commit {
                    try? await Task.sleep(for: .milliseconds(200))
                    model.commit(confirmedZero: f.confirmZero)
                }
            }
            #endif
        }
    }
}

/// 进货页的测试夹具（`-uiStockQty 5 -uiStockCost 48 -uiStockMode direct|produced -uiStockDate 2026-11-12
/// -uiStockMonths 6 -uiStockField qty|cost|year|month|day|months|none -uiStockUnknown -uiStockCommit -uiStockConfirmZero`）
struct StockInFixture: Equatable, Sendable {
    var qty: String?
    var cost: String?
    var expiryMode: String?
    var date: String?
    var months: String?
    var field: String?
    var unknown = false
    var commit = false
    var confirmZero = false
    static let none = StockInFixture()

    static func field(_ s: String) -> StockInModel.Field? {
        switch s {
        case "qty": .qty
        case "cost": .cost
        case "year": .year
        case "month": .month
        case "day": .day
        case "months": .months
        default: nil
        }
    }
}

#if DEBUG
/// 进货页的调试探针：outbox 里的进货 op（件数、换算、每件单价、到期日）和临时库存，UI 测试按 `key=value` 读
enum StockInProbe {
    static func describe(db: LocalDB, commits: Int) -> String {
        do {
            let ops = try db.allOutbox().filter { $0.type == .stockIn }
            var parts = ["stockIns=\(ops.count)", "commits=\(commits)"]
            if let last = ops.last,
               let obj = try JSONSerialization.jsonObject(with: last.opJSON) as? [String: Any],
               let p = obj["payload"] as? [String: Any] {
                parts.append("lastPackCount=\(p["pack_count"] ?? "")")
                parts.append("lastPackQty=\(p["pack_qty"] ?? "")")
                parts.append("lastUnitCost=\(p["unit_cost_fen"] ?? "")")
                parts.append("lastExpiry=\(p["expiry_date"] ?? "none")")
                if let id = (p["product_id"] as? String).flatMap(UUID.init(uuidString:)), let s = try db.displayStock(id) {
                    parts.append("lastStock=\(s.qty)")
                }
            }
            return (parts + SellProbe.registrationCounts(db)).joined(separator: ";")
        } catch {
            return "error=\(error)"
        }
    }
}
#endif
