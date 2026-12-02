import XCTest

@testable import ClickToKnow

/// 状态总览结论的优先级：一次 `resolve` 决定标题 / 按钮 / 图标 / 颜色，这里锁住判定顺序，
/// 防止以后有人在某处单独加条件导致标题与按钮口径不一致。
final class StatusSummaryTests: XCTestCase {
    /// 便捷调用：默认按「大模型模式、热键已注册、未暂停、密钥来自钥匙串」填满参数
    private func resolve(
        accessibility: AccessibilityPermissionState = .granted,
        llmStatus: AppConfig.LLMStatus = .ready,
        localDictionaryOnly: Bool = false,
        hotkeyConfigured: Bool = true,
        hotKeyPaused: Bool = false,
        keySource: AppConfig.APIKeySource = .keychain,
        profileCount: Int = 1,
        activeModel: String = "gpt-x"
    ) -> StatusSummary {
        StatusSummary.resolve(
            accessibility: accessibility,
            llmStatus: llmStatus,
            localDictionaryOnly: localDictionaryOnly,
            hotkeyConfigured: hotkeyConfigured,
            hotKeyPaused: hotKeyPaused,
            keySource: keySource,
            profileCount: profileCount,
            activeModel: activeModel,
            hotKeyDisplay: "⌥D"
        )
    }

    // MARK: - 权限优先

    /// 授权失效优先于一切：即使大模型未配置 / 热键未注册，也先引导修复授权
    func test_invalidatedAccessibilityWinsOverEverything() {
        XCTAssertEqual(
            resolve(accessibility: .invalidated, llmStatus: .notConfigured, hotkeyConfigured: false),
            .accessibilityInvalidated
        )
    }

    /// 从未授权同样优先于 LLM 状态（动作与失效态一致，都是先重置再授权）
    func test_missingAccessibilityWinsOverLLMStatus() {
        XCTAssertEqual(resolve(accessibility: .notGranted, llmStatus: .missingKey), .accessibilityMissing)
    }

    // MARK: - LLM 三态

    /// LLM 就绪且热键已注册 → 一切就绪，并带上快捷键展示文案
    func test_readyLLMWithHotkeyIsReady() {
        XCTAssertEqual(resolve(), .ready(hotKeyDisplay: "⌥D"))
    }

    /// 已配置但缺密钥：钥匙串待授权时可就地授权，否则引导去填写
    func test_missingKeyDistinguishesKeychainAuthorization() {
        XCTAssertEqual(
            resolve(llmStatus: .missingKey, keySource: .keychainNeedsAuthorization),
            .llmMissingKey(needsAuthorization: true, model: "gpt-x")
        )
        XCTAssertEqual(
            resolve(llmStatus: .missingKey, keySource: .none),
            .llmMissingKey(needsAuthorization: false, model: "gpt-x")
        )
    }

    /// 未配置：携带 profileCount 供标题区分「尚未配置」与「配置不完整」
    func test_notConfiguredCarriesProfileCount() {
        XCTAssertEqual(resolve(llmStatus: .notConfigured, profileCount: 0), .llmNotConfigured(profileCount: 0))
        XCTAssertEqual(resolve(llmStatus: .notConfigured, profileCount: 2), .llmNotConfigured(profileCount: 2))
    }

    /// LLM 就绪但热键未注册 → 引导修改快捷键；暂停则优先显示「已暂停」
    func test_hotkeyUnregisteredAndPausedWithReadyLLM() {
        XCTAssertEqual(resolve(hotkeyConfigured: false), .hotKeyUnregistered(localDictionaryOnly: false))
        XCTAssertEqual(resolve(hotkeyConfigured: false, hotKeyPaused: true), .paused(localDictionaryOnly: false))
    }

    /// LLM 未就绪时「暂停」不参与判定：仍应先引导配置大模型
    func test_pausedDoesNotMaskLLMProblems() {
        XCTAssertEqual(resolve(llmStatus: .notConfigured, hotKeyPaused: true), .llmNotConfigured(profileCount: 1))
    }

    // MARK: - 仅本地词典

    /// 仅本地词典模式下不看 LLM 状态：热键已注册即就绪
    func test_localDictionaryIgnoresLLMStatus() {
        XCTAssertEqual(
            resolve(llmStatus: .notConfigured, localDictionaryOnly: true, profileCount: 0),
            .localDictionaryReady
        )
        XCTAssertEqual(
            resolve(localDictionaryOnly: true, hotkeyConfigured: false),
            .hotKeyUnregistered(localDictionaryOnly: true)
        )
        XCTAssertEqual(
            resolve(localDictionaryOnly: true, hotKeyPaused: true),
            .paused(localDictionaryOnly: true)
        )
    }
}
