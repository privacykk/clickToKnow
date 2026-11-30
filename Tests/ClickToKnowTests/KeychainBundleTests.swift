import XCTest
import Security

@testable import ClickToKnow

/// 钥匙串聚合存储与一键授权的回归测试。
///
/// 聚合条目把全部配置的密钥合并进一条钥匙串条目，系统授权一次即对全部配置生效；
/// 真实钥匙串不可在单测触碰，这里覆盖纯函数编解码与 AppConfig 层的一键授权语义
/// （密钥存储注入 InMemorySecretStore）。
final class KeychainBundleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var secrets: TestHelpers.InMemorySecretStore!

    override func setUp() {
        super.setUp()
        suiteName = "ctk-bundle-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        secrets = TestHelpers.InMemorySecretStore()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeConfig() -> AppConfig {
        AppConfig(defaults: defaults, secrets: secrets)
    }

    private func makeProfile(
        baseURL: String = "https://api.deepseek.com",
        model: String = "deepseek-chat"
    ) -> APIProfile {
        APIProfile(apiProtocol: .openAICompatible, baseURL: baseURL, model: model)
    }

    // MARK: - 聚合包编解码（纯函数）

    func test_bundleCodecRoundTrip() throws {
        let entries = [
            "profile-11111111-1111-1111-1111-111111111111": "sk-aaaa-1111",
            "profile-22222222-2222-2222-2222-222222222222": "sk-bbbb-2222",
            "apiKey": "sk-遗留-key",
        ]
        let data = try XCTUnwrap(SecretBundleCodec.encode(entries))
        XCTAssertEqual(SecretBundleCodec.decode(data), entries)
    }

    func test_bundleCodecRejectsCorruptData() {
        XCTAssertNil(SecretBundleCodec.decode(Data("not json".utf8)))
        XCTAssertNil(SecretBundleCodec.decode(Data("{\"a\": 1}".utf8)))
        XCTAssertNil(SecretBundleCodec.decode(Data()))
    }

    func test_bundleCodecFiltersEmptyValues() throws {
        let data = try XCTUnwrap(SecretBundleCodec.encode(["a": "sk-a", "b": ""]))
        XCTAssertEqual(SecretBundleCodec.decode(data), ["a": "sk-a"])
    }

    func test_bundleMergePrefersExistingEntries() {
        let legacy = ["a": "old-a", "b": "old-b"]
        let current = ["a": "new-a"]
        XCTAssertEqual(
            SecretBundleCodec.merging(legacy, into: current),
            ["a": "new-a", "b": "old-b"],
            "聚合条目里已有的值更新，旧条目只补缺"
        )
    }

    // MARK: - 迁移筛选（授权两次事故回归）

    /// 只有聚合条目自身时筛不出任何旧 account：迁移不得重读聚合条目数据，
    /// 否则用户点「允许」（一次性授权）后同一条目会再弹一次授权窗
    func test_legacyAccountsExcludesBundleItself() {
        let items: [[String: Any]] = [
            [kSecAttrAccount as String: KeychainSecretStore.bundleAccount],
        ]
        XCTAssertEqual(
            SecretBundleCodec.legacyAccounts(inAttributes: items, excluding: KeychainSecretStore.bundleAccount),
            []
        )
    }

    /// 旧独立条目正常筛出，聚合条目与缺 account 的脏数据被排除
    func test_legacyAccountsKeepsOnlyLegacyEntries() {
        let items: [[String: Any]] = [
            [kSecAttrAccount as String: KeychainSecretStore.bundleAccount],
            [kSecAttrAccount as String: "profile-11111111-1111-1111-1111-111111111111"],
            [kSecAttrAccount as String: "apiKey"],
            [kSecAttrService as String: "ClickToKnow"],
            [kSecAttrAccount as String: 42],
        ]
        XCTAssertEqual(
            SecretBundleCodec.legacyAccounts(inAttributes: items, excluding: KeychainSecretStore.bundleAccount),
            ["profile-11111111-1111-1111-1111-111111111111", "apiKey"]
        )
    }

    // MARK: - 一键授权（AppConfig 层）

    /// 多个配置都被锁住时，一键授权后全部恢复可用，且广播配置变更
    func test_authorizeAllUnlocksEveryProfileAndBroadcasts() {
        let config = makeConfig()
        let profileA = config.upsertProfile(makeProfile())
        let profileB = config.upsertProfile(makeProfile(baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-8k"))
        let accountA = AppConfig.keychainAccount(for: profileA.id)
        let accountB = AppConfig.keychainAccount(for: profileB.id)
        secrets.storage[accountA] = "sk-aaaa-secret-a"
        secrets.storage[accountB] = "sk-bbbb-secret-b"
        secrets.lockedAccounts = [accountA, accountB]

        XCTAssertEqual(config.storedKeySource(for: profileA), .keychainNeedsAuthorization)
        XCTAssertEqual(config.storedKeySource(for: profileB), .keychainNeedsAuthorization)

        let changed = expectation(description: "配置变更广播")
        // 每个配置的授权各广播一次，这里只断言「至少广播一次」
        changed.assertForOverFulfill = false
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in changed.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertTrue(config.authorizeAllAPIKeys())
        XCTAssertEqual(config.storedKeySource(for: profileA), .keychain)
        XCTAssertEqual(config.storedKeySource(for: profileB), .keychain)
        XCTAssertEqual(config.effectiveAPIKey(for: profileA), "sk-aaaa-secret-a")
        XCTAssertEqual(config.effectiveAPIKey(for: profileB), "sk-bbbb-secret-b")
        wait(for: [changed], timeout: 1)
    }

    /// 用户拒绝授权时如实返回失败，状态保持「需要授权」，不得静默吞掉
    func test_authorizeAllReportsFailureWhenDenied() {
        let config = makeConfig()
        let profile = config.upsertProfile(makeProfile())
        let account = AppConfig.keychainAccount(for: profile.id)
        secrets.storage[account] = "sk-locked"
        secrets.lockedAccounts = [account]
        secrets.grantInteraction = false

        XCTAssertFalse(config.authorizeAllAPIKeys())
        XCTAssertEqual(config.storedKeySource(for: profile), .keychainNeedsAuthorization)
    }

    /// 从未存过密钥的配置不算授权失败（它们本就没有条目可授权）
    func test_authorizeAllSucceedsWhenNoKeysStored() {
        let config = makeConfig()
        let profile = config.upsertProfile(makeProfile())
        XCTAssertTrue(config.authorizeAllAPIKeys())
        XCTAssertEqual(config.storedKeySource(for: profile), .none)
    }

    /// 一键授权不得改动密钥归属：B 的密钥仍只属于 B
    func test_authorizeAllKeepsKeyIsolation() {
        let config = makeConfig()
        let profileA = config.upsertProfile(makeProfile())
        let profileB = config.upsertProfile(makeProfile(baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-8k"))
        secrets.storage[AppConfig.keychainAccount(for: profileA.id)] = "sk-aaaa-secret-a"
        // B 没有密钥：授权后也不得借用 A 的
        XCTAssertTrue(config.authorizeAllAPIKeys())
        XCTAssertEqual(config.effectiveAPIKey(for: profileA), "sk-aaaa-secret-a")
        XCTAssertEqual(config.effectiveAPIKey(for: profileB), "")
    }
}