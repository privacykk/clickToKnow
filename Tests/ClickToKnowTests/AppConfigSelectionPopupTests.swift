import XCTest

@testable import ClickToKnow

/// 「划词弹窗」的两条持久化键（R1.1 / R1.2 / R1.3 / R1.5 / R1.8）：
/// - `selectionPopupEnabled` 默认关闭，切换时落盘并发**专用**通知（监听由 AppDelegate 装卸，
///   绝不能发 llmConfigChanged —— 那会清查询缓存并关掉正在展示的结果弹窗）；
/// - `selectionPopupMinLength` 默认 2、范围 1…20，读取侧兜底收敛，setter **刻意不广播**
///   （触发器每次判定实时读取，参照 `pinsFollowUpPanel` 模式）。
final class AppConfigSelectionPopupTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-selection-popup")
        config = TestHelpers.makeConfig(defaults: suite.defaults, secrets: TestHelpers.InMemorySecretStore())
    }

    override func tearDown() {
        suite.cleanUp()
        config = nil
        suite = nil
        super.tearDown()
    }

    // MARK: - 默认值

    /// 未设置过：开关默认关闭、最小字数默认 2（升级用户行为与升级前完全一致）
    func testDefaultsAreDisabledAndTwoCharacters() {
        XCTAssertFalse(config.selectionPopupEnabled)
        XCTAssertEqual(config.selectionPopupMinLength, 2)
        XCTAssertEqual(AppConfig.defaultSelectionPopupMinLength, 2)
        XCTAssertEqual(AppConfig.selectionPopupMinLengthRange, 1...20)
    }

    // MARK: - 开关：持久化 + 专用广播

    /// 开关往返持久化；只在值变化时发专用通知一次，且绝不触发 LLM / 隐私广播
    func testEnabledPersistsAndBroadcastsDedicatedNotificationOnly() {
        var selectionBroadcasts = 0
        var llmBroadcasts = 0
        var privacyBroadcasts = 0
        let selectionObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.selectionPopupSettingsChangedNotification, object: nil, queue: nil
        ) { _ in selectionBroadcasts += 1 }
        let llmObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in llmBroadcasts += 1 }
        let privacyObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.privacyChangedNotification, object: nil, queue: nil
        ) { _ in privacyBroadcasts += 1 }
        defer {
            NotificationCenter.default.removeObserver(selectionObserver)
            NotificationCenter.default.removeObserver(llmObserver)
            NotificationCenter.default.removeObserver(privacyObserver)
        }

        config.selectionPopupEnabled = true
        XCTAssertTrue(config.selectionPopupEnabled)
        XCTAssertEqual(suite.defaults.object(forKey: "selectionPopupEnabled") as? Bool, true)
        XCTAssertEqual(selectionBroadcasts, 1)

        config.selectionPopupEnabled = true // 同值重复写入不产生副作用
        XCTAssertEqual(selectionBroadcasts, 1)

        // 另一个实例读同一 suite：证明真的落了盘（重启后仍是开启）
        let reloaded = TestHelpers.makeConfig(defaults: suite.defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertTrue(reloaded.selectionPopupEnabled)

        config.selectionPopupEnabled = false
        XCTAssertFalse(config.selectionPopupEnabled)
        XCTAssertEqual(selectionBroadcasts, 2, "关闭同样要广播（AppDelegate 据此拆监听并收起操作条）")

        XCTAssertEqual(llmBroadcasts, 0, "开关不改变释义内容，不得发 LLM 配置变更广播（会清缓存并关弹窗）")
        XCTAssertEqual(privacyBroadcasts, 0, "也不得发隐私广播")
    }

    /// 手改持久化值类型损坏：读取回落「关闭」，不得崩溃、不得变成开启
    func testCorruptedEnabledValueFallsBackToDisabled() {
        suite.defaults.set("yes", forKey: "selectionPopupEnabled")
        XCTAssertFalse(config.selectionPopupEnabled)
    }

    // MARK: - 最小字数：收敛 + 不广播

    /// 读写往返：合法值原样落盘，不广播（触发时实时读取即可）
    func testMinLengthPersistsWithoutBroadcasting() {
        var selectionBroadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.selectionPopupSettingsChangedNotification, object: nil, queue: nil
        ) { _ in selectionBroadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.selectionPopupMinLength = 7
        XCTAssertEqual(config.selectionPopupMinLength, 7)
        XCTAssertEqual(suite.defaults.object(forKey: "selectionPopupMinLength") as? Int, 7)
        XCTAssertEqual(selectionBroadcasts, 0, "最小字数属纯行为开关：不广播，避免拖滑杆产生通知风暴")
    }

    /// 越界收敛：0 → 1、999 → 20（写侧与读侧同口径）
    func testMinLengthClampsOutOfRangeWrites() {
        config.selectionPopupMinLength = 0
        XCTAssertEqual(config.selectionPopupMinLength, 1)
        XCTAssertEqual(suite.defaults.integer(forKey: "selectionPopupMinLength"), 1)

        config.selectionPopupMinLength = 999
        XCTAssertEqual(config.selectionPopupMinLength, 20)
        XCTAssertEqual(suite.defaults.integer(forKey: "selectionPopupMinLength"), 20)

        XCTAssertEqual(AppConfig.clampedSelectionPopupMinLength(-5), 1)
        XCTAssertEqual(AppConfig.clampedSelectionPopupMinLength(0), 1)
        XCTAssertEqual(AppConfig.clampedSelectionPopupMinLength(2), 2)
        XCTAssertEqual(AppConfig.clampedSelectionPopupMinLength(21), 20)
    }

    /// 手改持久化值越界 / 类型损坏：读取侧收敛，负数不会变成「任何选区都触发」
    func testMinLengthReadSideClampsCorruptedValues() {
        suite.defaults.set(0, forKey: "selectionPopupMinLength")
        XCTAssertEqual(config.selectionPopupMinLength, 1)

        suite.defaults.set(1_000, forKey: "selectionPopupMinLength")
        XCTAssertEqual(config.selectionPopupMinLength, 20)

        suite.defaults.set("three", forKey: "selectionPopupMinLength")
        XCTAssertEqual(config.selectionPopupMinLength, AppConfig.defaultSelectionPopupMinLength)
    }

    /// 两条键互不影响：改最小字数不会顺带改开关状态
    func testKeysAreIndependent() {
        config.selectionPopupEnabled = true
        config.selectionPopupMinLength = 5
        XCTAssertTrue(config.selectionPopupEnabled)
        XCTAssertEqual(config.selectionPopupMinLength, 5)
    }
}