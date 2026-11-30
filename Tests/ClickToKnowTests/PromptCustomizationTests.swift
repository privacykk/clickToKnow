import XCTest

@testable import ClickToKnow

/// 输出语言与自定义提示词的合成规则：
/// auto 不改变模板；显式语言对翻译模板替换目标语言、对其余模板追加正文语言约束；
/// 自定义提示词是附加要求（去首尾空白），不替换模板。
final class PromptCompositionTests: XCTestCase {
    /// auto + 空白自定义 = 模板原文（旧版本行为回归）
    func test_autoLanguageAndBlankCustom_keepTemplateUnchanged() {
        for style in ExplanationStyle.allCases {
            XCTAssertEqual(style.systemPrompt(), style.prompt)
            XCTAssertEqual(style.systemPrompt(outputLanguage: .auto, customPrompt: " \n\t "), style.prompt)
        }
    }

    /// 非翻译模板：语言约束追加在模板之后，模板原文完整保留
    func test_explicitLanguage_appendsInstructionAfterTemplate() {
        for style in [ExplanationStyle.technical, .general] {
            let prompt = style.systemPrompt(outputLanguage: .english)
            XCTAssertTrue(prompt.hasPrefix(style.prompt), "模板原文应保留：\(style)")
            XCTAssertTrue(prompt.contains("释义正文一律使用English输出"), "实际：\(prompt)")
        }
        XCTAssertNil(OutputLanguage.auto.instruction)
    }

    /// 翻译模板：显式语言直接替换双向互译规则，只保留单一目标语言
    func test_translation_explicitLanguageReplacesDualRule() {
        let prompt = ExplanationStyle.translation.systemPrompt(outputLanguage: .japanese)
        XCTAssertTrue(prompt.contains("翻译为日本語"), "实际：\(prompt)")
        XCTAssertFalse(prompt.contains("非中文翻译为简体中文"), "双向互译规则应被替换")
        XCTAssertTrue(prompt.contains("只输出翻译结果"))
        // auto 仍走原双向规则
        XCTAssertEqual(ExplanationStyle.translation.systemPrompt(), ExplanationStyle.translation.prompt)
    }

    /// 自定义提示词：去首尾空白后附加在末尾
    func test_customPrompt_appendedTrimmed() {
        let prompt = ExplanationStyle.general.systemPrompt(customPrompt: "  面向初学者解释 \n")
        XCTAssertTrue(prompt.contains("用户的额外要求"))
        XCTAssertTrue(prompt.hasSuffix("面向初学者解释"), "实际：\(prompt)")
    }

    /// 语言约束与自定义要求可叠加，且语言约束在前
    func test_languageAndCustom_combineInOrder() {
        let prompt = ExplanationStyle.technical.systemPrompt(outputLanguage: .simplifiedChinese, customPrompt: "多给一个例句")
        let languageRange = try? XCTUnwrap(prompt.range(of: "释义正文一律使用简体中文输出"))
        let customRange = try? XCTUnwrap(prompt.range(of: "多给一个例句"))
        XCTAssertNotNil(languageRange)
        XCTAssertNotNil(customRange)
        if let languageRange, let customRange {
            XCTAssertTrue(languageRange.lowerBound < customRange.lowerBound)
        }
    }

    /// 端点配置统一出口：systemPrompt 与直接合成一致，customPrompt 装配时即清洗
    func test_endpointConfig_composesSystemPrompt() {
        let config = LLMEndpointConfig(
            baseURL: "https://x", apiKey: "k", model: "m",
            explanationStyle: .general, outputLanguage: .english, customPrompt: " 多给例句 "
        )
        XCTAssertEqual(config.customPrompt, "多给例句")
        XCTAssertEqual(
            config.systemPrompt,
            ExplanationStyle.general.systemPrompt(outputLanguage: .english, customPrompt: "多给例句")
        )
        // 默认参数 = 旧行为（技术模板原文）
        let legacy = LLMEndpointConfig(baseURL: "https://x", apiKey: "k", model: "m")
        XCTAssertEqual(legacy.systemPrompt, ExplanationStyle.technical.prompt)
    }
}

/// 技术模板 v3 结构契约：字段精简（合并含义/一句话解释）、条件拼音、逐字段限长。
/// 文案即产品行为，改动模板时这些断言与 promptVersion 需同步更新。
final class TechnicalTemplateV3Tests: XCTestCase {
    /// 不再单列「一句话解释」字段；含义单字段承担全部解释并限长
    func testMergedMeaningField() {
        let prompt = ExplanationStyle.technical.prompt
        XCTAssertFalse(prompt.contains("- **一句话解释**"))
        XCTAssertTrue(prompt.contains("- **含义**"))
        XCTAssertTrue(prompt.contains("60 字"))
    }

    /// 中文拼音改为条件输出（多音字/生僻字），英文仍给 IPA；领域限长
    func testConditionalPinyinAndFieldCaps() {
        let prompt = ExplanationStyle.technical.prompt
        XCTAssertTrue(prompt.contains("多音字或生僻字"))
        XCTAssertTrue(prompt.contains("IPA"))
        XCTAssertTrue(prompt.contains("15 字"))
    }

    /// 模板语义变化已升版本：缓存与历史指纹同步 v3，旧版本记录只供浏览
    func testPromptAndFingerprintVersionBumped() {
        XCTAssertEqual(InterpretationCache.promptVersion, "3")
        XCTAssertEqual(QueryFingerprint.version, "3")
    }
}

/// AppConfig 的输出语言 / 自定义提示词：默认值、持久化、变更广播、清洗与截断、快照透传。
/// 每个用例使用独立 suite，避免污染真实配置。
final class AppConfigPromptPreferenceTests: XCTestCase {
    private let suiteName = "ClickToKnowTests-\(UUID().uuidString)"
    private var defaults: UserDefaults!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        config = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        let plistPath = NSHomeDirectory() + "/Library/Preferences/\(suiteName).plist"
        try? FileManager.default.removeItem(atPath: plistPath)
        defaults = nil
        config = nil
        super.tearDown()
    }

    func test_defaults_followTemplateAndNoCustomPrompt() {
        XCTAssertEqual(config.outputLanguage, .auto)
        XCTAssertEqual(config.customPrompt, "")
    }

    /// 写入即广播（AppDelegate 据此清缓存、状态页据此刷新），重启后保留
    func test_persistenceAndBroadcast() {
        let changed = expectation(description: "配置变更广播")
        changed.expectedFulfillmentCount = 2
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in changed.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.outputLanguage = .english
        config.customPrompt = " 面向初学者 "
        wait(for: [changed], timeout: 1)

        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertEqual(reloaded.outputLanguage, .english)
        XCTAssertEqual(reloaded.customPrompt, "面向初学者")
    }

    /// 同值重复写入不广播（与 explanationStyle 的 guard 行为一致）
    func test_sameValue_doesNotBroadcast() {
        config.outputLanguage = .japanese
        let quiet = expectation(description: "同值不应广播")
        quiet.isInverted = true
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in quiet.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }
        config.outputLanguage = .japanese
        config.customPrompt = ""
        wait(for: [quiet], timeout: 0.2)
    }

    /// 纯空白视为未设置；超长截断到上限（附加要求不应挤掉模板格式约束）
    func test_customPrompt_whitespaceAndLimit() {
        config.customPrompt = " \n\t "
        XCTAssertEqual(config.customPrompt, "")
        config.customPrompt = String(repeating: "字", count: AppConfig.customPromptLimit + 100)
        XCTAssertEqual(config.customPrompt.count, AppConfig.customPromptLimit)
    }

    /// 快照透传：查询开始时的语言与自定义提示词冻结进快照，供缓存键与 Provider 共用
    func test_snapshotCarriesPreferences() {
        config.upsertProfile(APIProfile(apiProtocol: .openAICompatible, baseURL: "https://api.deepseek.com", model: "model"))
        config.setAPIKey("test-only-key")
        config.outputLanguage = .japanese
        config.customPrompt = "多给例句"
        let snapshot = ProviderFactory.snapshot(from: config)
        XCTAssertEqual(snapshot.outputLanguage, .japanese)
        XCTAssertEqual(snapshot.customPrompt, "多给例句")
        // 快照里的自定义提示词同样去首尾空白
        config.customPrompt = " 换一条要求 "
        XCTAssertEqual(ProviderFactory.snapshot(from: config).customPrompt, "换一条要求")
    }
}

/// 缓存键与历史指纹必须覆盖新维度：语言不同、自定义提示词不同都不得串用旧结果；
/// 自定义提示词只以摘要进指纹，原文不落日志与历史库。
final class PromptFingerprintDimensionTests: XCTestCase {
    private func key(
        language: OutputLanguage = .auto, custom: String = ""
    ) -> InterpretationCache.Key {
        InterpretationCache.key(
            term: "helm", context: "k8s", source: .llm,
            baseURL: "https://api.x.com", model: "m",
            apiProtocol: .openAICompatible, profileID: nil,
            explanationStyle: .technical, outputLanguage: language, customPrompt: custom
        )
    }

    func test_languageSeparatesKeys() {
        XCTAssertNotEqual(key(), key(language: .english))
        XCTAssertNotEqual(key(language: .english), key(language: .japanese))
    }

    func test_customPromptSeparatesKeys() {
        XCTAssertNotEqual(key(), key(custom: "多给例句"))
        XCTAssertNotEqual(key(custom: "要求甲"), key(custom: "要求乙"))
    }

    /// 首尾空白不影响语义：与未设置命中同一条缓存
    func test_whitespaceCustom_equalsEmpty() {
        XCTAssertEqual(key(), key(custom: "  \n "))
        XCTAssertEqual(key(custom: "要求"), key(custom: " 要求 \n"))
    }

    /// 指纹与缓存键同维度（历史复用不得把不同语言/要求的结果串用）
    func test_fingerprintMirrorsKeyDimensions() {
        let base = QueryFingerprint.make(from: key())
        XCTAssertTrue(base.hasPrefix("v\(QueryFingerprint.version)-"))
        XCTAssertNotEqual(base, QueryFingerprint.make(from: key(language: .english)))
        XCTAssertNotEqual(base, QueryFingerprint.make(from: key(custom: "多给例句")))
        XCTAssertEqual(base, QueryFingerprint.make(from: key(custom: " \n ")))
    }

    /// 参数入口与键派生入口结果一致（历史写入与查找共用，防维度漂移）
    func test_makeWithParameters_matchesKeyDerived() {
        let viaParameters = QueryFingerprint.make(
            term: "helm", context: "k8s", source: .llm,
            baseURL: "https://api.x.com", model: "m",
            apiProtocol: .openAICompatible, profileID: nil,
            outputLanguage: .english, customPrompt: "多给例句"
        )
        XCTAssertEqual(viaParameters, QueryFingerprint.make(from: key(language: .english, custom: "多给例句")))
    }

    /// 摘要定长、不含原文；空白归 none
    func test_customPromptDigest_isOpaqueAndStable() {
        let digest = InterpretationCache.customPromptDigest("secret requirement")
        XCTAssertEqual(digest.count, 16)
        XCTAssertFalse(digest.contains("secret"))
        XCTAssertEqual(digest, InterpretationCache.customPromptDigest(" secret requirement \n"))
        XCTAssertEqual(InterpretationCache.customPromptDigest("  "), "none")
    }
}

/// 请求体级验证：合成后的系统提示词确实进入各协议的 system 字段
/// （OpenAI 兼容走 messages[0]，Anthropic 走顶层 system）。网络经 MockURLProtocol，不发真实请求。
@MainActor
final class ProviderPromptDeliveryTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.responder = nil
        super.tearDown()
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    func test_openAICompat_systemMessageCarriesLanguageAndCustomPrompt() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (response, Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8))
        }
        let provider = OpenAICompatProvider(config: .init(
            baseURL: "https://api.deepseek.com", apiKey: "sk-test", model: "deepseek-chat",
            outputLanguage: .english, customPrompt: "面向初学者"
        ), session: session())
        _ = try await provider.interpret("helm", context: nil)

        let body = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        let system = try XCTUnwrap(messages.first?["content"])
        XCTAssertTrue(system.contains("释义正文一律使用English输出"), "实际：\(system)")
        XCTAssertTrue(system.contains("面向初学者"), "实际：\(system)")
    }

    func test_anthropic_topLevelSystemCarriesTranslationTarget() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (response, Data(#"{"content":[{"type":"text","text":"ok"}]}"#.utf8))
        }
        let provider = AnthropicProvider(config: .init(
            baseURL: "https://api.anthropic.com", apiKey: "test", model: "model",
            explanationStyle: .translation, outputLanguage: .japanese
        ), session: session())
        _ = try await provider.interpret("你好", context: nil)

        let body = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let system = try XCTUnwrap(json["system"] as? String)
        XCTAssertTrue(system.contains("翻译为日本語"), "实际：\(system)")
        XCTAssertFalse(system.contains("非中文翻译为简体中文"))
    }
}