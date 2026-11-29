import ShopCore
import SwiftUI

/// 22「加整箱码」扫到一个码之后怎么办（§14 H08）。一个码只属于一个商品（`product_barcodes` 主键是店 + 码），
/// 被占用的一律不挪（§4.4：要挪先解除再挂，必须是人明确做的两步）。
enum AddPackCheck: Equatable {
    /// 没登记过：进 05 挂成这个商品的整箱码
    case free(String)
    /// 就是这个商品单个的码
    case ownUnit
    /// 已经是这个商品的整箱码
    case ownPack
    /// 现在是别的商品的码（`pack` = 整箱码）
    case taken(name: String, pack: Bool)

    /// 查码（主键查找，和商品页扫码一样同步调；不滤停用：停用商品的码也是占着的）
    static func resolve(_ db: LocalDB, code: String, productId: UUID) throws -> AddPackCheck {
        guard let c = try db.lookup(barcode: code) else { return .free(code) }
        if c.product.id == productId { return c.barcode.isPack ? .ownPack : .ownUnit }
        return .taken(name: c.product.name, pack: c.barcode.isPack)
    }

    /// 不能加时的一句话
    var message: String? {
        switch self {
        case .free: nil
        case .ownUnit: "这是这个商品单个的码，不能当整箱码"
        case .ownPack: "这个码已经是这个商品的整箱码了，不用再加"
        case .taken(let name, true): "这个码现在是「\(name)」的整箱码，不挪过来。要挂到这里，先去「\(name)」里把它删掉"
        case .taken(let name, false): "这个码现在是「\(name)」的单件码，不能挂到这里"
        }
    }
}

/// 「加整箱码」整屏页：扫一下整箱外面的码（相机、扫码枪、手输都行，和商品页扫码同一套）→ 没登记的进 05（商品固定是这一样）；
/// 被占用的就在这页说清楚是谁的、不挪。存好了交回 22（`onDone`），22 重读整箱码列表。
struct AddPackView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    let product: Product
    let onDone: () -> Void
    let onClose: () -> Void

    @State private var hub = ScanHub(feedback: ScanFeedback.shared)
    @State private var permission: CameraPermission
    @State private var notice: String?
    @State private var torchOn = false
    @State private var showManual = false
    @State private var linking: ProductsView.RegisterCode?
    @State private var fed = false

    init(product: Product, camera: CameraAccess?, onDone: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.product = product; self.onDone = onDone; self.onClose = onClose
        _permission = State(initialValue: CameraPermission(forced: camera))
    }

    private var covered: Bool { showManual || linking != nil }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let layout = ScanLayout(size: geo.size, insets: geo.safeAreaInsets, compact: typeSize.isAccessibilitySize)
                VStack(spacing: 0) {
                    ModeBar(title: "加整箱码", pendingCount: app.figures.pendingCount, offline: app.offline, onBack: onClose)
                    hint.frame(maxWidth: .infinity, maxHeight: .infinity)
                    CameraStrip(hub: hub, permission: permission, paused: covered, torchOn: torchOn, layout: layout,
                                onTorch: toggleTorch, onManual: { showManual = true })
                }
            }
            .background(Tokens.Palette.paper.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .scannerInput(hub, active: !covered)
            .refreshesCameraPermission(permission)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("page.addPack")
            .navigationDestination(isPresented: $showManual) {
                ManualCodeView(db: app.db, mode: .neutral, pendingCount: app.figures.pendingCount,
                               fixture: ManualFixture(tab: .code), acceptsNew: true) { code in
                    showManual = false
                    _ = hub.receive(code, from: .manual)
                }
            }
            .navigationDestination(item: $linking) { r in
                LinkPackView(db: app.db, barcode: r.code, mode: .neutral, pendingCount: app.figures.pendingCount,
                             product: product, fixture: app.sellFixture.newProduct, lockProduct: true) { _ in
                    app.refreshPending()
                    onDone()
                }
            }
        }
        .onAppear { hub.handler = { scan in handle(scan.code) } }
        .onChange(of: linking) { _, l in if l == nil { hub.inputResumed() } }
        .onDisappear { if torchOn { _ = Torch.set(false); torchOn = false } }
        .task {
            guard !fed else { return }
            fed = true
            #if DEBUG
            if let scanner = app.sellFixture.scanner { await scanner.run(into: hub) }
            #endif
        }
    }

    private func handle(_ code: String) -> ScanOutcome {
        guard linking == nil else { return .ignored }
        let check = (try? AddPackCheck.resolve(app.db, code: code, productId: product.id)) ?? .ownUnit
        if case .free(let c) = check {
            notice = nil
            linking = .init(code: c)
            return .known
        }
        notice = check.message
        return .unknown
    }

    private func toggleTorch() {
        if let now = Torch.set(!torchOn) { torchOn = now }
    }

    private var hint: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "shippingbox").font(.system(size: 40, weight: .semibold)).foregroundStyle(Tokens.Palette.ink)
                    .accessibilityHidden(true)
                Text("扫一下整箱（整条）外面的码").font(TypeScale.title).foregroundStyle(Tokens.Palette.ink)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text("挂到「\(product.name)」上，以后扫这个码按整箱算")
                    .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if let notice {
                    Text(notice).font(TypeScale.body.weight(.bold)).foregroundStyle(Tokens.Palette.sell)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("addPack.notice")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
