import Foundation
import XCTest

/// S30 提审包的两样合规声明：隐私清单进了 App 包、内容和商店隐私标签一致；Info.plist 声明不含非豁免加密。
/// 标签的人工答案见 docs/appstore/submission.md「隐私」；改了这里的数据类型，那边和 yuanhuishop.cn/privacy 要一起改。
final class S30Tests: XCTestCase {
    private func manifest() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"), "App 包里没有 PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func testPrivacyManifestMatchesStoreLabel() throws {
        let m = try manifest()
        XCTAssertEqual(m["NSPrivacyTracking"] as? Bool, false, "不追踪")
        XCTAssertEqual((m["NSPrivacyTrackingDomains"] as? [String])?.count, 0)
        let types = try XCTUnwrap(m["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        XCTAssertEqual(Set(types.compactMap { $0["NSPrivacyCollectedDataType"] as? String }), [
            "NSPrivacyCollectedDataTypeUserID", "NSPrivacyCollectedDataTypeDeviceID",
            "NSPrivacyCollectedDataTypePhotosorVideos", "NSPrivacyCollectedDataTypeOtherUserContent",
            "NSPrivacyCollectedDataTypePhoneNumber", "NSPrivacyCollectedDataTypeOtherFinancialInfo",
        ])
        for t in types {
            XCTAssertEqual(t["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
            XCTAssertEqual(t["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            XCTAssertEqual(t["NSPrivacyCollectedDataTypePurposes"] as? [String], ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
        }
        let apis = try XCTUnwrap(m["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasons: [String: [String]] = [:]
        for a in apis { reasons[a["NSPrivacyAccessedAPIType"] as? String ?? ""] = a["NSPrivacyAccessedAPITypeReasons"] as? [String] }
        XCTAssertEqual(reasons, [
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
        ])
    }

    func testInfoPlistDeclaresNoNonExemptEncryptionAndCameraPurpose() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["ITSAppUsesNonExemptEncryption"] as? Bool, false)
        XCTAssertEqual(info["NSCameraUsageDescription"] as? String, "扫商品条码、扫登录码、给商品拍照要用相机")
        XCTAssertNil(info["NSPhotoLibraryUsageDescription"], "从相册选用系统 PhotosPicker，不要相册权限")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "元辉账本", "和 App 备案的名称逐字一致")
    }

    /// 提审的是 App Store Connect 里的「1.0」版本：构建的版本号对不上，ASC 不让选这个构建（docs/appstore/submission.md 清单第 7 步）。
    /// build 号（CFBundleVersion）在 archive 时用 ios/scripts/build-number.py（北京时间 YYDDDHHmm）覆盖，格式由 server/test/build-number.test.ts 管；这里只要求是纯数字。
    func testMarketingVersionMatchesStoreVersion() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "1.0")
        let build = try XCTUnwrap(info["CFBundleVersion"] as? String)
        XCTAssertFalse(build.isEmpty)
        XCTAssertTrue(build.allSatisfy(\.isASCII) && build.allSatisfy(\.isNumber), "build 号要纯数字：\(build)")
    }
}
