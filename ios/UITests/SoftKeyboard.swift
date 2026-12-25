import XCTest

/// `typeText` 打完字以后，把系统软键盘固定成「完整显示」再往下走，不靠机器上碰巧的设置。
///
/// 模拟器开机时自带一个键盘输入设备。Xcode 27 的 DeviceHub 开着时会把它换掉，这时 `typeText` 送的按键在系统看来是刚插上了硬件键盘：
/// 软键盘缩到屏幕外，下一次触摸又弹回来。于是紧跟着的那一下点按或拖动只是把键盘叫了回来，按钮从手指底下移走，点了等于没点
/// （12/23、12/24 两晚夜间全量因此红了三条）。没有 DeviceHub 时键盘一直在，这里不点，只确认键盘在屏幕里、停稳了。
/// 只用在顶部是 `ModeBar` 的页面：叫回键盘点的是顶栏正中的标题，那里没有按钮，也不改焦点。
@MainActor
extension XCUIApplication {
    func settleSoftKeyboard(file: StaticString = #filePath, line: UInt = #line) {
        let win = windows.firstMatch.frame, kb = keyboards.firstMatch
        // 弹回来有动画：连续两次量到同一个位置才算停稳。不在屏幕里就点一下叫回来，最多点两次、隔 2 秒
        var last = CGRect.null, taps = 0, nextTap = Date()
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            let now = kb.exists ? kb.frame : .null
            let shown = now.height > 100 && now.maxY <= win.maxY + 1
            if shown, now == last { return }
            last = now
            if !shown, taps < 2, Date() >= nextTap {
                coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
                taps += 1
                nextTap = Date().addingTimeInterval(2)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("打完字以后软键盘没有回到屏幕里：键盘 \(last)，窗口 \(win)，点过顶栏 \(taps) 次", file: file, line: line)
    }
}
