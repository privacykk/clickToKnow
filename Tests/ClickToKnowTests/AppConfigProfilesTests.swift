import XCTest

@testable import ClickToKnow

/// 多配置存储：增删改、生效项回退、单配置时代迁移。
/// 每个用例用独立 UserDefaults suite 隔离，不碰真实配置。
final class AppConfigProfilesTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var defaults: UserDefaults { suite.defaults }
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-test")
        secrets = TestHelpers.InMemorySecretStore()
        config = TestHelpers.makeConfig(defaults: defaults, secrets: secrets)
    }

    override func tearDown() {
        suite.cleanUp()
        super.tearDown()
    }

    func testUpsertAppendsThenUpdatesInPlace() {
        let profile = TestHelpers.makeProfile()
        config.upsertProfile(profile)
        XCTAssertEqual(config.apiProfiles, [profile])

        var updated = profile
        updated.model = "deepseek-reasoner"
        config.upsertProfile(updated)
        XCTAssertEqual(config.apiProfiles, [updated], "同 id 应原地更新而非追加")
    }

    func testActiveProfileFallsBackToFirstWhenIDMissing() {
        let first = TestHelpers.makeProfile(model: "m1")
        let second = TestHelpers.makeProfile(model: "m2")
        config.upsertProfile(first)
        config.upsertProfile(second)

        XCTAssertEqual(config.activeProfile, first, "未显式选中时回退列表第一项")
        config.activeProfileID = second.id
        XCTAssertEqual(config.activeProfile, second)
        config.activeProfileID = UUID() // 已被删除/损坏的 id
        XCTAssertEqual(config.activeProfile, first, "选中项失效时回退列表第一项")
    }

    func testDeleteProfileReassignsActiveAndRemovesKey() {
        let first = TestHelpers.makeProfile(model: "m1")
        let second = TestHelpers.makeProfile(model: "m2")
        config.upsertProfile(first)
        config.upsertProfile(second)
        config.activeProfileID = first.id

        config.deleteProfile(id: first.id)
        XCTAssertEqual(config.apiProfiles, [second])
        XCTAssertEqual(config.activeProfileID, second.id, "生效项被删后切到剩余第一项")
    }

    func testEffectiveViewReadsFromActiveProfile() {
        let profile = TestHelpers.makeProfile(
            apiProtocol: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-haiku-4-5"
        )
        config.upsertProfile(profile)
        config.activeProfileID = profile.id

        XCTAssertEqual(config.baseURL, "https://api.anthropic.com")
        XCTAssertEqual(config.model, "claude-haiku-4-5")
        XCTAssertEqual(config.apiProtocol, .anthropic)
    }

    /// 单配置时代（baseURL/model/apiProtocol 三个 defaults 键）升级后应迁移为首个 profile 并置为生效
    func testLegacySingleConfigMigratesToProfile() {
        defaults.set("https://api.deepseek.com", forKey: "baseURL")
        defaults.set("deepseek-chat", forKey: "model")
        defaults.set("anthropic", forKey: "apiProtocol")

        config.migrateLegacyConfigIfNeeded()

        XCTAssertEqual(config.apiProfiles.count, 1)
        let profile = config.apiProfiles.first
        XCTAssertEqual(profile?.baseURL, "https://api.deepseek.com")
        XCTAssertEqual(profile?.model, "deepseek-chat")
        XCTAssertEqual(profile?.apiProtocol, .anthropic)
        XCTAssertEqual(config.activeProfileID, profile?.id)
        XCTAssertNil(defaults.string(forKey: "baseURL"), "迁移后遗留端点键应移除")
        XCTAssertNil(defaults.string(forKey: "model"))
        XCTAssertNil(defaults.string(forKey: "apiProtocol"))
    }

    /// 迁移幂等：已有配置列表时不再触发单配置迁移
    func testMigrationIsIdempotentWhenProfilesExist() {
        let existing = TestHelpers.makeProfile(model: "existing")
        config.upsertProfile(existing)
        defaults.set("https://legacy.example.com", forKey: "baseURL")

        config.migrateLegacyConfigIfNeeded()

        XCTAssertEqual(config.apiProfiles, [existing])
        XCTAssertEqual(defaults.string(forKey: "baseURL"), "https://legacy.example.com",
                       "已有配置列表时不动遗留键")
    }

    func testEmptyLegacyConfigDoesNotCreateProfile() {
        config.migrateLegacyConfigIfNeeded()
        XCTAssertTrue(config.apiProfiles.isEmpty)
        XCTAssertNil(config.activeProfileID)
    }

    // MARK: - 设置页快照

    /// 快照一次读出：行状态 / 密钥来源 / 生效标记与逐项读取一致，且生效项回退规则相同
    func testProfileSnapshotMatchesPerProfileReads() throws {
        try XCTSkipUnless(
            (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty,
            "环境变量提供全局密钥时来源判定不同"
        )
        let first = TestHelpers.makeProfile(model: "m1")
        let second = TestHelpers.makeProfile(model: "m2")
        config.upsertProfile(first)
        config.upsertProfile(second)
        config.activeProfileID = second.id
        XCTAssertTrue(config.setAPIKey("sk-second", for: second))

        let snapshot = config.profileSnapshot()

        XCTAssertEqual(snapshot.activeProfile, second)
        XCTAssertEqual(snapshot.rows.map(\.profile), [first, second])
        XCTAssertEqual(snapshot.rows.map(\.isActive), [false, true])
        XCTAssertEqual(snapshot.rows.map(\.status), [first, second].map { config.llmStatus(for: $0) })
        XCTAssertEqual(snapshot.rows.map(\.keySource), [first, second].map { config.storedKeySource(for: $0) })
        XCTAssertEqual(snapshot.rows.map(\.keyMask), [nil, AppConfig.mask("sk-second")])
        XCTAssertEqual(snapshot.rows.map(\.hasStoredKey), [false, true])
        XCTAssertEqual(snapshot.llmStatus, config.llmStatus)
        XCTAssertEqual(snapshot.keySource, config.apiKeySource)
        XCTAssertEqual(snapshot.maskedKey, config.maskedAPIKey)
        XCTAssertTrue(snapshot.authorizationPending.isEmpty)
    }

    /// 没有任何配置时快照为空列表、未配置态，不抛错
    func testProfileSnapshotIsEmptyWhenNoProfiles() {
        let snapshot = config.profileSnapshot()
        XCTAssertNil(snapshot.activeProfile)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(snapshot.llmStatus, .notConfigured)
        XCTAssertEqual(snapshot.keySource, .none)
        XCTAssertNil(snapshot.maskedKey)
    }

    /// 被锁住的密钥进入快照后出现在待授权列表（环境变量提供密钥时除外）
    func testProfileSnapshotListsLockedKeysAsPendingAuthorization() throws {
        try XCTSkipUnless(
            (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty,
            "环境变量提供全局密钥时无需授权"
        )
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        let account = AppConfig.keychainAccount(for: profile.id)
        secrets.storage[account] = "sk-locked"
        secrets.lockedAccounts = [account]

        let snapshot = config.profileSnapshot()

        XCTAssertEqual(snapshot.authorizationPending.map(\.profile), [profile])
        XCTAssertEqual(snapshot.rows.first?.status, .missingKey)
        XCTAssertNil(snapshot.rows.first?.keyMask, "锁定态不得回显掩码")
    }
}
