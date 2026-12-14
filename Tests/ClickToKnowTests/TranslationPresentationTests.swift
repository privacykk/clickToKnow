import AppKit
import XCTest

@testable import ClickToKnow

/// 翻译长文本的「原文 / 译文」上下对照：展示条件与排版顺序。
/// 纯展示逻辑，历史与缓存只存译文，因此这里不涉及网络与数据库。
@MainActor
final class TranslationPresentationTests: XCTestCase {
    private func longText(_ count: Int) -> String {
        String(repeating: "长", count: count)
    }

    // MARK: - 展示条件

    /// 只有「开关开 + 翻译模板 + 真走 LLM + 长文本」四个条件同时成立才展示原文
    func testShowsOriginalOnlyForLongLLMTranslation() {
        XCTAssertTrue(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: true, original: longText(30)
        ))
        XCTAssertFalse(TranslationPresentation.showsOriginal(
            enabled: false, style: .translation, usesLLM: true, original: longText(30)
        ))
        XCTAssertFalse(TranslationPresentation.showsOriginal(
            enabled: true, style: .technical, usesLLM: true, original: longText(30)
        ))
        XCTAssertFalse(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: false, original: longText(30)
        ), "系统词典结果不是翻译，不能贴「译文」标签冒充")
    }

    /// 字数门槛边界：29 字不展示、30 字展示；含换行的短文本（段落）也展示
    func testLengthThresholdAndNewlineRule() {
        XCTAssertFalse(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: true, original: longText(29)
        ))
        XCTAssertTrue(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: true, original: longText(30)
        ))
        XCTAssertTrue(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: true, original: "第一行\n第二行"
        ), "含换行的段落即使很短也值得对照")
        XCTAssertFalse(TranslationPresentation.showsOriginal(
            enabled: true, style: .translation, usesLLM: true, original: "  \n  "
        ), "空白内容没有可对照的原文")
    }

    // MARK: - 排版

    /// 原文块包含「原文」标签与原文正文（首尾空白被去掉）
    func testOriginalBlockContainsCaptionAndTrimmedText() {
        let block = TranslationPresentation.originalBlock("  一段原文  ")
        XCTAssertTrue(block.string.hasPrefix("原文\n"))
        XCTAssertTrue(block.string.contains("一段原文"))
        XCTAssertFalse(block.string.contains("  一段原文  "), "展示前应去掉首尾空白")
    }

    /// 组合顺序：原文在上、译文在下
    func testComposeOrdersOriginalBeforeTranslation() {
        let original = "这是一段很长的原文内容，用于验证上下顺序。"
        let translation = NSAttributedString(string: "This is the translation.")
        let composed = TranslationPresentation.compose(
            originalBlock: TranslationPresentation.originalBlock(original),
            translation: translation
        ).string

        let originalRange = composed.range(of: original)
        let translationRange = composed.range(of: "This is the translation.")
        XCTAssertNotNil(originalRange)
        XCTAssertNotNil(translationRange)
        XCTAssertLessThan(
            originalRange!.lowerBound, translationRange!.lowerBound,
            "原文必须排在译文之前，实际：\(composed)"
        )
        XCTAssertTrue(composed.contains("译文"))
    }

    /// 历史来源提示置顶，其次原文，最后译文
    func testComposePutsNoteBeforeOriginal() {
        let note = NSAttributedString(string: "来自本地历史")
        let original = "这是一段很长的原文内容，用于验证三段顺序。"
        let translation = NSAttributedString(string: "translation")
        let composed = TranslationPresentation.compose(
            originalBlock: TranslationPresentation.originalBlock(original),
            translation: translation,
            prefix: note
        ).string

        let noteRange = composed.range(of: "来自本地历史")!
        let originalRange = composed.range(of: original)!
        let translationRange = composed.range(of: "translation")!
        XCTAssertLessThan(noteRange.lowerBound, originalRange.lowerBound)
        XCTAssertLessThan(originalRange.lowerBound, translationRange.lowerBound)
    }
}

/// 「翻译时显示原文」配置键：默认开启、可持久化，且属于纯展示开关（不广播配置变更）。
final class TranslationOriginalSettingTests: XCTestCase {
    private var suite: TestHelpers.IsolatedDefaults!
    private var secrets: TestHelpers.InMemorySecretStore!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-translation-display")
        secrets = TestHelpers.InMemorySecretStore()
        config = TestHelpers.makeConfig(defaults: suite.defaults, secrets: secrets)
    }

    override func tearDown() {
        suite.cleanUp()
        super.tearDown()
    }

    /// 默认开启：长文本翻译开箱即可对照
    func testDefaultIsOn() {
        XCTAssertTrue(config.showsTranslationOriginal)
    }

    /// 往返持久化：关掉后重新读同一份 defaults 仍为关
    func testPersistsToggle() {
        config.showsTranslationOriginal = false
        XCTAssertFalse(config.showsTranslationOriginal)
        XCTAssertFalse(AppConfig(defaults: suite.defaults, secrets: secrets).showsTranslationOriginal)
        config.showsTranslationOriginal = true
        XCTAssertTrue(config.showsTranslationOriginal)
    }

    /// 纯展示开关：不改变请求与缓存内容，写入不得触发 LLM / 隐私广播（否则会清缓存并关掉弹窗）
    func testToggleDoesNotBroadcast() {
        var llmChanges = 0
        var privacyChanges = 0
        let llmToken = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in llmChanges += 1 }
        let privacyToken = NotificationCenter.default.addObserver(
            forName: AppConfig.privacyChangedNotification, object: nil, queue: nil
        ) { _ in privacyChanges += 1 }
        defer {
            NotificationCenter.default.removeObserver(llmToken)
            NotificationCenter.default.removeObserver(privacyToken)
        }

        config.showsTranslationOriginal = false
        config.showsTranslationOriginal = true

        XCTAssertEqual(llmChanges, 0)
        XCTAssertEqual(privacyChanges, 0)
    }
}