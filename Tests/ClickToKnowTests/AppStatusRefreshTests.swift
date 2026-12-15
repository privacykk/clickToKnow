import XCTest

@testable import ClickToKnow

/// 统计 `apiProfiles` 被读取次数的 UserDefaults 替身。
/// `AppConfig.apiProfiles` 的 getter 每次都会 `data(forKey:)` + JSONDecoder，
/// 数这个调用次数就等于数「配置列表被解码了几次」。
private final class CountingDefaults: UserDefaults {
    /// `apiProfiles` 键被读取的次数
    var apiProfilesReads = 0

    override func data(forKey defaultName: String) -> Data? {
        if defaultName == "apiProfiles" { apiProfilesReads += 1 }
        return super.data(forKey: defaultName)
    }
}

/// `AppStatusModel.refresh()` 的解码次数与字段口径。
///
/// 状态页按 1s 轮询，原先每个 LLM 属性各读一次配置、每次都重新解码 `apiProfiles` JSON
/// （实测约 8 次/轮）。这里锁住「一次 refresh 只解码一次」，并逐字段核对改用快照后
/// 各属性与旧读取链完全同口径——性能优化不允许顺手改语义。
@MainActor
final class AppStatusRefreshTests: XCTestCase {
    private var suiteName: String!
    private var defaults: CountingDefaults!
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!
    private var model: AppStatusModel!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "AppStatusRefreshTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(CountingDefaults(suiteName: suiteName), "无法创建隔离 suite")
        defaults.removePersistentDomain(forName: suiteName)
        secrets = TestHelpers.InMemorySecretStore()
        config = AppConfig(defaults: defaults, secrets: secrets)
        let isolated = config!
        model = AppStatusModel(grantRecord: AccessibilityGrantRecord(defaults: defaults))
        // 不触碰真实 TCC / 真实钥匙串：信任态固定为未授权，配置走隔离 suite + 内存密钥存储
        model.isTrusted = { false }
        model.configProvider = { isolated }
    }

    override func tearDown() {
        model = nil
        config = nil
        secrets = nil
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// 建一套双配置：生效项有密钥，另一项没有
    @discardableResult
    private func seedProfiles() -> (main: APIProfile, other: APIProfile) {
        let main = TestHelpers.makeProfile(model: "deepseek-chat")
        let other = TestHelpers.makeProfile(
            apiProtocol: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-x"
        )
        config.upsertProfile(main)
        config.upsertProfile(other)
        config.activeProfileID = main.id
        XCTAssertTrue(config.setAPIKey("sk-refresh", for: main))
        return (main, other)
    }

    // MARK: - 解码次数

    /// 一次 `refresh()` 内 `apiProfiles` 只解码一次（原先约 8 次）
    func test_refreshDecodesAPIProfilesExactlyOnce() {
        seedProfiles()
        // 先预热一轮（快照内部会先走一遍读取），再清零，单独量一次 refresh()
        model.refresh()
        defaults.apiProfilesReads = 0

        model.refresh()

        XCTAssertEqual(defaults.apiProfilesReads, 1, "一次 refresh() 只应解码一次 apiProfiles")
    }

    /// 没有任何配置时同样只解码一次（空列表也要读一次才知道是空）
    func test_refreshWithoutProfilesStillDecodesOnce() {
        model.refresh()
        defaults.apiProfilesReads = 0

        model.refresh()

        XCTAssertEqual(defaults.apiProfilesReads, 1)
    }

    // MARK: - 字段口径与旧读取链逐字段对齐

    /// 快照取回的各字段必须与原先逐属性读取的结果完全一致
    func test_refreshMatchesLegacyReadChainFieldByField() {
        seedProfiles()

        model.refresh()

        XCTAssertEqual(model.llmStatus, config.llmStatus)
        XCTAssertEqual(model.activeModel, config.activeProfile?.model ?? "")
        XCTAssertEqual(model.activeBaseURL, config.baseURL)
        XCTAssertEqual(model.activeProtocolName, config.activeProfile?.apiProtocol.displayName ?? "")
        XCTAssertEqual(model.profileCount, config.apiProfiles.count)
        XCTAssertEqual(model.keySource, config.apiKeySource)
        XCTAssertEqual(model.maskedKey, config.maskedAPIKey)
    }

    /// 无配置时的兜底口径：未配置、空字段、密钥来源为无、不回显掩码
    func test_refreshWithoutProfilesReportsNotConfigured() throws {
        try XCTSkipUnless(
            (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty,
            "环境变量提供全局密钥时密钥来源恒为 environment，无配置口径不可测"
        )

        model.refresh()

        XCTAssertEqual(model.llmStatus, .notConfigured)
        XCTAssertEqual(model.profileCount, 0)
        XCTAssertEqual(model.activeModel, "")
        XCTAssertEqual(model.activeBaseURL, "")
        XCTAssertEqual(model.activeProtocolName, "")
        XCTAssertEqual(model.keySource, .none)
        XCTAssertNil(model.maskedKey)
    }

    /// 切换生效配置后刷新：生效项字段全部跟着换（快照里的 activeProfile 与旧读取链同口径）
    func test_refreshFollowsActiveProfileSwitch() {
        let (_, other) = seedProfiles()
        config.activeProfileID = other.id

        model.refresh()

        XCTAssertEqual(model.activeModel, other.model)
        XCTAssertEqual(model.activeBaseURL, other.baseURL)
        XCTAssertEqual(model.activeProtocolName, other.apiProtocol.displayName)
        XCTAssertEqual(model.profileCount, 2)
        XCTAssertEqual(model.llmStatus, config.llmStatus)
        XCTAssertEqual(model.keySource, config.apiKeySource)
        XCTAssertEqual(model.maskedKey, config.maskedAPIKey)
    }
}
