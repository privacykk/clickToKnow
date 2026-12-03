import XCTest

@testable import ClickToKnow

/// 「对选中内容提问」的配置面：入口开关与快捷提示词列表。
/// 每个用例用独立 UserDefaults suite 隔离，不碰真实配置。
final class FollowUpConfigTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var config: AppConfig!

    override func setUp() {
        super.setUp()
        suiteName = "ctk-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        config = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// 升级用户未设置过开关：入口默认关闭，保持升级前的体验不变
    func testFollowUpToggleDefaultsOff() {
        XCTAssertFalse(config.showsFollowUpPrompt)
    }

    /// 开关往返持久化；且作为纯 UI 开关不得广播 llmConfigChanged——
    /// 那会让 AppDelegate 清空缓存并关闭弹窗，对一个只影响按钮显隐的开关过重。
    func testFollowUpTogglePersistsWithoutBroadcast() {
        var broadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in broadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.showsFollowUpPrompt = true
        XCTAssertTrue(config.showsFollowUpPrompt)
        config.showsFollowUpPrompt = true // 同值重复写入不产生副作用
        XCTAssertEqual(defaults.object(forKey: "showsFollowUpPrompt") as? Bool, true)

        // 另一个 AppConfig 实例读同一 suite：证明真的落了盘
        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertTrue(reloaded.showsFollowUpPrompt)
        XCTAssertEqual(broadcasts, 0, "纯 UI 开关不应触发 LLM 配置变更广播")
    }

    /// 未设置过快捷词：回落内置四条（与产品截图一致）
    func testShortcutsDefaultToBuiltInOnes() {
        XCTAssertEqual(config.followUpShortcuts.map(\.title), [
            "解释这段内容", "翻译这段内容", "总结这段内容", "改写这段文字",
        ])
        XCTAssertTrue(FollowUpShortcut.defaultShortcuts.allSatisfy { !$0.prompt.isEmpty })
    }

    /// 自定义列表 JSON 往返：顺序、文案、提示词与 id 都原样保留（id 是编辑弹窗区分行的依据）
    func testShortcutsRoundTrip() throws {
        let custom = [
            FollowUpShortcut(title: "找动词", prompt: "列出这段文字里的全部动词"),
            FollowUpShortcut(title: "起标题", prompt: "为这段文字起三个标题"),
        ]
        config.followUpShortcuts = custom

        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertEqual(reloaded.followUpShortcuts, custom)
        XCTAssertNotNil(defaults.data(forKey: "followUpShortcuts"))
    }

    /// 写入即规范化：去首尾空白、丢弃空条目、超长截断、最多 8 条
    func testShortcutsAreNormalizedOnWrite() {
        let items = [
            FollowUpShortcut(title: "  解释  ", prompt: "  解释这段内容  "),
            FollowUpShortcut(title: "", prompt: "文案为空"),
            FollowUpShortcut(title: "提示词为空", prompt: "   "),
            FollowUpShortcut(title: String(repeating: "长", count: 30), prompt: String(repeating: "字", count: 400)),
        ] + (1...7).map { FollowUpShortcut(title: "第\($0)条", prompt: "p\($0)") }

        config.followUpShortcuts = items

        let result = config.followUpShortcuts
        XCTAssertEqual(result.count, AppConfig.followUpShortcutsLimit, "最多保留 \(AppConfig.followUpShortcutsLimit) 条")
        XCTAssertEqual(result[0].title, "解释")
        XCTAssertEqual(result[0].prompt, "解释这段内容")
        XCTAssertEqual(result[1].title.count, AppConfig.followUpTitleLimit, "文案截断到上限")
        XCTAssertEqual(result[1].prompt.count, AppConfig.followUpPromptLimit, "提示词截断到上限")
        XCTAssertFalse(result.contains { $0.title.isEmpty || $0.prompt.isEmpty }, "空条目不得写入")
        XCTAssertEqual(result.last?.title, "第6条", "超出上限的条目被丢弃")
        XCTAssertFalse(result.contains { $0.title == "第7条" })
    }

    /// 重复 id 只保留首个（避免编辑弹窗按 id 定位时改错行）
    func testNormalizedShortcutsDeduplicatesByID() {
        let id = UUID()
        let items = [
            FollowUpShortcut(id: id, title: "甲", prompt: "a"),
            FollowUpShortcut(id: id, title: "乙", prompt: "b"),
            FollowUpShortcut(title: "丙", prompt: "c"),
        ]
        XCTAssertEqual(AppConfig.normalizedShortcuts(items).map(\.title), ["甲", "丙"])
    }

    /// defaults 里的数据被手改损坏：读取不得崩溃，回落默认四条
    func testCorruptedShortcutsFallBackToDefaults() {
        defaults.set(Data("not json".utf8), forKey: "followUpShortcuts")
        XCTAssertEqual(config.followUpShortcuts, FollowUpShortcut.defaultShortcuts)
    }

    /// 快捷词列表同样不进缓存键、不触发 LLM 配置广播（它只决定面板上的按钮文案）
    func testShortcutsWriteDoesNotBroadcastLLMConfigChange() {
        var broadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in broadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.followUpShortcuts = [FollowUpShortcut(title: "甲", prompt: "a")]
        XCTAssertEqual(broadcasts, 0)
    }

    /// 常驻开关：默认开启（问完点别处不消失，这是用户报的「一点空白就全没了」的修复），
    /// 往返持久化，且同属纯 UI 开关不广播——面板与释义弹窗在判定时实时读它，
    /// 所以切完立即生效，不需要通知链路
    func testPinToggleDefaultsOnAndPersistsWithoutBroadcast() {
        XCTAssertTrue(config.pinsFollowUpPanel)

        var broadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in broadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.pinsFollowUpPanel = false
        XCTAssertFalse(config.pinsFollowUpPanel)
        XCTAssertEqual(defaults.object(forKey: "pinsFollowUpPanel") as? Bool, false)

        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertFalse(reloaded.pinsFollowUpPanel)
        XCTAssertEqual(broadcasts, 0, "常驻开关不应触发 LLM 配置变更广播")
    }

    /// 回传轮数：默认 8；可配 0…20，越界收敛；属纯行为开关不广播（追问本就不进释义缓存键）
    func testFollowUpHistoryTurnsDefaultsClampsAndPersistsWithoutBroadcast() {
        XCTAssertEqual(config.followUpHistoryTurns, AppConfig.defaultFollowUpHistoryTurns)

        var broadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification, object: nil, queue: nil
        ) { _ in broadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.followUpHistoryTurns = 4
        XCTAssertEqual(config.followUpHistoryTurns, 4)
        XCTAssertEqual(defaults.object(forKey: "followUpHistoryTurns") as? Int, 4)

        config.followUpHistoryTurns = 0
        XCTAssertEqual(config.followUpHistoryTurns, 0, "0 表示每问独立、不带上文，必须保留而不是回落默认值")

        config.followUpHistoryTurns = 99_999
        XCTAssertEqual(config.followUpHistoryTurns, AppConfig.followUpHistoryTurnsRange.upperBound)

        // 手改持久化值为负数：读取侧收敛到 0，不得变成「全部回传」
        defaults.set(-5, forKey: "followUpHistoryTurns")
        XCTAssertEqual(config.followUpHistoryTurns, 0)

        let reloaded = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())
        XCTAssertEqual(reloaded.followUpHistoryTurns, 0, "证明真的落了盘")
        XCTAssertEqual(broadcasts, 0, "追问轮数不应触发 LLM 配置变更广播")
    }

    /// 上下文长度：默认 200，可配 0…2000（0 = 不取前后文），越界收敛；
    /// 它改变实际发送给模型的内容，因此与其它隐私开关一样广播 privacyChanged
    func testContextCharacterLimitDefaultsClampsAndBroadcasts() {
        XCTAssertEqual(config.contextCharacterLimit, AppConfig.defaultContextCharacterLimit)

        var broadcasts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AppConfig.privacyChangedNotification, object: nil, queue: nil
        ) { _ in broadcasts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        config.contextCharacterLimit = 500
        XCTAssertEqual(config.contextCharacterLimit, 500)
        XCTAssertEqual(defaults.object(forKey: "contextCharacterLimit") as? Int, 500)
        XCTAssertEqual(broadcasts, 1)

        config.contextCharacterLimit = 500 // 同值重复写入不产生副作用
        XCTAssertEqual(broadcasts, 1)

        config.contextCharacterLimit = 9999
        XCTAssertEqual(config.contextCharacterLimit, AppConfig.contextCharacterLimitRange.upperBound)

        defaults.set(-10, forKey: "contextCharacterLimit")
        XCTAssertEqual(config.contextCharacterLimit, 0, "损坏值收敛到 0（不取前后文）")
    }
}

/// 追问提示词合成（纯函数）：与释义模板分开，但沿用输出语言与自定义要求两条约束。
final class FollowUpPromptTests: XCTestCase {
    /// 无额外约束：就是追问模板本身，不得混入释义模板的字段格式
    func testSystemPromptIsTemplateOnlyWithoutExtras() {
        let prompt = FollowUpPrompt.systemPrompt()
        XCTAssertEqual(prompt, FollowUpPrompt.systemTemplate)
        XCTAssertFalse(prompt.contains("音标"), "追问不套用释义模板的字段格式")
        XCTAssertTrue(prompt.contains("阅读助手"))
    }

    /// 输出语言与自定义要求作为附加约束拼在模板之后；自定义提示词是附加而非替换
    func testSystemPromptAppendsLanguageAndCustomRequirements() {
        let prompt = FollowUpPrompt.systemPrompt(outputLanguage: .simplifiedChinese, customPrompt: "  回答不超过 100 字  ")
        XCTAssertTrue(prompt.hasPrefix(FollowUpPrompt.systemTemplate), "模板必须保留在前")
        XCTAssertTrue(prompt.contains(OutputLanguage.simplifiedChinese.instruction!))
        XCTAssertTrue(prompt.contains("回答不超过 100 字"), "自定义要求去首尾空白后附加")
        XCTAssertFalse(prompt.contains("  回答"), "不得带入原始空白")
    }

    /// 用户消息：问题在前、选中文本围栏包裹、上下文可选
    func testUserPromptPutsQuestionFirstAndFencesText() {
        let prompt = FollowUpPrompt.userPrompt(
            question: "这段话的核心论点是什么？", about: "第一段原文\n第二段原文", context: "前文语境"
        )
        let questionRange = prompt.range(of: "问题：这段话的核心论点是什么？")
        let textRange = prompt.range(of: "选中的文字：")
        let contextRange = prompt.range(of: "上下文（选区前后文")
        XCTAssertNotNil(questionRange)
        XCTAssertNotNil(textRange)
        XCTAssertNotNil(contextRange)
        XCTAssertTrue(questionRange!.lowerBound < textRange!.lowerBound, "问题在前，模型先知道意图再读原文")
        XCTAssertTrue(textRange!.lowerBound < contextRange!.lowerBound)
        XCTAssertTrue(prompt.contains("\"\"\"\n第一段原文\n第二段原文\n\"\"\""), "选中文本用围栏包裹")
        XCTAssertTrue(prompt.contains("前文语境"))
    }

    /// 无上下文（或隐私开关关掉后传 nil）：不得出现空的「上下文」段落
    func testUserPromptOmitsEmptyContext() {
        let prompt = FollowUpPrompt.userPrompt(question: "为什么？", about: "原文", context: nil)
        XCTAssertFalse(prompt.contains("上下文"))

        let emptyContext = FollowUpPrompt.userPrompt(question: "为什么？", about: "原文", context: "")
        XCTAssertEqual(emptyContext, prompt, "空串与 nil 语义一致")
    }

    /// 历史摘要：压成单行并截断，让历史列表能看出「问的是哪段文字」又不整段占屏
    func testHistoryExcerptCollapsesAndTruncates() {
        XCTAssertEqual(FollowUpPrompt.historyExcerpt(of: "  多行\n\n文本  换行  "), "多行 文本 换行")

        let long = String(repeating: "字", count: 100)
        let excerpt = FollowUpPrompt.historyExcerpt(of: long, limit: 80)
        XCTAssertEqual(excerpt.count, 81, "80 个字符 + 省略号")
        XCTAssertTrue(excerpt.hasSuffix("…"))

        XCTAssertEqual(FollowUpPrompt.historyExcerpt(of: "短文本", limit: 80), "短文本", "未超限不加省略号")
    }

    /// 四种协议统一经 LLMEndpointConfig 取追问系统提示词：与释义系统提示词同源约束、不同模板
    func testEndpointConfigExposesFollowUpSystemPrompt() {
        let config = LLMEndpointConfig(
            baseURL: "https://api.anthropic.com", apiKey: "k", model: "m",
            outputLanguage: .english, customPrompt: "只回答要点"
        )
        XCTAssertEqual(config.followUpSystemPrompt, FollowUpPrompt.systemPrompt(
            outputLanguage: .english, customPrompt: "只回答要点"
        ))
        XCTAssertNotEqual(config.followUpSystemPrompt, config.systemPrompt, "追问与释义的模板必须不同")
        XCTAssertFalse(config.followUpSystemPrompt.contains("音标"))
        XCTAssertTrue(config.followUpSystemPrompt.contains("只回答要点"), "自定义要求对追问同样生效")
    }
}
