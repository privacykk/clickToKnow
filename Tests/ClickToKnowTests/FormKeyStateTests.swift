import XCTest

@testable import ClickToKnow

/// 编辑弹窗表单密钥解析（`resolveFormKey`）的语义回归：
/// 输入优先、编辑时沿用自身密钥、换 host 后阻断、新增配置不借用任何已存密钥。
final class FormKeyStateTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var defaults: UserDefaults { suite.defaults }
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-formkey-test")
        secrets = TestHelpers.InMemorySecretStore()
        config = TestHelpers.makeConfig(defaults: defaults, secrets: secrets)
    }

    override func tearDown() {
        suite.cleanUp()
        super.tearDown()
    }

    /// 环境变量提供全局密钥时走 .environment 分支，下列用例的「沿用 / 阻断」语义不成立
    private func skipIfEnvironmentKeyProvided() throws {
        try XCTSkipUnless(
            (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty,
            "环境变量提供全局密钥时，表单密钥一律取环境变量"
        )
    }

    /// 编辑已有配置、输入留空：沿用该配置自己的已存密钥
    func test_emptyInputReusesStoredKeyOfExistingProfile() throws {
        try skipIfEnvironmentKeyProvided()
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-stored-key", for: profile))

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: profile, baseURL: profile.baseURL, input: "", config: config
        )
        XCTAssertEqual(state, .stored("sk-stored-key"))
        XCTAssertEqual(state.requestKey, "sk-stored-key")
    }

    /// 输入非空时以清洗后的输入为准（粘贴夹带的空白 / 换行全部剥掉），不读已存密钥
    func test_inputWinsOverStoredKeyAndIsSanitized() throws {
        try skipIfEnvironmentKeyProvided()
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-stored-key", for: profile))

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: profile, baseURL: profile.baseURL, input: " sk-new\nkey ", config: config
        )
        XCTAssertEqual(state, .input("sk-newkey"))
        XCTAssertEqual(state.requestKey, "sk-newkey")
    }

    /// Base URL 换了 host：已存密钥不自动跟到新地址，测试 / 拉取不带任何密钥
    func test_hostChangeBlocksStoredKey() throws {
        try skipIfEnvironmentKeyProvided()
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-stored-key", for: profile))

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: profile, baseURL: "https://different.example/v1", input: "", config: config
        )
        XCTAssertEqual(state, .blockedByHostChange)
        XCTAssertEqual(state.requestKey, "")
    }

    /// 换 host 但该配置本就没有密钥：只是普通的「没有密钥」，不算阻断、不给误导提示
    func test_hostChangeWithoutStoredKeyIsNone() throws {
        try skipIfEnvironmentKeyProvided()
        let profile = config.upsertProfile(TestHelpers.makeProfile())

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: profile, baseURL: "https://different.example/v1", input: "", config: config
        )
        XCTAssertEqual(state, .none)
        XCTAssertEqual(state.requestKey, "")
    }

    /// 新增配置（existing 为 nil）不得借用任何已存密钥，哪怕它与某个配置同 host 且后者有密钥
    func test_newProfileNeverBorrowsStoredKey() throws {
        try skipIfEnvironmentKeyProvided()
        let other = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-other-key", for: other))
        config.activeProfileID = other.id

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: nil, baseURL: other.baseURL, input: "", config: config
        )
        XCTAssertEqual(state, .none)
        XCTAssertEqual(state.requestKey, "")
    }

    /// 同 host 不同路径仍是同一端点：密钥可沿用（与 saveEditedProfile 的主机判定一致）
    func test_sameHostDifferentPathKeepsStoredKey() throws {
        try skipIfEnvironmentKeyProvided()
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        XCTAssertTrue(config.setAPIKey("sk-stored-key", for: profile))

        let state = LLMProfileEditorSheet.resolveFormKey(
            existing: profile, baseURL: "https://api.deepseek.com/v1", input: "", config: config
        )
        XCTAssertEqual(state, .stored("sk-stored-key"))
    }
}
