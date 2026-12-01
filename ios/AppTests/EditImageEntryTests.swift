import ShopCore
import XCTest
@testable import YuanhuiZhangben

/// t-19：改商品页「换商品图」问候选用哪个条码
final class EditImageEntryTests: XCTestCase {
    private let id = UUID()

    private func unit(_ code: String) throws -> BarcodeRecord { try BarcodeRecord(barcode: code, productId: id, unitName: "瓶") }
    private func pack(_ code: String) throws -> BarcodeRecord { try BarcodeRecord(barcode: code, productId: id, packQty: 12, unitName: "箱") }

    /// 单个的码和整箱码都有：不管谁排前面，都用单个的码
    func testUnitCodePreferredOverPack() throws {
        XCTAssertEqual(EditProductModel.imageBarcode([try pack("6901035600023"), try unit("6901035600016")]), "6901035600016")
        XCTAssertEqual(EditProductModel.imageBarcode([try unit("6901035600016"), try pack("6901035600023")]), "6901035600016")
    }

    /// 只有整箱码（这箱单独卖以外的老数据）：用整箱码
    func testPackOnlyFallsBackToPack() throws {
        XCTAssertEqual(EditProductModel.imageBarcode([try pack("6901035600023")]), "6901035600023")
    }

    /// 一个码都没有：不给换（入口不出现）
    func testNoBarcodeNoEntry() {
        XCTAssertNil(EditProductModel.imageBarcode([]))
    }
}
