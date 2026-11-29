import ShopCore
import SwiftUI

/// 11 商品页「扫码找商品」（T44、§14 H06）：扫到的码查本机条码表。
/// - 单件码、整箱码都认到同一个商品（已停用的也认，`LocalDB.lookup` 不滤停用）：打开它的 22；待确认的打开 22b（和列表上点「改」一样）
/// - 没登记：「这个码还没登记」+「去登记」（04a，中性颜色，不进购物篮）/「接着扫」
enum ProductScanResult: Equatable {
    case product(ProductsView.Target)
    case unregistered(String)

    /// 查码（主键查找，和卖出页 `SellModel.handle` 一样同步调）
    static func resolve(_ db: LocalDB, code: String) throws -> ProductScanResult {
        guard let c = try db.lookup(barcode: code) else { return .unregistered(code) }
        return .product(.init(id: c.product.id, review: c.product.needsReview && !c.product.archived))
    }
}

/// 扫码 sheet：顶栏「扫码找商品」+ 一句提示（或「这个码还没登记」）+ 相机区（取景框、手电筒、手输条码）；扫码枪随时能用。
/// 相机、扫码枪、手输都交给同一个 `ScanHub`（和盘点页一样的用法）。
struct ProductsScanSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    let db: LocalDB
    let fixture: SellFixture
    /// 认出了商品：交给商品页（关 sheet 再打开 22 / 22b）
    let onFound: (ProductsView.Target) -> Void
    /// 「去登记」：交给商品页（关 sheet 再推 04a）
    let onRegister: (String) -> Void
    let onClose: () -> Void

    @State private var hub = ScanHub(feedback: ScanFeedback.shared)
    @State private var permission: CameraPermission
    @State private var unknown: String?
    @State private var error: String?
    @State private var torchOn = false
    @State private var showManual = false
    @State private var fed = false
    /// 已经认出一个、正在关：后面再来的码不理
    @State private var finished = false

    init(db: LocalDB, fixture: SellFixture, onFound: @escaping (ProductsView.Target) -> Void,
         onRegister: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.db = db; self.fixture = fixture
        self.onFound = onFound; self.onRegister = onRegister; self.onClose = onClose
        _permission = State(initialValue: CameraPermission(forced: fixture.camera))
    }

    private var cameraOn: Bool { unknown == nil && !showManual && !finished }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let layout = ScanLayout(size: geo.size, insets: geo.safeAreaInsets, compact: typeSize.isAccessibilitySize)
                VStack(spacing: 0) {
                    // 顶栏和别的页一样带待传状态（没有它时 ModeBar 右边占位的隐藏返回钮会被遍历当成入口）
                    ModeBar(title: "扫码找商品", pendingCount: app.figures.pendingCount, offline: app.offline, onBack: { close() })
                    if let code = unknown {
                        unregistered(code)
                    } else {
                        hint.frame(maxWidth: .infinity, maxHeight: .infinity)
                        CameraStrip(hub: hub, permission: permission, paused: !cameraOn, torchOn: torchOn, layout: layout,
                                    onTorch: toggleTorch, onManual: { showManual = true })
                    }
                }
            }
            .background(Tokens.Palette.paper.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .scannerInput(hub, active: !showManual && !finished)
            .refreshesCameraPermission(permission)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("page.productsScan")
            .navigationDestination(isPresented: $showManual) {
                ManualCodeView(db: db, mode: .neutral, fixture: fixture.manual) { code in
                    showManual = false
                    _ = hub.receive(code, from: .manual)
                }
            }
        }
        .onAppear {
            hub.handler = { scan in handle(scan.code) }
        }
        .onDisappear { if torchOn { _ = Torch.set(false); torchOn = false } }
        .task {
            guard !fed else { return }
            fed = true
            #if DEBUG
            if let scanner = fixture.scanner { await scanner.run(into: hub) }
            #endif
        }
    }

    private func handle(_ code: String) -> ScanOutcome {
        guard !finished else { return .ignored }
        error = nil
        do {
            switch try ProductScanResult.resolve(db, code: code) {
            case .product(let t):
                finished = true
                onFound(t)
                return .known
            case .unregistered(let c):
                unknown = c
                return .unknown
            }
        } catch {
            self.error = "没查到，再扫一次"
            return .unknown
        }
    }

    private func close() {
        finished = true
        onClose()
    }

    private func toggleTorch() {
        if let now = Torch.set(!torchOn) { torchOn = now }
    }

    private var hint: some View {
        VStack(spacing: 10) {
            Image(systemName: "barcode.viewfinder").font(.system(size: 40, weight: .semibold)).foregroundStyle(Tokens.Palette.ink)
                .accessibilityHidden(true)
            Text("扫一下商品上的条码").font(TypeScale.title).foregroundStyle(Tokens.Palette.ink)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text(error ?? "单个的码、整箱的码都行，扫到就打开这个商品")
                .font(TypeScale.secondary).foregroundStyle(error == nil ? Tokens.Palette.ink2 : Tokens.Palette.sell)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("productsScan.hint")
    }

    /// 没登记的码：说清楚是哪个码，「去登记」/「接着扫」（扫码枪、手输照常能换一个码）
    private func unregistered(_ code: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "questionmark.square.dashed").font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.ink).accessibilityHidden(true)
                Text("这个码还没登记").font(TypeScale.title.weight(.bold)).foregroundStyle(Tokens.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("productsScan.unknown")
                Text("条码 \(code)").font(TypeScale.body).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("productsScan.code")
                Text("店里还没有这个商品。登记一下，以后扫到就认得了")
                    .font(TypeScale.secondary).foregroundStyle(Tokens.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if NewProduct.isRegistrable(code) {
                    PrimaryButton("去登记", systemImage: "plus", style: .dark) {
                        finished = true
                        onRegister(code)
                    }
                    .accessibilityIdentifier("productsScan.register")
                    .padding(.top, 6)
                }
                PrimaryButton("接着扫", systemImage: "barcode.viewfinder", style: .ghost, size: .medium) {
                    unknown = nil
                    hub.inputResumed()
                }
                .accessibilityIdentifier("productsScan.again")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
