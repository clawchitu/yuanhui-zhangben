import ShopCore
import SwiftUI

/// 11 商品（仅家用）：搜索框、筛选标签（全部 / 快过期 / 待确认 / 快没货 / 没进价，带数）、每个商品三行 + 卖价 + 「改」。
/// 「改」进 22；待确认的进 22b。数全部来自本机商品表，离线也能看。
struct ProductsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var list: ProductsModel?
    @State private var editing: Target?
    @FocusState private var searchFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 搜索框右边的「扫码找商品」sheet（T44、§14 H06）
    @State private var scanning = false
    /// sheet 关掉以后要做的事（先关 sheet 再推页面，免得同时动两层）
    @State private var afterScan: AfterScan?
    /// 扫到没登记的码点了「去登记」：推 04a
    @State private var registering: RegisterCode?

    enum AfterScan { case open(Target), register(String) }
    struct RegisterCode: Identifiable, Hashable {
        let code: String
        var id: String { code }
    }

    struct Target: Identifiable, Hashable {
        let id: UUID
        let review: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            ModeBar(title: Route.products.title(model.layout), pendingCount: model.figures.pendingCount,
                    offline: model.offline, onBack: { dismiss() })
            if let list {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        search(list)
                        chips(list)
                            .padding(.top, 14)
                            .padding(.bottom, 6)
                        let rows = list.shown
                        if list.loaded && rows.isEmpty {
                            Text(list.query.isEmpty ? "这一栏没有商品" : "没找到「\(list.query)」")
                                .font(TypeScale.body)
                                .foregroundStyle(Tokens.Palette.ink2)
                                .padding(.top, 30)
                                .accessibilityIdentifier("products.empty")
                        }
                        ForEach(rows) { it in
                            ProductRow(item: it) { editing = Target(id: it.id, review: it.product.needsReview && !it.product.archived) }
                            Rectangle().fill(Tokens.Palette.line).frame(height: 1.5)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await list.reload(today: today) }
            }
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .navigationDestination(item: $editing) { t in
            if t.review {
                ReviewProductLoader(id: t.id)
            } else {
                EditProductLoader(id: t.id)
            }
        }
        // 扫到没登记的码 → 04a（中性颜色，存好只回商品页，不进购物篮）；存好后回到 11，搜索框填上这个码定位到新商品
        .navigationDestination(item: $registering) { r in
            let fixture = model.sellFixture
            NewProductView(db: model.db, barcode: r.code, mode: .neutral, quick: false,
                           canLinkPack: model.capabilities.canSend(.barcodeLink),
                           lookup: model.nameLookup(offline: fixture.offline), pendingCount: model.figures.pendingCount,
                           suggestedProduct: nil, fixture: fixture.newProduct, changes: model.imageChanges) { outcome in
                registering = nil
                list?.filter = .all
                list?.query = outcome.conversion.barcode.barcode
                model.refreshPending()
            }
        }
        // 整屏盖上（fullScreenCover）：取景框按整屏比例摆（`ScanLayout`），底下的商品页也不留在读屏 / 遍历能摸到的层里
        .fullScreenCover(isPresented: $scanning, onDismiss: runAfterScan) {
            ProductsScanSheet(db: model.db, fixture: model.sellFixture,
                              onFound: { afterScan = .open($0); scanning = false },
                              onRegister: { afterScan = .register($0); scanning = false },
                              onClose: { scanning = false })
                .environment(model)
                // 新的呈现层，不继承根视图上大字模式夹的字号范围：把商品页当时的字号带进去（同 `confirmSheet`）
                .dynamicTypeSize(typeSize)
        }
        .onAppear {
            if list == nil { list = ProductsModel(db: model.db) }
            applyFixture()
            Task { await list?.reload(today: today) }
        }
        // 同步拉下来新数（别的手机改了价、补全了）就重读
        .onChange(of: model.sync?.status?.lastSyncAt) { _, _ in Task { await list?.reload(today: today) } }
        .onChange(of: editing) { _, t in if t == nil { Task { await list?.reload(today: today) } } }
        .onChange(of: registering) { _, r in if r == nil { Task { await list?.reload(today: today) } } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Route.products.pageId)
    }

    private var today: CalendarDate { LocalDB.shanghaiDay(model.now) }

    private func runAfterScan() {
        guard let next = afterScan else { return }
        afterScan = nil
        switch next {
        case .open(let t): editing = t
        case .register(let code): registering = RegisterCode(code: code)
        }
    }

    /// 搜索框 + 右边的扫码按钮。大字（辅助字号）时按钮只留图标，搜索框不被挤掉
    private func search(_ list: ProductsModel) -> some View {
        HStack(spacing: 10) {
            searchBox(list)
            scanButton
        }
        .padding(.top, 8)
    }

    private var scanButton: some View {
        Button { searchFocused = false; scanning = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "barcode.viewfinder").font(.system(size: 28, weight: .semibold))
                if !typeSize.isAccessibilitySize {
                    Text("扫码").font(.system(size: 22, weight: .bold)).lineLimit(1).fixedSize()
                }
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .frame(minWidth: Tokens.Size.minHitTarget, minHeight: 64)
            .background(Tokens.Palette.ink, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel("扫码找商品")
        .accessibilityIdentifier("products.scan")
    }

    private func searchBox(_ list: ProductsModel) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Tokens.Palette.ink2)
                .accessibilityHidden(true)
            TextField("", text: Bindable(list).query,
                      prompt: Text("搜名称或条码").foregroundStyle(Tokens.Palette.ink2.opacity(0.7)))
                .font(TypeScale.body)
                .foregroundStyle(Tokens.Palette.ink)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("products.search")
            if !list.query.isEmpty {
                Button { list.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 24)).foregroundStyle(Tokens.Palette.mute)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("清空")
                .accessibilityIdentifier("products.search.clear")
            }
        }
        .padding(.horizontal, 18)
        .frame(minHeight: 64)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.line, lineWidth: 2.5))
    }

    private func chips(_ list: ProductsModel) -> some View {
        FlowLayout(spacing: 10) {
            ForEach(ProductsModel.chips, id: \.0) { f, title in
                let on = list.filter == f
                Button { list.filter = f } label: {
                    Text("\(title) \(list.counts[f])")
                        .font(TypeScale.body.weight(on ? .bold : .regular))
                        .foregroundStyle(on ? Color.white : Tokens.Palette.ink)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 56)
                        .background(on ? Tokens.Palette.ink : Tokens.Palette.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(on ? Tokens.Palette.ink : Tokens.Palette.line, lineWidth: 2))
                        .contentShape(Capsule())
                }
                .buttonStyle(PressDimStyle())
                .accessibilityIdentifier("products.chip.\(f.rawValue)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private func applyFixture() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let f = UIFixture.value(for: "-uiProductsFilter", in: args), let v = ProductFilter(rawValue: f) { list?.filter = v }
        if let q = UIFixture.value(for: "-uiProductsQuery", in: args) { list?.query = q }
        #endif
    }
}

/// 11 的一行：小图 / 首字、名称、两行小字、卖价和「改」竖排
private struct ProductRow: View {
    let item: ProductListItem
    let onEdit: () -> Void

    var body: some View {
        let p = item.product
        HStack(alignment: .top, spacing: 14) {
            Thumb(initial: ProductNaming.isPlaceholder(p.name) ? nil : p.name.first.map(String.init), ref: Thumb.ref(p), size: 64,
                  fill: Tokens.Palette.line.opacity(0.6))
            VStack(alignment: .leading, spacing: 4) {
                Text(p.name)
                    .font(TypeScale.body.weight(.bold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("products.row.name")
                if p.archived {
                    Pill(text: "已停用", kind: .outline)
                } else if p.needsReview {
                    HStack(spacing: 6) {
                        Pill(text: "待确认", kind: .outline)
                        Text(ProductsModel.reviewSource(item)).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    }
                    Text("进价和库存没填").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                }
                if !p.archived {
                    if let s = ProductsModel.stockLine(item) {
                        FlowLayout(spacing: 8) {
                            Text(s).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                            if let b = ProductsModel.lowStockBadge(item) {
                                Pill(text: b).accessibilityIdentifier("products.row.low")
                            }
                        }
                    }
                    if item.expiring || ProductsModel.earliestText(item) != nil {
                        FlowLayout(spacing: 8) {
                            if item.expiring { Pill(text: "快过期").accessibilityIdentifier("products.row.expiring") }
                            if let e = ProductsModel.earliestText(item) {
                                Text(e).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                            }
                        }
                    }
                    if let k = ProductsModel.packText(item) {
                        Text(k).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 10) {
                PriceText(cents: Int(p.priceFen.raw), size: 36)
                    .accessibilityIdentifier("products.row.price")
                Button(action: onEdit) {
                    Text("改")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(Tokens.Palette.ink)
                        .frame(width: 92, height: 64)
                        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Tokens.Palette.ink, lineWidth: 2))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressDimStyle())
                .accessibilityLabel("改 \(p.name)")
                .accessibilityIdentifier("products.row.edit")
            }
        }
        .padding(.vertical, 16)
        .opacity(p.archived ? 0.6 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("products.row.\(p.id.uuidString)")
    }
}

// MARK: - 22 改商品

/// 读好商品再出 22（读库在后台线程）
struct EditProductLoader: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    @State private var edit: EditProductModel?

    var body: some View {
        Group {
            if let edit { EditProductView(edit: edit) } else { Tokens.Palette.paper.ignoresSafeArea() }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task {
            let db = model.db
            guard edit == nil, let d = await EditProductModel.load(db, id) else { return }
            let low = await Task.detached { (try? db.lowStockDefault()) ?? LocalDB.defaultLowStockDefault }.value
            edit = EditProductModel(db: db, detail: d, storeLowDefault: low)
        }
    }
}

struct EditProductView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var edit: EditProductModel
    @FocusState private var focus: Field?
    enum Field: Hashable { case name, price }
    /// 点了「没填 · 点这里填进价」：进「补进价」（T40、H05）
    @State private var fillingCost = false
    @State private var editingCost: RepriceTarget?
    /// 「加整箱码」整屏页（§14 H08）
    @State private var addingPack = false
    /// 点了商品图：换商品图（重新选候选、拍一张、从相册选；t-19）。点的那一刻把条码和换图会话存下来，
    /// 整屏页的内容不再看开关：换图页开着时开关被关掉（回前台取配置），页面不会变成关不掉的空白（Opus #94 必须修 1）
    @State private var replacing: ReplaceTarget?
    struct ReplaceTarget: Identifiable {
        let barcode: String
        let changes: ImageChanges
        var id: String { barcode }
    }

    var body: some View {
        VStack(spacing: 0) {
            ModeBar(title: "改商品", pendingCount: model.figures.pendingCount, offline: model.offline, onBack: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    nameRow
                    Text(imageBarcode != nil && model.imageChanges != nil
                         ? "点图可以换：从网上找的图里选，或者拍一张；没有图就显示名字的头一个字"
                         : "图是查条码时自动下载的；没有图就显示名字的头一个字")
                        .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    priceRow
                    Group {
                        stepperRow("少于几\(edit.unit)提醒快没货", value: $edit.lowAt, range: 0...Int(Limits.maxLowAt), id: "edit.lowAt")
                        divider
                        Toggle(isOn: $edit.trackExpiry) {
                            Text("要管保质期").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                        }
                        .tint(Tokens.Palette.ink)
                        .frame(minHeight: 56)
                        .accessibilityIdentifier("edit.trackExpiry")
                        divider
                        if edit.trackExpiry {
                            stepperRow("提前几天提醒", value: $edit.warnDays, range: 0...Int(Limits.maxExpiryWarnDays), id: "edit.warnDays")
                            divider
                            if let m = edit.shelfMonths {
                                stepperRow("保质期几个月", value: Binding(get: { m }, set: { edit.shelfMonths = $0 }),
                                           range: 1...Int(Limits.maxShelfLifeMonths), id: "edit.shelfMonths")
                            } else {
                                // 没填过：写「没填」，点了才从 12 个月起（没动过不替人填，自审建议 2）
                                Button { focus = nil; edit.shelfMonths = EditProductModel.defaultShelfMonths } label: {
                                    HStack {
                                        Text("保质期几个月").font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                                        Spacer(minLength: 8)
                                        Text("没填，点这里填").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
                                    }
                                    .frame(minHeight: 56).contentShape(Rectangle())
                                }
                                .buttonStyle(PressDimStyle())
                                .accessibilityIdentifier("edit.shelfMonths.unset")
                            }
                            divider
                        }
                    }
                    ForEach(edit.detail.packs, id: \.barcode) { b in packCard(b) }
                    if model.capabilities.canSend(.barcodeLink) { addPackButton }
                    if let e = edit.error {
                        Text(e).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.sell)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("edit.error")
                    }
                    PrimaryButton("存好", mode: .neutral, style: .dark) { save() }
                        .accessibilityIdentifier("edit.save")
                        .padding(.top, 8)
                    // 「不卖了」不和「存好」并排，单独一行放在最下面（review-1119-mockups 第 9 条）
                    Button(edit.archived ? "重新卖这个商品" : "不卖了（停用这个商品）") { focus = nil; edit.confirmArchive = true }
                        .font(TypeScale.body)
                        .underline()
                        .foregroundStyle(Tokens.Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .accessibilityIdentifier("edit.archive")
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("好了") { focus = nil }.font(TypeScale.body.weight(.bold)).accessibilityIdentifier("edit.keyboardDone")
                }
            }
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .navigationDestination(isPresented: $fillingCost) { CostFillLoader(detail: edit.detail) }
        .navigationDestination(item: $editingCost) { CostEditLoader(product: edit.product, target: $0) }
        .task { await edit.loadReprice(now: model.fixedNow ?? Date()) }
        .onChange(of: editingCost) { _, t in if t == nil { Task { await edit.reloadDetail() } } }
        // 整屏（和商品页扫码一样用 fullScreenCover：半屏 sheet 底下的返回钮会被全页面遍历摸到）
        .fullScreenCover(isPresented: $addingPack) {
            AddPackView(product: edit.product, camera: model.sellFixture.camera,
                        onDone: { addingPack = false; Task { await edit.reloadDetail() } },
                        onClose: { addingPack = false })
        }
        // 换商品图（t-19）：和进货页商品卡同一个页；整屏，理由同上
        .fullScreenCover(item: $replacing) { t in
            ReplaceImageSheet(productId: edit.product.id, barcode: t.barcode, changes: t.changes)
        }
        // 补完进价回来：重读这个商品，平均进价显示新值
        .onChange(of: fillingCost) { _, on in if !on { Task { await edit.reloadDetail() } } }
        .alert("卖价是 0 元，确定吗？", isPresented: Binding(get: { edit.confirmZeroPrice }, set: { if !$0 { edit.cancelZeroPrice() } })) {
            Button("确定，就卖 0 元") { save(confirmedZero: true) }
            Button("再改改", role: .cancel) { edit.cancelZeroPrice() }
        } message: { Text("顾客扫到这一样会按 ¥0.00 收钱") }
        .confirmSheet(item: $edit.confirmUnlink, page: .products) { ask in
            let b = ask.record
            ConfirmPanel(title: "删掉整\(b.unitName)码 …\(b.barcode.suffix(4))？",
                         message: "删了以后扫这个码就认不出来了，要重新登记。单个的码不受影响。",
                         confirmTitle: "删掉", cancelTitle: "不删了", mode: .neutral, confirmStyle: .dark, confirmImage: "trash",
                         confirmId: "edit.unlink.ok", cancelId: "edit.unlink.cancel",
                         onConfirm: { edit.confirmUnlink = nil; Task { await edit.unlink(b) } },
                         onCancel: { edit.confirmUnlink = nil })
        }
        .confirmSheet(item: Binding(get: { edit.confirmArchive ? ArchiveAsk(on: !edit.archived) : nil },
                                    set: { if $0 == nil { edit.confirmArchive = false } }), page: .products) { a in
            ConfirmPanel(title: a.on ? "不卖了？" : "重新卖这个商品？",
                         message: a.on ? "停用以后，商品列表里放到最后、按名称找不到。扫到这个码还能照卖，会提示「已停用」。"
                                       : "重新放回商品列表，按名称也能找到。",
                         confirmTitle: a.on ? "不卖了" : "重新卖", cancelTitle: a.on ? "还要卖" : "先不了", mode: .neutral,
                         confirmStyle: .dark, confirmImage: nil, confirmId: "edit.archive.ok", cancelId: "edit.archive.cancel",
                         onConfirm: {
                             edit.confirmArchive = false
                             Task { if await edit.setArchived(a.on) { dismiss() } }
                         },
                         onCancel: { edit.confirmArchive = false })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.productEdit")
    }

    struct ArchiveAsk: Identifiable { let on: Bool; var id: Bool { on } }

    private var divider: some View { Rectangle().fill(Tokens.Palette.line).frame(height: 1.5) }

    /// 换图用哪个条码问候选：单个的码优先，没有就用整箱码；一个码都没有（不该有）就不给换
    private var imageBarcode: String? { EditProductModel.imageBarcode(edit.detail.barcodes) }

    /// 商品图：家用、开关开着、有条码时点一下换图（t-19，和进货页商品卡一样右下角一个小相机）
    @ViewBuilder private var productThumb: some View {
        let thumb = Thumb(initial: ProductNaming.isPlaceholder(edit.product.name) ? nil : edit.product.name.first.map(String.init),
                          ref: Thumb.ref(edit.product), size: 80, fill: Tokens.Palette.line.opacity(0.6))
        if let changes = model.imageChanges, let code = imageBarcode {
            Button { focus = nil; replacing = ReplaceTarget(barcode: code, changes: changes) } label: {
                thumb.overlay(alignment: .bottomTrailing) {
                    Image(systemName: "camera.circle.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(.white, Tokens.Palette.ink)
                        .offset(x: 6, y: 6)
                }
            }
            .buttonStyle(PressDimStyle())
            .accessibilityLabel("换商品图")
            .accessibilityIdentifier("edit.image")
        } else {
            thumb
        }
    }

    private var nameRow: some View {
        HStack(spacing: 12) {
            productThumb
            TextField("", text: $edit.name, axis: .vertical)
                .font(TypeScale.body.weight(.bold))
                .lineLimit(1...3)
                .focused($focus, equals: .name)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(focus == .name ? Tokens.Palette.ink : Tokens.Palette.line, lineWidth: 2.5))
                .accessibilityIdentifier("edit.name")
        }
    }

    @ViewBuilder private var priceRow: some View {
        let price = VStack(alignment: .leading, spacing: 6) {
            Text("卖多少钱").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
            YuanField(text: Binding(get: { edit.price.text }, set: { edit.price = YuanInput($0) }), prompt: "",
                      focused: focus == .price, id: "edit.price")
                .focused($focus, equals: .price)
        }
        let cost = VStack(alignment: .leading, spacing: 6) {
            Text("平均进价").font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
            if edit.canFillCost {
                // 进价没填：换成一眼看得出能点的实线框（黄总 11/28 反馈第 1 项）；填了以后照旧只读
                Button { focus = nil; fillingCost = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil").font(.system(size: 22, weight: .bold)).accessibilityHidden(true)
                        Text("没填 · 点这里填进价").font(TypeScale.body.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(Tokens.Palette.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: max(80, Tokens.Size.minHitTarget), alignment: .leading)
                    .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.ink, lineWidth: 2.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressDimStyle())
                .accessibilityLabel("平均进价没填，点这里填进价")
                .accessibilityIdentifier("edit.fillCost")
            } else {
                ReadOnlyYuan(text: edit.averageCostText)
                    .accessibilityIdentifier("edit.averageCost")
                if edit.showsReprice { repriceEntry }
            }
        }
        // 一律上下排（t-21）：原来按宽度挑横排 / 竖排，输入框的宽度跟着金额位数变，
        // 同一页上 ¥5.00 并排、¥11.00 换行，两个商品看着不一样
        VStack(alignment: .leading, spacing: 12) { price; cost }
    }

    /// 平均进价下面：「进价记错了？点这里改」+ 最近一次进货是哪天、几箱、每箱多少钱；改不了的写一句为什么（§14 H11）
    @ViewBuilder private var repriceEntry: some View {
        if let t = edit.reprice, t.blocked == nil {
            Button { focus = nil; editingCost = t } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "pencil").font(.system(size: 22, weight: .bold)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("进价记错了？点这里改").font(TypeScale.body.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(CostEditModel.entryLine(t, base: edit.unit)).font(TypeScale.secondary)
                            .foregroundStyle(Tokens.Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(Tokens.Palette.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: Tokens.Size.minHitTarget, alignment: .leading)
                .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.ink, lineWidth: 2))
                .contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("edit.reprice")
        } else {
            Text(edit.reprice?.blocked.map(CostEditModel.blockedLine) ?? CostEditModel.blockedLine(.tooOld))
                .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("edit.repriceBlocked")
        }
    }

    private func stepperRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, id: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                Spacer(minLength: 8)
                QuantityStepper(value: value, range: range, compact: true).accessibilityIdentifier(id)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                QuantityStepper(value: value, range: range, compact: true).accessibilityIdentifier(id)
            }
        }
    }

    private func packCard(_ b: BarcodeRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("整\(b.unitName)码 …\(b.barcode.suffix(4))").font(TypeScale.body.weight(.semibold)).foregroundStyle(Tokens.Palette.ink)
                Text(edit.packLine(b)).font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { focus = nil; edit.confirmUnlink = .init(record: b) } label: {
                Text("删").font(.system(size: 24, weight: .bold)).foregroundStyle(Tokens.Palette.ink)
                    .frame(width: 88, height: 60)
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Tokens.Palette.ink, lineWidth: 2.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .accessibilityLabel("删整\(b.unitName)码 \(b.barcode)")
            .accessibilityIdentifier("edit.pack.delete")
        }
        .padding(16)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.line, lineWidth: 2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("edit.pack.\(b.barcode)")
    }

    /// 「加整箱码」：整箱码列表下面，点按区 ≥ 56pt
    private var addPackButton: some View {
        Button { focus = nil; addingPack = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus").font(.system(size: 24, weight: .bold)).accessibilityHidden(true)
                Text("加整箱码").font(TypeScale.body.weight(.bold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "barcode.viewfinder").font(.system(size: 24, weight: .semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(Tokens.Palette.ink)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: 60)
            .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.ink, lineWidth: 2.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel("加整箱码")
        .accessibilityIdentifier("edit.pack.add")
    }

    private func save(confirmedZero: Bool = false) {
        focus = nil
        Task { if await edit.save(confirmedZero: confirmedZero) { dismiss() } }
    }
}

/// ¥ 金额输入框（系统小数键盘；`YuanInput` 管位数）
struct YuanField: View {
    @Binding var text: String
    let prompt: String
    var focused = false
    /// 辅助功能标识放在输入框本身上（UI 测试直接往里打字）
    var id = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text("¥").font(TypeScale.number(26))
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(Tokens.Palette.mute).font(TypeScale.secondary))
                .font(TypeScale.number(44))
                .keyboardType(.decimalPad)
                .accessibilityIdentifier(id)
        }
        .foregroundStyle(Tokens.Palette.ink)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card)
            .strokeBorder(focused ? Tokens.Palette.ink : Tokens.Palette.line, lineWidth: 2.5))
        .contentShape(Rectangle())
    }
}

/// 平均进价：只读，虚线框（设计稿 22）
private struct ReadOnlyYuan: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            if text != "没填" { Text("¥").font(TypeScale.number(26)) }
            Text(text).font(text == "没填" ? TypeScale.body : TypeScale.number(44))
        }
        .foregroundStyle(Tokens.Palette.ink2)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.mute, style: StrokeStyle(lineWidth: 2, dash: [6, 5])))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text == "没填" ? "平均进价没填" : "平均进价 \(text) 元")
    }
}
