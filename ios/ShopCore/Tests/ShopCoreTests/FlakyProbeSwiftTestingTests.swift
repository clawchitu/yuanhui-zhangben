import Foundation
import Testing

/// 探针，合并前删掉：Swift Testing 用例第一次红、重跑时绿，看 xcodebuild 重跑时的真实日志。
@Suite struct FlakyProbeSuite {
    @Test func probeFirstRedThenGreen() throws {
        let mark = FileManager.default.temporaryDirectory.appendingPathComponent("yh-flaky-probe-swift-testing")
        if FileManager.default.fileExists(atPath: mark.path) { return }
        try Data().write(to: mark)
        Issue.record("探针：第一次故意失败，重跑应通过")
    }
}
