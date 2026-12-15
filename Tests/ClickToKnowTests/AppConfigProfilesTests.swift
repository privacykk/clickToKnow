import Foundation
import XCTest

@testable import ClickToKnow

/// 多配置存储：增删改、生效项回退、单配置时代迁移。
/// 每个用例用独立 UserDefaults suite 隔离，不碰真实配置。
final class AppConfigProfilesTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var defaults: UserDefaults { suite.defaults }
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!
    /// 本用例注册的广播观察者：tearDown 必须移除，否则跨用例残留会把下一次计数带偏
    private var observers: [NSObjectProtocol] = []

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-test")
        secrets = TestHelpers.InMemorySecretStore()
        config = TestHelpers.makeConfig(defaults: defaults, secrets: secrets)
        observers = []
    }

    override func tearDown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        suite.cleanUp()
        super.tearDown()
    }

    /// 广播计数盒子：观察者闭包是 @Sendable，不能直接改捕获的可变局部变量
    private final class BroadcastCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// 统计 `action` 执行期间 `llmConfigChangedNotification` 的广播次数。
    /// queue 传 nil = 在 post 所在线程同步回调，计数不依赖调度时机。
    private func countLLMConfigChanges(while action: () -> Void) -> Int {
        let counter = BroadcastCounter()
        let token = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in counter.increment() }
        observers.append(token)
        action()
        return counter.count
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

    // MARK: - 配置变更广播次数（一次操作只广播一条）

    /// 删除密钥失败且什么都没改成时不得广播：一条广播会让 AppStatusModel 全量刷新、
    /// AppDelegate 清缓存并关掉正在展示的弹窗，而此时用户什么都没改
    func testClearingKeyDoesNotBroadcastWhenNothingChanged() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-first", for: profile))

        secrets.isAvailable = false // 钥匙串不可用：删除必然失败且不动任何状态
        let count = countLLMConfigChanges { XCTAssertFalse(config.clearAPIKey(for: profile)) }

        XCTAssertEqual(count, 0, "删除失败且状态未变时不得广播")
    }

    /// 删除密钥成功仍要广播一条（收敛不能把正向路径误伤成不广播）
    func testClearingKeyBroadcastsOnceOnSuccess() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-first", for: profile))

        let count = countLLMConfigChanges { XCTAssertTrue(config.clearAPIKey(for: profile)) }

        XCTAssertEqual(count, 1, "成功删除只广播一条")
        XCTAssertNil(secrets.storage[AppConfig.keychainAccount(for: profile.id)])
    }

    /// 一次删除无论动了多少项（密钥 / 列表 / 生效项 / 翻译选中项）都只广播一条；
    /// 原先这四个写入口各发一条，单次删除会连发 4 条
    func testDeletingProfileBroadcastsOnce() {
        let first = config.upsertProfile(TestHelpers.makeProfile(model: "m1"))
        let second = config.upsertProfile(TestHelpers.makeProfile(model: "m2"))
        config.activeProfileID = first.id
        config.usesSeparateTranslationModel = true
        config.translationProfileID = first.id
        XCTAssertTrue(config.setAPIKey("sk-first", for: first))

        let count = countLLMConfigChanges { XCTAssertTrue(config.deleteProfile(id: first.id)) }

        XCTAssertEqual(count, 1, "一次删除只广播一条")
        XCTAssertEqual(config.apiProfiles, [second])
        XCTAssertEqual(config.activeProfileID, second.id)
        XCTAssertNil(config.translationProfileID, "被删配置不得留下悬空的翻译选中项")
        XCTAssertNil(secrets.storage[AppConfig.keychainAccount(for: first.id)])
    }

    /// 换端点保存（清旧密钥 + 换 id + 迁移生效项与翻译选中项）只在末尾广播一条
    func testSavingEditedProfileWithNewHostBroadcastsOnce() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        config.activeProfileID = profile.id
        config.usesSeparateTranslationModel = true
        config.translationProfileID = profile.id
        XCTAssertTrue(config.setAPIKey("sk-old", for: profile))

        let edited = APIProfile(
            id: profile.id, apiProtocol: profile.apiProtocol,
            baseURL: "https://api.another.com", model: "other-model"
        )
        var saved: APIProfile?
        let count = countLLMConfigChanges {
            if case .saved(let replacement) = config.saveEditedProfile(edited, key: "sk-new") {
                saved = replacement
            }
        }

        XCTAssertEqual(count, 1, "一次保存只广播一条")
        XCTAssertNotEqual(saved?.id, profile.id, "换端点会生成新 id")
        XCTAssertEqual(config.activeProfileID, saved?.id)
        XCTAssertEqual(config.translationProfileID, saved?.id, "翻译选中项必须跟着换到新 id")
    }

    /// 同端点保存（只改模型名 + 写密钥）同样只广播一条
    func testSavingEditedProfileWithSameHostBroadcastsOnce() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        var edited = profile
        edited.model = "deepseek-reasoner"

        let count = countLLMConfigChanges {
            XCTAssertEqual(config.saveEditedProfile(edited, key: "sk-new"), .saved(edited))
        }

        XCTAssertEqual(count, 1, "一次保存只广播一条")
    }

    /// 密钥写不进去时什么都没改成，不得广播
    func testSavingEditedProfileDoesNotBroadcastWhenKeyNotSaved() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        secrets.failSaves = true

        var result: AppConfig.ProfileSaveResult?
        let count = countLLMConfigChanges {
            result = config.saveEditedProfile(profile, key: "sk-new")
        }

        XCTAssertEqual(result, .keyNotSaved)
        XCTAssertEqual(count, 0, "什么都没写成时不得广播")
    }

    /// 一键授权：N 个待授权配置收敛成整批末尾的一条广播（原先逐个调用会连发 N 条）
    func testAuthorizingAllKeysBroadcastsOnce() {
        let first = config.upsertProfile(TestHelpers.makeProfile(model: "m1"))
        let second = config.upsertProfile(TestHelpers.makeProfile(model: "m2"))
        let firstAccount = AppConfig.keychainAccount(for: first.id)
        let secondAccount = AppConfig.keychainAccount(for: second.id)
        secrets.storage[firstAccount] = "sk-first"
        secrets.storage[secondAccount] = "sk-second"
        secrets.lockedAccounts = [firstAccount, secondAccount]

        var authorized = false
        let count = countLLMConfigChanges { authorized = config.authorizeAllAPIKeys() }

        XCTAssertTrue(authorized, "两个配置都应脱离待授权态")
        XCTAssertEqual(count, 1, "整批授权只广播一条")
    }

    /// 密钥本来就可读时再点授权不改变任何状态，不得广播
    func testAuthorizingReadableKeyDoesNotBroadcast() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        secrets.storage[AppConfig.keychainAccount(for: profile.id)] = "sk-first"

        var authorized = false
        let count = countLLMConfigChanges { authorized = config.authorizeAPIKey(for: profile) }

        XCTAssertTrue(authorized)
        XCTAssertEqual(count, 0, "状态未变时不得广播")
    }
}
