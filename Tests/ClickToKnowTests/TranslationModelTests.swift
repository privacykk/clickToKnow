import XCTest

@testable import ClickToKnow

/// 「翻译使用独立模型」配置项与快照装配（`AppConfig.usesSeparateTranslationModel` /
/// `translationProfileID` / `ProviderFactory.snapshot(for:from:)`）。
///
/// 每个用例用独立 UserDefaults suite + 内存密钥存储隔离，不碰真实配置与真实钥匙串。
/// 核心不变量：**只有「本次模板真的是翻译」+ 开关打开 + 选中项仍存在**三个条件同时成立，
/// 翻译请求才改走翻译配置；其余情况一律回落生效配置。
final class TranslationModelTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var defaults: UserDefaults { suite.defaults }
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-translation")
        secrets = TestHelpers.InMemorySecretStore()
        config = TestHelpers.makeConfig(defaults: defaults, secrets: secrets)
    }

    override func tearDown() {
        suite.cleanUp()
        super.tearDown()
    }

    // MARK: - 工厂

    /// 环境变量提供全局密钥时，「缺密钥」路径无法构造，相关用例据此跳过
    private func skipWhenEnvironmentKeyExists() throws {
        try XCTSkipUnless(
            (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty,
            "环境变量提供全局密钥时所有配置都算可用，缺密钥路径不可测"
        )
    }

    /// 建一套双配置：释义 = DeepSeek（有密钥），翻译 = 月之暗面（默认无密钥）
    @discardableResult
    private func makeTwoProfiles() -> (main: APIProfile, translator: APIProfile) {
        let main = TestHelpers.makeProfile(model: "deepseek-chat")
        let translator = TestHelpers.makeProfile(
            apiProtocol: .openAICompatible,
            baseURL: "https://api.moonshot.cn/v1",
            model: "moonshot-v1-8k"
        )
        config.upsertProfile(main)
        config.upsertProfile(translator)
        config.activeProfileID = main.id
        XCTAssertTrue(config.setAPIKey("sk-main", for: main))
        return (main, translator)
    }

    /// 打开开关并选中翻译配置（测试主体只关心结果，不重复写三行）
    private func enableTranslationModel(_ translator: APIProfile) {
        config.usesSeparateTranslationModel = true
        config.translationProfileID = translator.id
    }

    // MARK: - 默认与回落

    /// 默认不拆分：开关关闭、没有翻译配置，翻译实际使用的就是生效配置
    func testDefaultsFollowActiveProfile() {
        let profile = config.upsertProfile(TestHelpers.makeProfile())
        config.activeProfileID = profile.id

        XCTAssertFalse(config.usesSeparateTranslationModel)
        XCTAssertNil(config.translationProfileID)
        XCTAssertNil(config.translationProfile)
        XCTAssertEqual(config.effectiveTranslationProfile, profile)
    }

    /// 打开开关并选中另一套配置后翻译走它；关掉开关立即回落到生效配置
    func testSwitchTogglesTranslationProfile() {
        let (main, translator) = makeTwoProfiles()
        enableTranslationModel(translator)

        XCTAssertEqual(config.translationProfile, translator)
        XCTAssertEqual(config.effectiveTranslationProfile, translator)

        config.usesSeparateTranslationModel = false
        XCTAssertNil(config.translationProfile, "开关关闭时不应再暴露独立翻译配置")
        XCTAssertEqual(config.effectiveTranslationProfile, main)
    }

    /// 选中 id 指向不存在的配置时视为未选择（避免悬空 id 改变行为）
    func testDanglingTranslationProfileIDFallsBackToActive() {
        let (main, _) = makeTwoProfiles()
        config.usesSeparateTranslationModel = true
        config.translationProfileID = UUID() // 已删除 / 损坏的 id

        XCTAssertNil(config.translationProfile)
        XCTAssertEqual(config.effectiveTranslationProfile, main)
    }

    /// 删除正被选作翻译模型的配置：选择必须一并清空
    func testDeletingTranslationProfileClearsSelection() {
        let (_, translator) = makeTwoProfiles()
        enableTranslationModel(translator)

        XCTAssertTrue(config.deleteProfile(id: translator.id))

        XCTAssertNil(config.translationProfileID, "被删配置的选中项不得悬空")
        XCTAssertNil(config.translationProfile)
        XCTAssertEqual(config.effectiveTranslationProfile, config.activeProfile)
    }

    // MARK: - 广播

    /// 两个 setter 都发 llmConfigChangedNotification（决定缓存失效），但只在值变化时发
    func testSettersPostConfigChangedNotificationOnlyOnChange() {
        let (_, translator) = makeTwoProfiles()

        var count = 0
        let token = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in
            count += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        config.usesSeparateTranslationModel = true
        XCTAssertEqual(count, 1, "打开开关应广播一次")

        config.usesSeparateTranslationModel = true
        XCTAssertEqual(count, 1, "重复写同值不应再广播")

        config.translationProfileID = translator.id
        XCTAssertEqual(count, 2, "写入翻译配置应广播一次")

        config.translationProfileID = translator.id
        XCTAssertEqual(count, 2, "重复写同值不应再广播")

        config.translationProfileID = nil
        XCTAssertEqual(count, 3, "清空翻译配置同样改变实际端点，必须广播")
    }

    // MARK: - ProviderFactory 快照

    /// 开关关闭时即使模板是翻译，端点仍取生效配置
    func testSnapshotUsesActiveProfileWhenSwitchOff() {
        let (main, translator) = makeTwoProfiles()
        config.translationProfileID = translator.id // 残留选择但不打开开关
        config.explanationStyle = .translation

        let snapshot = ProviderFactory.snapshot(for: .translation, from: config)

        XCTAssertEqual(snapshot.profileID, main.id, "开关关闭不得改换端点")
        XCTAssertEqual(snapshot.baseURL, main.baseURL)
        XCTAssertEqual(snapshot.model, main.model)
        XCTAssertEqual(snapshot.explanationStyle, .translation)
    }

    /// 开关打开 + 选中另一套配置：翻译用翻译配置，释义/通用模板仍用生效配置
    func testSnapshotUsesTranslationProfileForTranslationStyleOnly() {
        let (main, translator) = makeTwoProfiles()
        XCTAssertTrue(config.setAPIKey("sk-translator", for: translator))
        enableTranslationModel(translator)
        config.explanationStyle = .technical

        let translation = ProviderFactory.snapshot(for: .translation, from: config)
        XCTAssertEqual(translation.profileID, translator.id)
        XCTAssertEqual(translation.baseURL, translator.baseURL)
        XCTAssertEqual(translation.model, translator.model)
        XCTAssertEqual(translation.apiProtocol, translator.apiProtocol)
        XCTAssertEqual(translation.explanationStyle, .translation)
        XCTAssertEqual(translation.apiKey, "sk-translator", "密钥也必须取翻译配置自己的")

        for style in [ExplanationStyle.technical, .general] {
            let snapshot = ProviderFactory.snapshot(for: style, from: config)
            XCTAssertEqual(snapshot.profileID, main.id, "\(style) 模板不应改用翻译配置")
            XCTAssertEqual(snapshot.baseURL, main.baseURL)
            XCTAssertEqual(snapshot.model, main.model)
            XCTAssertEqual(snapshot.apiKey, "sk-main")
        }

        // style 传 nil 时沿用配置里的模板（.technical）→ 走生效配置
        let defaulted = ProviderFactory.snapshot(from: config)
        XCTAssertEqual(defaulted.profileID, main.id)
        XCTAssertEqual(defaulted.explanationStyle, .technical)
    }

    /// style 参数覆盖 config.explanationStyle：配置是技术模板也要按翻译装配
    func testSnapshotStyleParameterOverridesConfiguredStyle() {
        let (_, translator) = makeTwoProfiles()
        XCTAssertTrue(config.setAPIKey("sk-translator", for: translator))
        enableTranslationModel(translator)
        config.explanationStyle = .technical

        let snapshot = ProviderFactory.snapshot(for: .translation, from: config)

        XCTAssertEqual(snapshot.explanationStyle, .translation, "本次查询的模板以参数为准")
        XCTAssertEqual(snapshot.profileID, translator.id, "模板与模型必须由同一次判定决定")
    }

    /// 翻译配置缺密钥（非免密钥预设）→ 整体回落系统词典
    func testSnapshotFallsBackToDictionaryWhenTranslationKeyMissing() throws {
        try skipWhenEnvironmentKeyExists()
        let (_, translator) = makeTwoProfiles() // translator 未设密钥
        enableTranslationModel(translator)

        let translation = ProviderFactory.snapshot(for: .translation, from: config)
        XCTAssertFalse(translation.usesLLM, "翻译配置缺密钥时不应假装可用")
        XCTAssertEqual(translation.source, .systemDictionary)

        // 释义仍走有密钥的生效配置，不受翻译配置缺密钥影响
        XCTAssertTrue(ProviderFactory.snapshot(for: .technical, from: config).usesLLM)
    }

    /// 翻译配置是免费 B 站预设（无密钥）也算可用，协议随配置切换
    func testSnapshotKeepsLLMForFreeBilibiliTranslationPreset() throws {
        try skipWhenEnvironmentKeyExists()
        let (_, _) = makeTwoProfiles()
        let preset = ProviderPresets.bilibiliTranslate
        let bilibili = APIProfile(
            apiProtocol: preset.apiProtocol,
            baseURL: preset.baseURL,
            model: preset.suggestedModels[0]
        )
        config.upsertProfile(bilibili)
        enableTranslationModel(bilibili)

        let snapshot = ProviderFactory.snapshot(for: .translation, from: config)

        XCTAssertTrue(snapshot.usesLLM, "免费端点无密钥也应走 LLM 而非词典")
        XCTAssertEqual(snapshot.apiProtocol, .bilibiliTranslate)
        XCTAssertEqual(snapshot.baseURL, "https://index-translate.bilibili.com/v1")
        XCTAssertEqual(snapshot.apiKey, "")
        XCTAssertEqual(config.llmStatus(for: bilibili), .ready)
    }

    /// 免密钥按**协议**判定：把端点改成镜像 / 别名地址后仍可用（不依赖 baseURL 反查预设），
    /// 否则用户改一下 URL 就会被误判为「缺少密钥」而让翻译退回守门提示。
    func testTranslationOnlyProtocolStaysReadyWithoutKeyOnCustomEndpoint() {
        let profile = APIProfile(
            apiProtocol: .bilibiliTranslate,
            baseURL: "https://translate-mirror.example.com/v1",
            model: "Index-Translate-35B-A3B"
        )

        XCTAssertEqual(
            AppConfig.llmStatus(
                baseURL: profile.baseURL, apiKey: "", model: profile.model,
                apiProtocol: profile.apiProtocol
            ),
            .ready,
            "翻译专用协议本身免密钥，与端点是否为内置预设无关"
        )
        // 不传协议时维持旧口径（只按预设反查），确认新增参数才是判定来源
        XCTAssertEqual(
            AppConfig.llmStatus(baseURL: profile.baseURL, apiKey: "", model: profile.model),
            .missingKey
        )

        config.upsertProfile(profile)
        config.activeProfileID = profile.id
        XCTAssertEqual(config.llmStatus(for: profile), .ready)
        XCTAssertTrue(
            ProviderFactory.snapshot(for: .translation, from: config).usesLLM,
            "自定义端点的翻译专用配置也应走 LLM 而不是词典兜底"
        )
    }

    /// 免费 B 站预设的空密钥配置在 AppConfig.llmStatus 口径下仍为 ready
    func testFreeBilibiliPresetIsReadyWithoutKey() {
        let preset = ProviderPresets.bilibiliTranslate
        let bilibili = APIProfile(
            apiProtocol: preset.apiProtocol,
            baseURL: preset.baseURL,
            model: preset.suggestedModels[0]
        )
        config.upsertProfile(bilibili)
        config.activeProfileID = bilibili.id

        XCTAssertEqual(config.llmStatus(for: bilibili), .ready)
        XCTAssertEqual(config.llmStatus, .ready)
        XCTAssertEqual(config.translationLLMStatus, .ready)
    }

    /// 「仅本地词典」优先于一切模型配置：连密钥都不取出
    func testSnapshotUsesDictionaryWhenLocalDictionaryOnly() {
        let (_, translator) = makeTwoProfiles()
        XCTAssertTrue(config.setAPIKey("sk-translator", for: translator))
        enableTranslationModel(translator)
        config.localDictionaryOnly = true

        let snapshot = ProviderFactory.snapshot(for: .translation, from: config)

        XCTAssertFalse(snapshot.usesLLM)
        XCTAssertEqual(snapshot.apiKey, "", "仅本地词典时不应把密钥带进快照")
        XCTAssertEqual(snapshot.source, .systemDictionary)
    }

    /// 翻译模型状态按「实际翻译配置」判定（与生效配置口径一致）
    func testTranslationLLMStatusFollowsEffectiveProfile() {
        let (_, translator) = makeTwoProfiles()
        XCTAssertTrue(config.setAPIKey("sk-translator", for: translator))
        enableTranslationModel(translator)

        XCTAssertEqual(config.translationLLMStatus, .ready)
        XCTAssertEqual(config.translationLLMStatus, config.translationLLMStatus(for: translator))
    }

    // MARK: - 缓存键与指纹

    /// 翻译与释义走不同配置时，缓存键与历史指纹必须分键（否则结果互相串味）
    func testTranslationSnapshotProducesDistinctCacheKeyAndFingerprint() {
        let (_, translator) = makeTwoProfiles()
        XCTAssertTrue(config.setAPIKey("sk-translator", for: translator))
        enableTranslationModel(translator)
        config.explanationStyle = .technical

        let explanation = ProviderFactory.snapshot(for: .technical, from: config)
        let translation = ProviderFactory.snapshot(for: .translation, from: config)

        let explanationKey = InterpretationCache.key(
            term: "helm", context: nil, source: explanation.source,
            baseURL: explanation.baseURL, model: explanation.model,
            apiProtocol: explanation.apiProtocol, profileID: explanation.profileID,
            explanationStyle: explanation.explanationStyle,
            outputLanguage: explanation.outputLanguage,
            customPrompt: explanation.customPrompt
        )
        let translationKey = InterpretationCache.key(
            term: "helm", context: nil, source: translation.source,
            baseURL: translation.baseURL, model: translation.model,
            apiProtocol: translation.apiProtocol, profileID: translation.profileID,
            explanationStyle: translation.explanationStyle,
            outputLanguage: translation.outputLanguage,
            customPrompt: translation.customPrompt
        )

        XCTAssertNotEqual(TranslationModelTests.keyText(explanationKey), TranslationModelTests.keyText(translationKey))
        XCTAssertNotEqual(
            QueryFingerprint.make(from: explanationKey),
            QueryFingerprint.make(from: translationKey),
            "历史指纹由缓存键派生，必须同样分键"
        )
        XCTAssertNotEqual(
            explanationKey.promptFingerprint, translationKey.promptFingerprint,
            "配置指纹至少要在 profileID / 协议 / 模板之一上不同"
        )
    }

    /// 缓存键里可比较的完整文本（`Key` 本身 Hashable，但直接比相等会把差异来源说清楚）
    private static func keyText(_ key: InterpretationCache.Key) -> String { key.description }
}