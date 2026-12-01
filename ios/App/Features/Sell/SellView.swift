import ShopCore
import SwiftUI
import UIKit

/// 卖出页（03 / 03b / 03c / 03d / 24b / 27a；布局按扫码页布局方案改过）。
///
/// 从上到下：朱红顶栏（返回、卖出、N 笔待传）→ 整单清单（最新扫的在最上面、价签黄底高亮，每行可改件数、可删；
/// 空篮是虚线框，§14 H03）
/// → 结算条（一共几件、抹零 / 改总价、要收、收好钱了，记账）→ 相机区（取景框 + 手电筒 / 手输条码，常开，扫到不暂停，
/// 同码 1.5 秒去重连续扫）。结算条夹在购物篮和取景框之间、不随购物篮滚动：系统最大辅助字号下总价和记账按钮也完整可见。
/// 屏幕常亮（`isIdleTimerDisabled`）只在这一页打开，离开就关。
struct SellView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var model: SellModel
    @State private var permission: CameraPermission
    /// 卖出页自己的扫码汇合点；提示音全 App 共用一个（`ScanFeedback.shared`，§14 S14-3 ⑪）
    @State private var hub = ScanHub(feedback: ScanFeedback.shared)
    @State private var torchOn = false
    @State private var showManual = false
    @State private var showDiscount = false
    /// 正在本单改价的那一行（§14 H04）
    @State private var priceLine: Basket.Line?
    @State private var fedFixture = false
    /// 量出来的：顶栏、结算条、清单最上面两行的高度。相机区按它们让出清单的高度
    @State private var modeBarHeight: CGFloat = 0
    @State private var checkoutHeight: CGFloat = 0
    @State private var topRowHeight: CGFloat = 0
    @State private var secondRowHeight: CGFloat = 0
    /// 屏幕矮（iPhone SE）+ 大字时最上面那一行放不下（t-20，真机 11/26 同款）：这一行的名称收几档。
    /// 0 = 原样（长名换行到底）；1 = 名称最多两行；2 = 名称一行。按行 id 记，换了最上面那一行才从 0 重新量，不来回跳
    @State private var topFit: (line: UUID?, level: Int) = (nil, 0)
    /// 最上面那一行最多能有多高：取景框收到最矮（72pt）时，顶栏、清单上留白、结算条之外剩下的
    @State private var topRowBudget: CGFloat = .infinity
    private let fixture: SellFixture

    init(db: LocalDB, fixture: SellFixture) {
        _model = State(initialValue: SellModel(db: db))
        _permission = State(initialValue: CameraPermission(forced: fixture.camera))
        self.fixture = fixture
    }

    /// 推到手输条码页、抹零面板盖着时：相机停、扫码枪不接、扫到的码不收。
    /// 面板 / 手输页一关，`covered` 变回假：`HIDKeyCaptureView.isActive` 变真时当场 `reclaim()` 抢回第一响应者
    /// （不只靠键盘收起的通知），关掉后不点屏幕直接扣扳机照样进（§14 S14-4）
    private var covered: Bool { showManual || showDiscount || priceLine != nil || model.registerCode != nil }

    /// 最上面那一行比能给的高度高（结算条会盖住加减按钮）：名称收一档，量了还高再收一档，最多收到一行
    private func fitTopRow() {
        guard let id = model.displayLines.first?.id, topRowHeight > 0 else { return }
        if topFit.line != id { topFit = (id, 0) }
        topFit.level = Self.nextNameFit(level: topFit.level, rowHeight: topRowHeight, budget: topRowBudget)
    }

    /// 名称档位：这一行比能给的高度高就收一档，最多收到 2（一行）；放得下就不动（只收不放，免得来回跳）
    nonisolated static func nextNameFit(level: Int, rowHeight: CGFloat, budget: CGFloat) -> Int {
        rowHeight > budget + 0.5 && level < 2 ? level + 1 : level
    }

    /// 相机区上沿至少要在哪：顶栏 + 清单上留白 + 最上面两行（只有一行时就一行）+ 结算条。取景框收矮让出来，
    /// 前两行（刚扫的和上一件）整行露在结算条上面，不用滚，看得到这一单（§14 H03，取代 S16-13）。
    /// 取景框最矮 72pt：两行放不下时 ScanLayout 收到 72pt 为止，第一行（比两行矮）照样整行露出来。空篮不要求
    private var reservedTop: CGFloat {
        guard model.focusLine != nil, topRowHeight > 0 else { return 0 }
        let rows = model.basket.lines.count >= 2 && secondRowHeight > 0
            ? topRowHeight + Self.rowSpacing + secondRowHeight : topRowHeight
        return modeBarHeight + Self.basketTopPadding + rows + checkoutHeight
    }

    /// 取景框收小（屏高 16%）：清单到第 2 行、或系统辅助字号下，让上面的清单多露几行（扫码页布局方案第 5 条，H03 改成 2 行起）
    private var compactFinder: Bool { model.basket.lines.count >= 2 || typeSize.isAccessibilitySize }

    var body: some View {
        GeometryReader { geo in
            let layout = ScanLayout(size: geo.size, insets: geo.safeAreaInsets, compact: compactFinder, minTop: reservedTop)
            let budget = ScanLayout.maxTop(height: geo.size.height) - modeBarHeight - Self.basketTopPadding - checkoutHeight
            VStack(spacing: 0) {
                ModeBar(title: "卖出", mode: .sell, pendingCount: app.figures.pendingCount, onBack: { dismiss() })
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { modeBarHeight = $0 }
                basketArea
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .top) { if let n = model.notice { noticeBanner(n) } }
                CheckoutPanel(model: model, onDiscount: { showDiscount = true })
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { checkoutHeight = $0 }
                CameraStrip(hub: hub, permission: permission, paused: covered, torchOn: torchOn, layout: layout,
                            onTorch: toggleTorch, onManual: { showManual = true })
            }
            .animation(.easeOut(duration: 0.2), value: compactFinder)
            .onChange(of: budget, initial: true) { _, b in topRowBudget = b; fitTopRow() }
        }
        .onChange(of: topRowHeight) { _, _ in fitTopRow() }
        .onChange(of: model.displayLines.first?.id) { _, id in if id != topFit.line { topFit = (id, 0) } }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .animation(.easeOut(duration: 0.2), value: model.done)
        .overlay(alignment: .bottomLeading) { probe }
        .scannerInput(hub, active: !covered)
        .refreshesCameraPermission(permission)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Route.sell.pageId)
        .navigationDestination(isPresented: $showManual) {
            ManualCodeView(db: model.db, mode: .sell, pendingCount: app.figures.pendingCount, fixture: fixture.manual) { code in
                pickManual(code)
            }
        }
        // 扫到没登记的码：家用 04a（→ 04b / 05），收银员 04c。存好了放进购物篮，返回什么都不加
        .navigationDestination(item: $model.registerCode) { req in
            NewProductView(db: model.db, barcode: req.code, mode: fixture.newProduct.mode ?? .sell,
                           quick: model.registration == .quick, canLinkPack: app.capabilities.canSend(.barcodeLink),
                           lookup: app.nameLookup(offline: fixture.offline), pendingCount: app.figures.pendingCount,
                           suggestedProduct: model.focusLine?.conversion.product, fixture: fixture.newProduct,
                           changes: app.imageChanges) { outcome in
                model.finishRegistration(outcome)
                model.refreshPending()
            }
        }
        .sheet(isPresented: $showDiscount) {
            DiscountPanel(basket: model.basket, mode: .sell, fixtureKeys: fixture.discountKeys,
                          fixtureSubmit: fixture.discountSubmit) { outcome in
                if let outcome { model.applyDiscount(outcome) }
                showDiscount = false
            }
        }
        // 本单改价（§14 H04）：只改这一单这一行，不改商品资料
        .sheet(item: $priceLine) { line in
            LinePricePanel(basket: model.basket, line: line, mode: .sell) { outcome in
                switch outcome {
                case .price(let p): model.setUnitPrice(lineId: line.id, p)
                case .restore: model.setUnitPrice(lineId: line.id, nil)
                case nil: break
                }
                priceLine = nil
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            let appModel = app
            model.onPendingChange = { _ in appModel.refreshPending() }
            let caps = appModel.capabilities
            model.registration = caps.has(.fullRegister) ? .full : (caps.has(.quickRegister) ? .quick : .none)
            let model = model
            hub.handler = { model.handle($0) }
            hub.onSeveralCodes = { model.showOneAtATime() }
            model.onRegistered = { [weak hub] in hub?.markRecorded($0) }
            model.accepting = !covered
        }
        .onChange(of: covered) { _, c in model.accepting = !c }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if torchOn { _ = Torch.set(false); torchOn = false }
        }
        .task { await feedFixture() }
        .task(id: model.done?.id) { await autoDismissDone() }
        .task(id: model.noticeSeq) { await autoDismissNotice() }
        .onChange(of: model.noticeSeq) { _, _ in
            // 抹的零作废：除了黄条，再补一下警告触感、读屏念出来（扫码那一声「嘀」是成功音，光听声音会以为没事，Fable #21）
            guard model.notice == .paidCleared else { return }
            UIAccessibility.post(notification: .announcement, argument: SellModel.Notice.paidCleared.text)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    /// 手输页选中一个：先关页面、恢复收码，再把码交给扫码层（和相机、扫码枪同一条路：同一字符规则、出声）
    private func pickManual(_ code: String) {
        showManual = false
        model.accepting = true
        hub.receive(code, from: .manual)
    }

    // MARK: 购物篮

    @ViewBuilder private var basketArea: some View {
        if model.basket.isEmpty {
            // 03d「记好了」黑卡是虚线框上的浮层，不参与布局（§14 S16-9）：任何字号下都不把顶栏、记账按钮挤出屏幕；
            // 黑卡显示期间空篮只留虚线框
            EmptyBasket(showsContent: model.done == nil)
                .overlay {
                    if let d = model.done {
                        DoneCard(done: d).padding(12).transition(.opacity)
                    }
                }
                .overlay(alignment: .top) {
                    // S23b：注销申请期间服务器不收（§14 S04-2）：照样能记，先存在本机，撤回后补传。
                    // 只在空篮时浮在虚线框上、不参与布局：篮里有货时不挤价签和加减按钮（#60，Opus #62 建议 1 在 SE 最大字号实测会挤掉）
                    if app.figures.deletePendingUntil != nil, model.done == nil {
                        Text("账号正在注销：记的账先存在这台手机上，撤回后会自动补传")
                            .font(TypeScale.secondary.weight(.semibold))
                            .foregroundStyle(Tokens.Palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Tokens.Palette.tag, in: RoundedRectangle(cornerRadius: 12))
                            .padding(12)
                            .accessibilityIdentifier("sell.deleting")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 4)
        } else {
            // 整单清单：最新扫的在最上面（黄底），新扫一件滚回顶，刚扫那一行整行可见
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id(Self.listTop)
                        // 上留白放在锚点下面：滚回顶（scrollTo 锚点）时留白也露出来
                        VStack(spacing: Self.rowSpacing) {
                            ForEach(Array(model.displayLines.enumerated()), id: \.element.id) { i, line in
                                BasketLineRow(line: line, model: model, isTop: i == 0,
                                              nameFit: i == 0 && topFit.line == line.id ? topFit.level : 0,
                                              onPrice: { priceLine = line })
                                    .background {
                                        // 换了一行到第 1 / 第 2 位时这个量高的视图是新插进来的，当场量一次（同高的行挪上来也量得到）
                                        if i == 0 {
                                            Color.clear.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { topRowHeight = $0 }
                                        } else if i == 1 {
                                            Color.clear.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { secondRowHeight = $0 }
                                        }
                                    }
                            }
                        }
                        .padding(.top, Self.basketTopPadding)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("sell.basket")
                .onChange(of: model.scanSeq) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(Self.listTop, anchor: .top) }
                }
            }
        }
    }

    static let basketTopPadding: CGFloat = 12
    static let rowSpacing: CGFloat = 8
    private static let listTop = "sell.listTop"

    /// 黄条。「抹的零取消了」比别的黄条更醒目：墨色粗边框、换成撤回图标、停得更久（§14 S16-1，Fable #21）
    private func noticeBanner(_ n: SellModel.Notice) -> some View {
        Button { model.dismissNotice() } label: {
            if n == .paidCleared {
                Banner(kind: .alert, text: n.text, systemImage: "arrow.uturn.backward.circle.fill")
                    .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.banner).strokeBorder(Tokens.Palette.ink, lineWidth: 3))
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            } else if n == .quickSaved {
                Banner(kind: .soft, text: n.text, systemImage: "checkmark.circle.fill")
            } else {
                Banner(kind: .alert, text: n.text, systemImage: "exclamationmark.circle.fill")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .accessibilityIdentifier("sell.notice")
    }

    // MARK: 动作

    private func toggleTorch() {
        if let now = Torch.set(!torchOn) { torchOn = now }
    }

    /// 「记好了」黑卡停 2.5 秒；下一次扫码会立刻把它换掉
    private func autoDismissDone() async {
        guard let id = model.done?.id, !fixture.holdDone else { return }
        try? await Task.sleep(for: .seconds(2.5))
        if !Task.isCancelled { model.dismissDone(id) }
    }

    /// 黄条停 4 秒。按 `noticeSeq` 计时：同样的黄条再出一次（连扫同一个没登记的码）重新数 4 秒，
    /// 不会被上一次的计时提前收掉（Fable 8）
    private func autoDismissNotice() async {
        guard model.notice != nil else { return }
        let seq = model.noticeSeq
        try? await Task.sleep(for: .seconds(model.notice?.seconds ?? 4))
        if !Task.isCancelled { model.dismissNotice(seq: seq) }
    }

    /// 测试夹具（只在 Debug 有内容）：开页后由 FakeScanner 把码喂进扫码层（和真扫码走同一条路：去重、出声），
    /// 喂完改实收、自动记账
    /// 喂码放在独立的 Task 里：推到手输页时页面的 `.task` 会被取消，喂码不能跟着一口气喂完，
    /// 要按时间继续喂（⑨ 的界面测试靠它：在手输页期间扣的扳机不进购物篮）
    private func feedFixture() async {
        guard !fedFixture else { return }
        fedFixture = true
        let (fixture, hub, model) = (fixture, hub, model)
        Task { @MainActor in
            #if DEBUG
            if let scanner = fixture.scanner { await scanner.run(into: hub) }
            #endif
            if let paid = fixture.paidFen { try? model.setPaid(paid) }
            // 抹完零再扫一个（S16-1 黄条截图）：和手输一样走扫码层
            if let code = fixture.scanAfterPaid { hub.receive(code, from: .manual) }
            if fixture.openDiscount { showDiscount = true }
            if fixture.openManual { showManual = true }
            if fixture.autoCommit {
                try? await Task.sleep(for: .milliseconds(200))
                model.commit()
            }
        }
    }

    /// 调试探针（`-uiProbe`，只在 Debug）：把本地库里卖出批次和 outbox 的情况写在一个看不见的元素上，UI 测试读它
    @ViewBuilder private var probe: some View {
        #if DEBUG
        if fixture.probe {
            let text = SellProbe.describe(db: model.db, commits: model.commitCount)
            Text(text)
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .frame(width: 1, height: 1)
                .accessibilityLabel(text)
                .accessibilityIdentifier("debug.ledger")
        }
        #endif
    }
}

// MARK: - 清单的一行

/// 清单的一行，两层（贴稿子 03 的行距，标准字号约 100pt）：
/// 第一层名称（长名换行，不截断）+ 右边「删」；第二层步进器 + 右边一列（上「单价 ¥4.50」/ 整件码「每箱（24 罐） ¥132.00」，
/// 下「小计 ¥4.50」）。最上面那一行（刚扫的）价签黄底、名称左边 40pt 小图（S22c），其余白卡（§14 H03）。
/// 放不下时（大字模式、辅助字号）按 ViewThatFits 降级：单价小计挪到步进器下面；辅助字号下「删」挪到步进器那一层，
/// 名称占满整行、不放小图，小计不写「小计」两个字（读屏照读），单价那一小行用固定小字
struct BasketLineRow: View {
    let line: Basket.Line
    let model: SellModel
    var isTop = false
    /// 名称收几档（t-20，只给屏幕矮时最上面那一行）：0 原样；1 最多两行、字小一号；2 一行、字小一号（尾巴省略）
    var nameFit = 0
    /// 点单价：本单改价（§14 H04）
    var onPrice: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var typeSize

    private var stacked: Bool { typeSize.isAccessibilitySize }
    private var subtotalFen: Int64 { SellModel.lineAmountFen(line) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                if isTop, !stacked {
                    Thumb(initial: ProductNaming.isPlaceholder(line.name) ? nil : line.name.first.map(String.init),
                          ref: Thumb.ref(line.conversion.product), size: 40)
                }
                Text(line.name)
                    .font(nameFit > 0 ? TypeScale.secondary.weight(.bold) : TypeScale.body.weight(.bold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(nameFit == 0 ? nil : (nameFit == 1 ? 2 : 1))
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .padding(.trailing, stacked ? 10 : 0)
                if !stacked { deleteButton }
            }
            // 「删」的点按区伸进下一层的留白：重叠的那一小块归「删」，不归下面的单价按钮
            .zIndex(1)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 4) {
                    stepper
                    Spacer(minLength: 4)
                    amounts(label: !stacked)
                    if stacked { deleteButton }
                }
                VStack(alignment: .trailing, spacing: 2) {
                    HStack {
                        stepper
                        Spacer(minLength: 4)
                        if stacked { deleteButton }
                    }
                    amounts(label: !stacked)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(isTop ? Tokens.Palette.tag : Tokens.Palette.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            if !isTop { RoundedRectangle(cornerRadius: 14).strokeBorder(Tokens.Palette.line, lineWidth: 1) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sell.line")
    }

    /// 右边一列：上面小字单价（点了本单改价，§14 H04），下面小计
    private func amounts(label: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            priceButton
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if label { Text("小计").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2) }
                FittingPrice(cents: subtotalFen, sizes: stacked ? [22, 18] : [26, 22, 18])
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("小计 \(Money.yuanString(Int(subtotalFen))) 元")
            .accessibilityIdentifier("sell.subtotal")
        }
        .padding(.trailing, stacked ? 0 : 10)
    }

    /// 单价做成按钮：带铅笔、下面一道虚线，看得出能点。改过价写「单价 ¥20.00（原 ¥35.00）」、单价换成朱红，一眼看出改过。
    /// 点按区不小于 56pt：上下伸进行的留白和小计里（负留白，不撑高这一行，同「删」和步进器的做法）
    private var priceButton: some View {
        let unit = SellModel.unitPriceFen(line), listed = SellModel.listedUnitPriceFen(line)
        let changed = line.isPriceOverridden
        let small: CGFloat = stacked ? 16 : 18
        return Button(action: onPrice) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                // 辅助字号下这一小行用固定 15pt、整件码只写「每箱」：和步进器、小计、删挤在同一层，行不变高
                Text(Self.caption(for: line, short: stacked))
                    .font(stacked ? .system(size: 15) : TypeScale.secondary)
                    .foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                PriceText(cents: Int(unit), size: small, color: changed ? Tokens.Palette.sell : Tokens.Palette.ink2)
                if changed {
                    Text("（原 ¥\(Money.yuanString(Int(listed)))）")
                        .font(stacked ? .system(size: 13) : TypeScale.number(15))
                        .foregroundStyle(Tokens.Palette.ink2)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "pencil")
                    .font(.system(size: stacked ? 13 : 15, weight: .bold))
                    .foregroundStyle(Tokens.Palette.ink2)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Tokens.Palette.ink2).frame(height: 1.5).offset(y: 2)
            }
            .padding(.vertical, Self.priceOverhang)
            .frame(minWidth: Tokens.Size.minHitTarget, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .padding(.vertical, -Self.priceOverhang)
        .accessibilityLabel(changed
            ? "单价 \(Money.yuanString(Int(unit))) 元，原价 \(Money.yuanString(Int(listed))) 元，改过价"
            : "单价 \(Money.yuanString(Int(unit))) 元")
        .accessibilityHint("点了改这一单的价")
        .accessibilityIdentifier("sell.price.\(line.barcode)")
    }

    /// 单价按钮的点按区上下各伸出去的量：这一小行字最矮约 18pt（辅助字号下的固定小字），18 + 2 × 19 = 56pt
    static let priceOverhang: CGFloat = 19

    /// 「单价」；整件码写明 1 件是几个（「每箱（24 罐）」）；已停用的商品照卖，标一句
    static func caption(for line: Basket.Line, short: Bool = false) -> String {
        let unit = short ? line.conversion.barcode.unitName : line.conversion.unitLabel
        var s = line.packQty > 1 ? "每\(unit)" : "单价"
        if line.conversion.product.archived { s += " · 已停用" }
        return s
    }

    /// 「删」：垃圾桶 + 字，点按区不小于 56pt，点了直接删（不二次确认，§14 H03）
    private var deleteButton: some View {
        Button { model.remove(lineId: line.id) } label: {
            VStack(spacing: 0) {
                Image(systemName: "trash").font(.system(size: 18, weight: .bold))
                Text("删").font(.system(size: 14, weight: .bold))
            }
            .foregroundStyle(Tokens.Palette.sell)
            .frame(width: Tokens.Size.minHitTarget, height: Tokens.Size.minHitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        // 点按区 56pt，上下各 8pt 伸进行的留白里、不撑高这一行（同步进器的做法）
        .padding(.vertical, -8)
        .accessibilityLabel("删掉 \(line.name)")
        .accessibilityIdentifier("sell.delete.\(line.barcode)")
    }

    /// 小号步进器：圆钮 46pt、点按区 56pt（S11-4）。点按区上下各多出的 5pt 不撑高这一行（负留白）
    private var stepper: some View {
        QuantityStepper(value: count(line, model), range: 0...Int(Limits.maxPackCount), compact: true)
            .accessibilityIdentifier(isTop ? "sell.qty.focus" : "sell.qty.\(line.barcode)")
            .padding(.vertical, -Self.hitOverhang)
    }

    static let hitOverhang = (QuantityStepper.hitSize(compact: true) - QuantityStepper.diameter(compact: true)) / 2
}

extension SellModel {
    /// 步进器绑的件数：按行 id 每次从篮子里现读（不用界面上那一刻的快照），界面重建前连按两次「+」、
    /// 扫码和「+」交错都在当前数上加（Codex ①）
    func countBinding(for line: Basket.Line) -> Binding<Int> {
        let id = line.id
        return Binding(get: { Int(self.count(lineId: id)) }, set: { self.setCount(lineId: id, $0) })
    }
}

@MainActor
private func count(_ line: Basket.Line, _ model: SellModel) -> Binding<Int> { model.countBinding(for: line) }

/// 金额按给定的几档字号从大到小试，放得下哪档用哪档：金额再长也不出右边距
struct FittingPrice: View {
    let cents: Int64
    var sizes: [CGFloat]
    var color: Color = Tokens.Palette.ink

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(sizes, id: \.self) { PriceText(cents: Int(cents), size: $0, color: color) }
        }
    }
}

// MARK: - 空篮（03c）

struct EmptyBasket: View {
    /// 黑卡盖在上面时为假：图标和文字不画（只留虚线框），读屏也不读
    var showsContent = true

    /// 购物篮区在取景框上面、高度有限（扫码页布局方案）：放不下就依次去掉图标、说明，只留「扫第一样商品」
    var body: some View {
        ViewThatFits(in: .vertical) {
            content(icon: true, detail: true)
            content(icon: false, detail: true)
            content(icon: false, detail: false)
        }
        .opacity(showsContent ? 1 : 0)
        .accessibilityHidden(!showsContent)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card)
            .strokeBorder(Tokens.Palette.mute, style: StrokeStyle(lineWidth: 2.5, dash: [8, 7])))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sell.empty")
    }

    private func content(icon: Bool, detail: Bool) -> some View {
        VStack(spacing: 12) {
            if icon {
                Image(systemName: "barcode.viewfinder")
                    .font(.system(size: 52, weight: .regular))
                    .foregroundStyle(Tokens.Palette.ink2)
                    .accessibilityHidden(true)
            }
            Text("扫第一样商品")
                .font(TypeScale.title.weight(.bold))
                .foregroundStyle(Tokens.Palette.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if detail {
                Text("条码对准下面的框\n或者用扫码枪扫")
                    .font(TypeScale.body)
                    .foregroundStyle(Tokens.Palette.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 16)
    }
}

// MARK: - 记好了（03d）

struct DoneCard: View {
    let done: SellModel.Done

    /// 放得下就照稿子（对勾、记好了、实收、一句说明）；最大辅助字号下购物篮区矮，依次去掉对勾、收小留白，
    /// 卡片高度不超过购物篮区
    var body: some View {
        ViewThatFits(in: .vertical) {
            card(check: true, vertical: 30)
            card(check: false, vertical: 18)
            card(check: false, vertical: 10, caption: false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sell.done")
    }

    private func card(check: Bool, vertical: CGFloat, caption: Bool = true) -> some View {
        VStack(spacing: 10) {
            if check {
                Image(systemName: "checkmark")
                    .font(.system(size: 44, weight: .bold))
            }
            Text("记好了").font(.system(size: 30, weight: .bold))
            PriceText(cents: Int(done.paidFen), size: 48, color: .white)
            if caption {
                Text("卖出 \(done.kinds) 样 \(done.items) 件 · 可以扫下一单")
                    .font(TypeScale.secondary)
                    .foregroundStyle(Tokens.Palette.card.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .padding(.vertical, vertical)
        .padding(.horizontal, 20)
        .frame(maxWidth: 310)
        .background(Tokens.Palette.ink, in: RoundedRectangle(cornerRadius: Tokens.Radius.sheet))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .padding(.horizontal, 8)
    }
}

// MARK: - 底部结算区

/// 结算条：一共几件 / 原价、抹零 / 改总价、要收（或实收）、收好钱了，记账。总价和按钮是固定尺寸。
/// 放在购物篮和相机区之间，不随购物篮滚动（扫码页布局方案第 5 条）。
struct CheckoutPanel: View {
    let model: SellModel
    var onDiscount: () -> Void

    private var empty: Bool { model.basket.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            summaryRow
            // 总价放不下时：64pt 横排 → 48pt 横排 → 才上下排（§14 S16-10）。上下排时「要收」和按钮同一行，总价单独一行
            ViewThatFits(in: .horizontal) {
                // 不放 Spacer：HStack 的间距会在 Spacer 两边各算一次，白占 12pt，¥9999.99 在 48pt 就放不下了
                HStack(alignment: .bottom, spacing: 12) {
                    discountButton
                    totalBlock(Tokens.FixedFontSize.total).frame(maxWidth: .infinity, alignment: .trailing)
                }
                HStack(alignment: .bottom, spacing: 12) {
                    discountButton
                    totalBlock(48).frame(maxWidth: .infinity, alignment: .trailing)
                }
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(alignment: .bottom, spacing: 8) {
                        discountButton
                        Spacer(minLength: 0)
                        totalLabel
                    }
                    FittingPrice(cents: model.paidTotalFen, sizes: [Tokens.FixedFontSize.total, 48, 36, 28], color: totalColor)
                        .padding(.bottom, -10)
                        .accessibilityIdentifier("sell.total")
                }
            }
            // 结算条夹在购物篮和取景框之间（扫码页布局方案第 5 条），记账按钮用 64pt 那一档，给上面的清单多留一点
            PrimaryButton("收好钱了，记账", systemImage: "checkmark", mode: .sell, size: .medium) { model.commit() }
                .disabled(!model.canCommit)
                .accessibilityIdentifier("sell.commit")
                .padding(.top, 10)
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Tokens.Palette.card)
        .overlay(alignment: .top) { Rectangle().fill(Tokens.Palette.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sell.checkout")
    }

    /// 「一共 6 件」；抹过零时加「原价 ¥53.50」（划掉）和右边的「优惠 ¥0.50」（03b）
    private var summaryRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text("一共 \(model.itemCount) 件")
                .accessibilityIdentifier("sell.itemCount")
            if model.discountFen != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("原价")
                    Text(Money.yuanString(Int(model.listTotalFen)).withYuan)
                        .font(TypeScale.number(18))
                        .strikethrough()
                }
            }
            Spacer(minLength: 0)
            if let d = model.discountFen {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(d >= 0 ? "优惠" : "多收")
                    Text(Money.yuanString(Int(d.magnitude)).withYuan).font(TypeScale.number(18)).foregroundStyle(Tokens.Palette.ink)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sell.discountAmount")
            }
        }
        .font(TypeScale.secondary)
        .foregroundStyle(Tokens.Palette.ink2)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    /// 「抹零 / 改总价」：稿子上是 24pt 粗体、约 176×56；字号固定不缩（左右留白收小，不靠 minimumScaleFactor 压字）
    private var discountButton: some View {
        DiscountButton(action: onDiscount)
            .disabled(!model.canChangePaid)
            .accessibilityIdentifier("sell.discount")
    }

    private var totalColor: Color { empty ? Tokens.Palette.mute : Tokens.Palette.ink }

    /// 「要收」/「实收」。抹的零刚被作废（黄条还在）时改成红字「零取消了，按原价收」：
    /// 收银员眼睛盯着总价，黄条在上面容易漏看（§14 S16-1）
    private var totalLabel: some View {
        let cleared = model.notice == .paidCleared
        return Text(cleared ? "零取消了，按原价收" : (model.discountFen == nil ? "要收" : "实收"))
            .font(cleared ? TypeScale.secondary.weight(.bold) : TypeScale.secondary)
            .foregroundStyle(cleared ? Tokens.Palette.sell : Tokens.Palette.ink2)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityIdentifier("sell.totalLabel")
    }

    /// 「要收」+ 总价（固定字号，放不下由外层换下一档）
    private func totalBlock(_ size: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            totalLabel
            PriceText(cents: Int(model.paidTotalFen), size: size, color: totalColor)
                .padding(.vertical, size >= 64 ? -10 : -7)   // DIN 的行高比字身高出一截，收掉，让总价底边和左边按钮底边齐（03）
                .accessibilityIdentifier("sell.total")
        }
    }
}

/// 结算区的「抹零 / 改总价」描边按钮；不可用时灰边灰字（同 `PrimaryButton` 的置灰样式）
struct DiscountButton: View {
    var action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    static let fontSize: CGFloat = 24
    static let size = CGSize(width: 176, height: 56)

    var body: some View {
        let color = isEnabled ? Tokens.Palette.ink : PrimaryButton.disabledGhost
        Button(action: action) {
            Text("抹零 / 改总价")
                .font(.system(size: Self.fontSize, weight: .bold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(color)
                .frame(width: Self.size.width, height: Self.size.height)
                .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.button).strokeBorder(color, lineWidth: 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
    }
}

private extension String {
    var withYuan: String { "¥" + self }
}
