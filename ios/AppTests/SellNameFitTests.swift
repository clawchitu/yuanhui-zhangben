import XCTest
@testable import YuanhuiZhangben

/// t-20：卖出页最上面那一行名称收几档（屏幕矮 + 大字时加减不被结算条盖住）
final class SellNameFitTests: XCTestCase {
    /// 放得下不动；放不下一档一档收，最多到 2（一行）
    func testStepsUpUntilFitsThenStops() {
        XCTAssertEqual(SellView.nextNameFit(level: 0, rowHeight: 150, budget: 165), 0, "放得下：原样")
        XCTAssertEqual(SellView.nextNameFit(level: 0, rowHeight: 236, budget: 165), 1, "放不下：收到两行")
        XCTAssertEqual(SellView.nextNameFit(level: 1, rowHeight: 176, budget: 165), 2, "两行还放不下：收到一行")
        XCTAssertEqual(SellView.nextNameFit(level: 2, rowHeight: 170, budget: 165), 2, "最多收到一行")
    }

    /// 只收不放：收过之后这一行变矮、能给的高度变大，都不往回放（不来回跳）
    func testNeverLoosens() {
        XCTAssertEqual(SellView.nextNameFit(level: 1, rowHeight: 120, budget: 300), 1)
        XCTAssertEqual(SellView.nextNameFit(level: 2, rowHeight: 90, budget: 300), 2)
    }

    /// 差半个点以内算放得下（量出来的浮点误差）
    func testHalfPointTolerance() {
        XCTAssertEqual(SellView.nextNameFit(level: 0, rowHeight: 165.4, budget: 165), 0)
    }
}
