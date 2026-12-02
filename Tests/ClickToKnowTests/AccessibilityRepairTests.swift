import XCTest

@testable import ClickToKnow

/// 「修复授权」的编排验证：重置 TCC 条目 → 清本地签名记录 → 触发系统提示 → 打开设置面板。
/// 所有外部副作用（tccutil / AX 提示 / 系统设置 / LaunchServices）都通过闭包注入替身，
/// 保证单测既不触碰真实 TCC，也不会弹出任何系统窗口。
@MainActor
final class AccessibilityRepairTests: XCTestCase {
    /// 替身调用记录：用引用类型承载，注入的闭包是非隔离上下文，不能直接改 @MainActor 测试类的属性
    private final class CallLog {
        var tccutilBundleIDs: [String] = []
        var promptCount = 0
        var openCount = 0
        /// 密钥授权替身的调用记录与按次返回值
        var hintCount = 0
        var secretAuthorizeCalls = 0
        var secretAuthorizeResults: [Bool] = []
        var authorizedProfileIDs: [UUID] = []
    }

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var record: AccessibilityGrantRecord!
    private var model: AppStatusModel!
    private var log: CallLog!

    override func setUp() {
        super.setUp()
        suiteName = "AccessibilityRepairTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        record = AccessibilityGrantRecord(defaults: defaults)
        model = AppStatusModel(grantRecord: record)
        log = CallLog()
        model.bundleIDProvider = { "com.clicktoknow.app.test" }
        model.registerApplicationBundle = { _ in }
        // 宿主（Terminal / IDE）若已获 AX 授权，真实查询会把 cdhash 写回记录并让「重置后记录清空」的断言必红；
        // 这里固定为未信任，用例只验证编排顺序，不依赖运行机器的授权状态
        model.isTrusted = { false }
        model.promptAccessibility = { [log] in log?.promptCount += 1 }
        model.openAccessibilitySettings = { [log] in log?.openCount += 1 }
    }

    override func tearDown() {
        model = nil
        record = nil
        log = nil
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// 预置一条「曾授权」的签名记录（模拟覆盖安装前的状态）
    private func seedGrantedRecord() {
        _ = record.state(trusted: true, signature: "aaa")
    }

    /// 当前落盘的签名记录
    private var storedSignature: String? {
        defaults.string(forKey: AccessibilityGrantRecord.signatureKey)
    }

    /// 注入记录调用的 tccutil 替身
    private func stubTCCUtil(status: Int32, stderr: String) {
        model.runTCCUtil = { [log] bundleID in
            log?.tccutilBundleIDs.append(bundleID)
            return (status, stderr)
        }
    }

    // MARK: - 成功路径

    /// reset 成功：按 bundle id 调用 tccutil、本地记录被清除、系统提示与设置面板各触发一次、返回 .reset
    func test_resetSuccessClearsRecordAndPrompts() {
        seedGrantedRecord()
        stubTCCUtil(status: 0, stderr: "")

        let outcome = model.repairAccessibilityPermission()

        XCTAssertEqual(outcome, .reset)
        XCTAssertEqual(log.tccutilBundleIDs, ["com.clicktoknow.app.test"])
        XCTAssertEqual(log.promptCount, 1)
        XCTAssertEqual(log.openCount, 1)
        XCTAssertNil(storedSignature, "重置成功后应丢弃旧签名记录，让状态回到「从未授权」重新走授权")
    }

    /// 从未有过记录时修复同样正常走通（旧版本升级上来的用户本机没有签名记录）
    func test_resetSuccessWithoutPriorRecord() {
        stubTCCUtil(status: 0, stderr: "")

        XCTAssertEqual(model.repairAccessibilityPermission(), .reset)
        XCTAssertEqual(log.promptCount, 1)
    }

    // MARK: - 失败路径

    /// reset 失败：保留签名记录（下次仍能识别失效态）、不弹系统提示、返回带退出码的 .resetFailed
    func test_resetFailureKeepsRecordAndSkipsPrompt() {
        seedGrantedRecord()
        stubTCCUtil(status: 1, stderr: "Failed to reset Accessibility permission\n")

        let outcome = model.repairAccessibilityPermission()

        guard case .resetFailed(let message) = outcome else {
            return XCTFail("应返回 .resetFailed，实际 \(outcome)")
        }
        XCTAssertTrue(message.contains("退出码 1"))
        XCTAssertNotNil(storedSignature, "重置失败必须保留签名记录，否则失效态会被误判成「从未授权」")
        XCTAssertEqual(log.promptCount, 0, "重置失败时不应把用户引向一个未刷新的开关")
        XCTAssertEqual(log.openCount, 0)
    }

    /// stderr 含 -10814（LaunchServices 不认识 bundle id）：给出「先从应用程序启动一次」的指引
    func test_applicationNotFoundGivesLaunchFirstHint() {
        stubTCCUtil(status: 1, stderr: "tccutil: Failed to reset Accessibility permission: -10814")

        let outcome = model.repairAccessibilityPermission()

        XCTAssertEqual(outcome, .resetFailed(AccessibilityRepairOutcome.applicationNotRegisteredMessage))
        XCTAssertTrue(AccessibilityRepairOutcome.applicationNotRegisteredMessage.contains("启动一次"))
        XCTAssertEqual(log.promptCount, 0)
    }

    /// tccutil 无法启动（闭包返回 nil）：返回 .resetFailed 并保留记录
    func test_tccutilUnavailableReportsFailure() {
        seedGrantedRecord()
        model.runTCCUtil = { _ in nil }

        let outcome = model.repairAccessibilityPermission()

        guard case .resetFailed(let message) = outcome else {
            return XCTFail("应返回 .resetFailed，实际 \(outcome)")
        }
        XCTAssertTrue(message.contains("无法启动 tccutil"))
        XCTAssertNotNil(storedSignature)
        XCTAssertEqual(log.promptCount, 0)
    }

    // MARK: - 无 bundle id

    /// 没有 bundle id（裸可执行 / 测试进程）：不调 tccutil，但系统按路径授权仍然有效——
    /// 照常弹系统提示并打开设置面板各一次，返回 .noBundleID
    func test_missingBundleIDSkipsTCCUtilButStillPrompts() {
        model.bundleIDProvider = { nil }
        stubTCCUtil(status: 0, stderr: "")

        XCTAssertEqual(model.repairAccessibilityPermission(), .noBundleID)
        XCTAssertTrue(log.tccutilBundleIDs.isEmpty)
        XCTAssertEqual(log.promptCount, 1)
        XCTAssertEqual(log.openCount, 1)
    }

    /// 空 bundle id 与 nil 同等对待：tccutil 对空参数没有意义，提示与面板同样各一次
    func test_emptyBundleIDSkipsTCCUtil() {
        model.bundleIDProvider = { "" }
        stubTCCUtil(status: 0, stderr: "")

        XCTAssertEqual(model.repairAccessibilityPermission(), .noBundleID)
        XCTAssertTrue(log.tccutilBundleIDs.isEmpty)
        XCTAssertEqual(log.promptCount, 1)
        XCTAssertEqual(log.openCount, 1)
    }

    // MARK: - 结果记录（状态页共用来源）

    /// 每条路径都把结果写入 lastRepairOutcome：启动自动修复丢弃返回值时状态页仍能展示原因
    func test_lastRepairOutcomeRecordsFailureForStatusPage() {
        seedGrantedRecord()
        stubTCCUtil(status: 1, stderr: "boom")

        _ = model.repairAccessibilityPermission()

        guard case .resetFailed(let message)? = model.lastRepairOutcome else {
            return XCTFail("lastRepairOutcome 应为 .resetFailed，实际 \(String(describing: model.lastRepairOutcome))")
        }
        XCTAssertTrue(message.contains("退出码 1"))
    }

    /// 用户授权成功（状态变 .granted）后刷新：过期的失败提示被清空，不再误导
    func test_lastRepairOutcomeClearsOnceGranted() {
        model.runTCCUtil = { _ in nil }
        XCTAssertNotNil(model.repairAccessibilityPermission())
        XCTAssertNotNil(model.lastRepairOutcome)

        model.isTrusted = { true }
        model.refresh()

        XCTAssertEqual(model.accessibilityState, .granted)
        XCTAssertNil(model.lastRepairOutcome)
    }

    // MARK: - stderr 脱敏

    /// 进入 UI 的 stderr：去换行、打码疑似凭证、限长
    func test_stderrIsSanitizedAndTruncated() {
        let raw = "  line one\nsk-abcdefghijklmnopqrstuvwxyz123456\n" + String(repeating: "x", count: 400)
        let result = AppStatusModel.sanitizedTCCUtilStderr(raw)
        XCTAssertFalse(result.contains("\n"))
        XCTAssertFalse(result.contains("sk-abcdefghijklmnopqrstuvwxyz123456"))
        XCTAssertLessThanOrEqual(result.count, 160)
    }

    // MARK: - 密钥授权

    /// 菜单栏 / 状态页共用入口：指引确认后调用授权替身，结果如实映射为三态
    func test_authorizeAPIKeysMapsAuthorizerResultAfterConfirmation() {
        let log = CallLog()
        log.secretAuthorizeResults = [true, false]
        model.confirmKeyAuthorization = { [log] in
            log.hintCount += 1
            return true
        }
        model.authorizeAllKeys = { [log] in
            log.secretAuthorizeCalls += 1
            return log.secretAuthorizeResults.removeFirst() ?? false
        }

        XCTAssertEqual(model.authorizeAPIKeys(), .authorized)
        XCTAssertEqual(model.authorizeAPIKeys(), .denied)
        XCTAssertEqual(log.hintCount, 2)
        XCTAssertEqual(log.secretAuthorizeCalls, 2)
    }

    /// 指引里点「暂不」：不碰钥匙串（不会冒出系统弹窗），结果按取消而非拒绝
    func test_cancellingHintSkipsSystemAuthorization() {
        let log = CallLog()
        model.confirmKeyAuthorization = { false }
        model.authorizeAllKeys = { [log] in
            log.secretAuthorizeCalls += 1
            return true
        }

        XCTAssertEqual(model.authorizeAPIKeys(), .cancelled)
        XCTAssertEqual(log.secretAuthorizeCalls, 0)
    }

    /// 编辑弹窗的单配置授权走同一套顺序：指引 → 只为该配置触发系统弹窗
    func test_singleProfileAuthorizationRunsHintThenAuthorizerForThatProfile() {
        let log = CallLog()
        let profile = APIProfile(apiProtocol: .openAICompatible, baseURL: "https://example.com", model: "m")
        model.confirmKeyAuthorization = { true }
        model.authorizeSingleKey = { [log] candidate in
            log.authorizedProfileIDs.append(candidate.id)
            return true
        }

        XCTAssertEqual(model.authorizeAPIKey(for: profile), .authorized)
        XCTAssertEqual(log.authorizedProfileIDs, [profile.id])
    }
}
