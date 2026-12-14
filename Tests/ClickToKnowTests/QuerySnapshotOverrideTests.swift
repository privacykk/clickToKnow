import XCTest

@testable import ClickToKnow

/// 「翻译」动作的快照覆写（R4.1 / R4.2 / R6.4 / R6.5）：
/// 覆写只改 `explanationStyle` 一个维度，端点 / 模型 / 协议 / 密钥 / 语言 / 自定义提示词与
/// `usesLLM` / `sendsContext` 判定必须逐项保持原值——覆写是「本次查询换模板」，
/// 不是「重新读一遍配置」。
///
/// 另外锁住两件事：
/// 1. 模板维度本就在缓存键与历史指纹里，翻译与释义天然分键（否则两者结果互相串味）；
/// 2. 本特性不新增提示词语义、不新增指纹维度，因此 `promptVersion` / `QueryFingerprint.version`
///    必须停在原值（R6.5）。若将来真的改了模板文案或键维度，这两个断言会提醒你同步递增。
final class QuerySnapshotOverrideTests: XCTestCase {
    private let profileID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func makeSnapshot(
        style: ExplanationStyle = .technical,
        apiKey: String = "sk-test-key",
        localDictionaryOnly: Bool = false
    ) -> QuerySnapshot {
        QuerySnapshot(
            profileID: profileID,
            apiProtocol: .openAICompatible,
            baseURL: "https://api.deepseek.com",
            model: "deepseek-chat",
            apiKey: apiKey,
            localDictionaryOnly: localDictionaryOnly,
            explanationStyle: style,
            outputLanguage: .simplifiedChinese,
            customPrompt: "  术语保留原文，不要翻译  ",
            streamsResults: false
        )
    }

    /// 覆写后只有模板变化，其余字段逐项相等
    func testOverrideChangesExplanationStyleOnly() {
        let base = makeSnapshot(style: .technical)
        let translated = base.overridingExplanationStyle(.translation)

        XCTAssertEqual(translated.explanationStyle, .translation)
        XCTAssertEqual(translated.profileID, base.profileID)
        XCTAssertEqual(translated.apiProtocol, base.apiProtocol)
        XCTAssertEqual(translated.baseURL, base.baseURL)
        XCTAssertEqual(translated.model, base.model)
        XCTAssertEqual(translated.apiKey, base.apiKey)
        XCTAssertEqual(translated.usesLLM, base.usesLLM)
        XCTAssertEqual(translated.outputLanguage, base.outputLanguage)
        XCTAssertEqual(translated.customPrompt, base.customPrompt)
        XCTAssertEqual(translated.streamsResults, base.streamsResults)
        // 私有判定 sendsContext 只能间接观测：同一份上下文两边的取用结果必须一致
        XCTAssertEqual(translated.contextForRequest("上下文"), base.contextForRequest("上下文"))
        // 合成 Equatable：除模板外全等 → 两个值不相等，但差异只在模板
        XCTAssertNotEqual(base, translated)
        XCTAssertEqual(base.overridingExplanationStyle(.technical), base, "覆写成同一个模板应得到等值快照")
    }

    /// 密钥清洗结果被原样沿用（不因为覆写而把已清洗的密钥再走一遍或丢失）
    func testOverrideKeepsSanitizedAPIKey() {
        let base = makeSnapshot(apiKey: "  sk-\n test\tkey ")
        // 清洗规则是「剥除全部空白」而不是 trim：连字符等其它字符一律保留
        XCTAssertEqual(base.apiKey, "sk-testkey")
        let translated = base.overridingExplanationStyle(.translation)
        XCTAssertEqual(translated.apiKey, "sk-testkey")
        XCTAssertTrue(translated.usesLLM)
    }

    /// 未就绪快照（缺密钥 / 仅本地词典）覆写成翻译后仍然「不走 LLM」：
    /// 覆写不得让 `usesLLM` 凭空变真，否则翻译会绕过 AppDelegate 的守门直接请求
    func testOverrideNeverFlipsUsesLLM() {
        let missingKey = makeSnapshot(apiKey: "")
        XCTAssertFalse(missingKey.usesLLM)
        XCTAssertFalse(missingKey.overridingExplanationStyle(.translation).usesLLM)

        let localOnly = makeSnapshot(localDictionaryOnly: true)
        XCTAssertFalse(localOnly.usesLLM)
        XCTAssertFalse(localOnly.overridingExplanationStyle(.translation).usesLLM)
        XCTAssertNil(localOnly.overridingExplanationStyle(.translation).contextForRequest("上下文"))
    }

    /// 同词条、同配置、仅模板不同：缓存键与历史指纹都必须不同（R4.2 / R6.5 天然分键）
    func testTranslationAndExplainTakeDifferentCacheKeysAndFingerprints() {
        let explain = makeSnapshot(style: .technical)
        let translated = explain.overridingExplanationStyle(.translation)

        func key(_ snapshot: QuerySnapshot) -> InterpretationCache.Key {
            InterpretationCache.key(
                term: "helm",
                context: "航海的舵轮与 K8s 的 helm 不是一回事",
                source: snapshot.source,
                baseURL: snapshot.baseURL,
                model: snapshot.model,
                apiProtocol: snapshot.apiProtocol,
                profileID: snapshot.profileID,
                explanationStyle: snapshot.explanationStyle,
                outputLanguage: snapshot.outputLanguage,
                customPrompt: snapshot.customPrompt
            )
        }

        let explainKey = key(explain)
        let translatedKey = key(translated)
        XCTAssertEqual(explainKey.term, translatedKey.term, "词条维度不变")
        XCTAssertEqual(explainKey.model, translatedKey.model, "模型维度不变")
        XCTAssertNotEqual(explainKey.promptFingerprint, translatedKey.promptFingerprint)
        XCTAssertNotEqual(explainKey, translatedKey)
        XCTAssertNotEqual(
            QueryFingerprint.make(from: explainKey), QueryFingerprint.make(from: translatedKey),
            "历史复用同样要分键，否则点「翻译」会命中旧的释义记录"
        )
    }

    /// R6.5 锁：本特性不改提示词语义、不加指纹维度，两处版本号必须保持原值
    func testPromptAndFingerprintVersionsStayUntouched() {
        XCTAssertEqual(InterpretationCache.promptVersion, "3", "本特性未改提示词语义，不应递增提示词版本")
        XCTAssertEqual(QueryFingerprint.version, "3", "本特性未新增指纹维度，不应递增指纹版本")
    }
}