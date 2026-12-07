import XCTest

@testable import ClickToKnow

/// 「程序坞图标显隐」的配置面：默认显示（升级用户行为不变）、往返持久化、
/// 只发专用广播让 AppDelegate 切激活策略，不得触发 LLM / 隐私广播（那会清缓存并关掉正在展示的弹窗）。
final class DockIconVisibilityTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suiteName = "ctk-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        config = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// 未设置过开关：默认显示程序坞图标，与升级前一致
    func testDockIconDefaultsToVisible() {
        XCTAssertTrue(config.showsDockIcon)
    }

    /// 往返持久化，并只发专用广播一次（同值重复写入无副作用）
    func testDockIconPersistsAndBroadcastsOnce() {
        var dockBroadcasts = 0
        var llmBroadcasts = 0
        var privacyBroadcasts = 0
        let dockObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.dockIconVisibilityChangedNotification, object: nil, queue: nil
        ) { _ in dockBroadcasts += 1 }
        let llmObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in llmBroadcasts += 1 }
        let privacyObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.privacyChangedNotification, object: nil, queue: nil
        ) { _ in privacyBroadcasts += 1 }
        defer {
            NotificationCenter.default.removeObserver(dockObserver)
            NotificationCenter.default.removeObserver(llmObserver)
            NotificationCenter.default.removeObserver(privacyObserver)
        }

        config.showsDockIcon = false
        XCTAssertFalse(config.showsDockIcon)
        XCTAssertEqual(defaults.object(forKey: "showsDockIcon") as? Bool, false)
        XCTAssertEqual(dockBroadcasts, 1, "切换后要广播一次，供 AppDelegate 切激活策略")

        config.showsDockIcon = false // 同值重复写入不产生副作用
        XCTAssertEqual(dockBroadcasts, 1)

        // 另一个 AppConfig 实例读同一 suite：证明真的落了盘（重启后仍隐藏）
        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertFalse(reloaded.showsDockIcon)

        config.showsDockIcon = true
        XCTAssertTrue(config.showsDockIcon)
        XCTAssertEqual(dockBroadcasts, 2, "重新显示同样要广播")

        XCTAssertEqual(llmBroadcasts, 0, "纯 UI 开关不得触发 LLM 配置变更广播（会清缓存并关弹窗）")
        XCTAssertEqual(privacyBroadcasts, 0, "也不得触发隐私广播")
    }

    /// 手改持久化值类型损坏：读取回落默认显示，不得崩溃
    func testCorruptedValueFallsBackToVisible() {
        defaults.set("yes", forKey: "showsDockIcon")
        XCTAssertTrue(config.showsDockIcon)
    }
}
