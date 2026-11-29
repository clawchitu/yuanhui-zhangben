import ShopCore
import SwiftUI

/// 05「选一个 / 换一个」扫到一个码之后选中谁（§14 H07）：
/// - 单件码 → 那个商品；整箱码 → 它对应的单品（同一个商品）；
/// - 扫的就是这一箱自己的码 → 提示扫里面单瓶上的码；没登记的码 → 提示先登记单瓶。
enum PackPickResult: Equatable {
    case product(Product)
    case packItself
    case unregistered(String)

    /// 查码（主键查找，和卖出页、商品页扫码一样同步调；不滤停用，扫到实物上的码总要认得）
    static func resolve(_ db: LocalDB, code: String, packCode: String) throws -> PackPickResult {
        if code == packCode { return .packItself }
        guard let c = try db.lookup(barcode: code) else { return .unregistered(code) }
        return .product(c.product)
    }

    /// 名称搜索的结果：一个商品一行（单件、整箱同一个商品只出一次）
    static func search(_ db: LocalDB, _ text: String) -> [Product] {
        var seen = Set<UUID>()
        return ((try? db.searchByName(text)) ?? []).map(\.product).filter { seen.insert($0.id).inserted }
    }
}

/// 05 的「选一个」：这一箱是哪个单品。顶上名称搜索框（一眼可见），下面相机区（取景框、手电筒、手输条码），扫码枪随时能用。
/// 扫单瓶的码或者点搜到的那一行，就选中、回到 05。相机、扫码枪、手输都交给同一个 `ScanHub`（盘点页、商品页扫码同一用法）。
struct PackPickView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let db: LocalDB
    let mode: ShopMode
    let pendingCount: Int?
    /// 正在关联的这一箱的码
    let packCode: String
    let fixture: NewProductFixture
    let onPick: (Product) -> Void

    @State private var hub = ScanHub(feedback: ScanFeedback.shared)
    @State private var permission: CameraPermission
    @State private var query = ""
    @State private var results: [Product] = []
    /// 扫到认不得的码时的一句话（红字）
    @State private var notice: String?
    @State private var torchOn = false
    @State private var showManual = false
    @State private var fed = false
    @State private var finished = false
    @FocusState private var searchFocused: Bool

    static let unregisteredNotice = "这个码还没登记，先登记单瓶"
    static let packItselfNotice = "这是这一箱自己的码，扫一下里面单瓶上的码"

    init(db: LocalDB, mode: ShopMode, pendingCount: Int?, packCode: String, fixture: NewProductFixture,
         onPick: @escaping (Product) -> Void) {
        self.db = db; self.mode = mode; self.pendingCount = pendingCount; self.packCode = packCode
        self.fixture = fixture; self.onPick = onPick
        _permission = State(initialValue: CameraPermission(forced: fixture.camera))
    }

    private var cameraOn: Bool { !searchFocused && !showManual && !finished }

    var body: some View {
        GeometryReader { geo in
            let layout = ScanLayout(size: geo.size, insets: geo.safeAreaInsets, compact: typeSize.isAccessibilitySize)
            VStack(spacing: 0) {
                ModeBar(title: "这一箱是哪个商品", mode: mode, pendingCount: pendingCount, onBack: { dismiss() })
                searchField.padding(.horizontal, 20).padding(.top, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let notice {
                            Text(notice).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.sell)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("packPick.notice")
                        }
                        if query.trimmingCharacters(in: .whitespaces).isEmpty {
                            Text("在上面写名字找，或者扫一下单瓶（单个）上的码")
                                .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("packPick.hint")
                        } else if results.isEmpty {
                            Text("没找到名字里有「\(query)」的商品").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(results, id: \.id) { row($0) }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: .infinity)
                if !searchFocused {
                    CameraStrip(hub: hub, permission: permission, paused: !cameraOn, torchOn: torchOn, layout: layout,
                                onTorch: toggleTorch, onManual: { showManual = true })
                }
            }
        }
        .background(Tokens.Palette.paper.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        // 写名字时按键归搜索框；收起键盘就把扫码枪抢回来
        .scannerInput(hub, active: cameraOn)
        .refreshesCameraPermission(permission)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("page.packPick")
        .navigationDestination(isPresented: $showManual) {
            ManualCodeView(db: db, mode: mode, pendingCount: pendingCount, fixture: ManualFixture(tab: .code)) { code in
                showManual = false
                _ = hub.receive(code, from: .manual)
            }
        }
        .onChange(of: query) { _, q in results = PackPickResult.search(db, q) }
        .onAppear { hub.handler = { scan in handle(scan.code) } }
        .onDisappear { if torchOn { _ = Torch.set(false); torchOn = false } }
        .task {
            guard !fed else { return }
            fed = true
            #if DEBUG
            if let scanner = fixture.pickScan { await scanner.run(into: hub) }
            #endif
        }
    }

    private func handle(_ code: String) -> ScanOutcome {
        guard !finished else { return .ignored }
        switch (try? PackPickResult.resolve(db, code: code, packCode: packCode)) ?? .unregistered(code) {
        case .product(let p):
            pick(p)
            return .known
        case .packItself:
            notice = Self.packItselfNotice
            return .unknown
        case .unregistered(let c):
            notice = "\(Self.unregisteredNotice)（条码 \(c)）"
            return .unknown
        }
    }

    private func pick(_ p: Product) {
        finished = true
        searchFocused = false
        onPick(p)
    }

    private func toggleTorch() {
        if let now = Torch.set(!torchOn) { torchOn = now }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Tokens.Palette.ink2).accessibilityHidden(true)
            TextField("", text: $query, prompt: Text("写商品名里的几个字").foregroundStyle(Tokens.Palette.mute))
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Tokens.Palette.ink)
                .tint(mode.color)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityLabel("按名称找")
                .accessibilityIdentifier("packPick.search")
            if searchFocused {
                Button("写好了") { searchFocused = false }
                    .font(.system(size: 22, weight: .bold)).foregroundStyle(Tokens.Palette.ink)
                    .frame(minHeight: 56)
                    .accessibilityIdentifier("packPick.searchDone")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 68)
        .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(mode.color, lineWidth: 2.5))
        .dynamicTypeSize(...DiscountPanel.labelCap)
    }

    /// 搜到的一个商品：首字缩略图、名称、单件卖价。点一下就选它
    private func row(_ p: Product) -> some View {
        Button { pick(p) } label: {
            HStack(spacing: 14) {
                Thumb(initial: ProductNaming.isPlaceholder(p.name) ? nil : p.name.first.map(String.init), ref: Thumb.ref(p), size: 50)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("单\(p.baseUnit)卖 ¥\(Money.yuanString(Int(p.priceFen.raw)))")
                        .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                }
                Spacer(minLength: 8)
                Text("选它").font(.system(size: 22, weight: .bold)).foregroundStyle(Tokens.Palette.ink)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background(Tokens.Palette.card, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.line, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("packPick.row.\(p.id.uuidString)")
    }
}
