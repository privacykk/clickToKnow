import XCTest

@testable import ClickToKnow

/// 预设反查与不变量：URL 归一化匹配、免密钥预设集合、自定义项空值、协议归属。
final class ProviderPresetsTests: XCTestCase {
    /// 已知端点反查（尾斜杠/大小写不敏感）
    func testMatchingKnownPresetsIgnoresTrailingSlashAndCase() {
        XCTAssertEqual(ProviderPresets.matching(baseURL: "https://api.deepseek.com/")?.id, "deepseek")
        XCTAssertEqual(ProviderPresets.matching(baseURL: "HTTPS://API.MOONSHOT.CN/v1")?.id, "moonshot")
        XCTAssertEqual(
            ProviderPresets.matching(baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1")?.id,
            "qwen"
        )
        XCTAssertEqual(
            ProviderPresets.matching(baseURL: "http://localhost:11434/v1")?.id,
            "ollama"
        )
    }

    func testUnknownOrEmptyBaseURLDoesNotMatch() {
        XCTAssertNil(ProviderPresets.matching(baseURL: "https://example.com/v1"))
        XCTAssertNil(ProviderPresets.matching(baseURL: "   "))
        XCTAssertNil(ProviderPresets.matching(baseURL: ""))
    }

    /// 只有「本地 Ollama」与「免费 B 站翻译」允许空密钥：其余预设缺密钥都必须回落系统词典
    func testKeyOptionalPresetsAreOllamaAndBilibiliTranslate() {
        let keyOptionalIDs = Set(ProviderPresets.all.filter(\.apiKeyOptional).map(\.id))
        XCTAssertEqual(keyOptionalIDs, ["ollama", ProviderPresets.bilibiliTranslateID])
        for preset in ProviderPresets.all {
            XCTAssertEqual(
                preset.apiKeyOptional,
                preset.id == "ollama" || preset.id == ProviderPresets.bilibiliTranslateID,
                "\(preset.id) 的 apiKeyOptional 不符合预期"
            )
        }
    }

    /// 免费 B 站翻译预设：端点、模型、协议三件套必须与官方示例一致（一键添加依赖它）
    func testBilibiliTranslatePresetMatchesOfficialEndpoint() {
        let preset = ProviderPresets.bilibiliTranslate
        XCTAssertEqual(preset.baseURL, "https://index-translate.bilibili.com/v1")
        XCTAssertEqual(preset.apiProtocol, .bilibiliTranslate)
        XCTAssertTrue(preset.suggestedModels.contains("Index-Translate-35B-A3B"))
        XCTAssertTrue(preset.apiKeyOptional, "免费端点不应要求密钥")
        XCTAssertEqual(ProviderPresets.matching(baseURL: preset.baseURL)?.id, preset.id)
    }

    func testCustomPresetCarriesNoValues() {
        let custom = ProviderPresets.all.first { $0.id == ProviderPresets.customID }
        XCTAssertEqual(custom?.baseURL, "")
        XCTAssertEqual(custom?.suggestedModels, [])
    }

    func testNonCustomPresetsAllHaveBaseURLAndModels() {
        for preset in ProviderPresets.all where preset.id != ProviderPresets.customID {
            XCTAssertFalse(preset.baseURL.isEmpty, "\(preset.id) 缺少 baseURL")
            XCTAssertFalse(preset.suggestedModels.isEmpty, "\(preset.id) 缺少推荐模型")
        }
    }

    /// 协议字段 sanity check：anthropic/gemini 走各自原生协议，其余全部 OpenAI Chat Completions
    func testPresetProtocolsMatchVendor() {
        for preset in ProviderPresets.all {
            let expected: APIProtocol
            switch preset.id {
            case "anthropic": expected = .anthropic
            case "gemini": expected = .gemini
            case ProviderPresets.bilibiliTranslateID: expected = .bilibiliTranslate
            default: expected = .openAICompatible
            }
            XCTAssertEqual(preset.apiProtocol, expected, "\(preset.id) 的 apiProtocol 不符合预期")
        }
    }
}
