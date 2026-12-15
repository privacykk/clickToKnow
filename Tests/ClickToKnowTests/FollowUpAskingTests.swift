import XCTest

@testable import ClickToKnow

/// 追问请求（FollowUpAsking）：四种协议都必须「追问模板做 system、问题在前做 user」，
/// 返回的 term 承载问题（历史列表标题），content 是回答。
/// 全部经 MockURLProtocol，不发真实请求。
@MainActor
final class FollowUpAskingTests: XCTestCase {
    private let question = "这段话的核心论点是什么？"
    private let text = "ClickToKnow 是一款划词释义工具。"
    private let context = "选区前后的语境"

    override func tearDown() {
        MockURLProtocol.responder = nil
        super.tearDown()
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// 记录请求体并返回固定响应
    private func stub(_ response: String, validate: @escaping (URLRequest) throws -> Void = { _ in }) {
        MockURLProtocol.responder = { request in
            try validate(request)
            let url = try XCTUnwrap(request.url)
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (http, Data(response.utf8))
        }
    }

    private func sse(_ events: [String]) -> String {
        events.map { "data: \($0)\r\n\r\n" }.joined()
    }

    private static func body(of request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(TestHelpers.bodyData(of: request))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private let endpoint = LLMEndpointConfig(
        baseURL: "https://example.com", apiKey: "test", model: "model", customPrompt: "只回答要点"
    )

    /// 四条断言共用：system 必须是追问模板（含自定义要求、不含释义字段），user 必须是问题在前的追问消息；
    /// 非流式请求体的 stream 键可以为缺省或 false，但绝不能是 true（反之流式必须显式为 true）
    private func assertFollowUpPayload(
        system: String?, user: String?, stream: Bool?, streaming: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(system, endpoint.followUpSystemPrompt, "system 应为追问模板", file: file, line: line)
        XCTAssertFalse(system?.contains("音标") ?? true, "不得混入释义模板字段", file: file, line: line)
        XCTAssertEqual(user, FollowUpPrompt.userPrompt(question: question, about: text, context: context), file: file, line: line)
        if streaming {
            XCTAssertEqual(stream, true, "流式追问必须显式开 stream", file: file, line: line)
        } else {
            XCTAssertNotEqual(stream, true, "非流式追问不得开 stream", file: file, line: line)
        }
    }

    private func assertResult(_ result: Interpretation, answer: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.term, question, "term 承载问题（历史列表标题）", file: file, line: line)
        XCTAssertEqual(result.content, answer, file: file, line: line)
        XCTAssertEqual(result.source, .llm, file: file, line: line)
    }

    // MARK: - OpenAI Chat Completions

    func test_openAICompatibleAskSendsSystemAndUserMessages() async throws {
        var captured: URLRequest?
        stub(#"{"choices":[{"message":{"content":"**论点**：划词即释义"}}]}"#) { captured = $0 }
        let provider = OpenAICompatProvider(config: endpoint, session: session())

        let result = try await provider.ask(question, about: text, context: context)

        let json = try Self.body(of: XCTUnwrap(captured))
        XCTAssertEqual(json["model"] as? String, "model")
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertEqual(messages[1]["role"], "user")
        assertFollowUpPayload(system: messages[0]["content"], user: messages[1]["content"], stream: json["stream"] as? Bool)
        assertResult(result, answer: "**论点**：划词即释义")
    }

    func test_openAICompatibleAskStreamingUsesFollowUpPromptAndAccumulates() async throws {
        var captured: URLRequest?
        stub(sse([
            #"{"choices":[{"delta":{"role":"assistant"}}]}"#,
            #"{"choices":[{"delta":{"content":"论点一"}}]}"#,
            #"{"choices":[{"delta":{"content":"；论点二"}}]}"#,
            "[DONE]",
        ])) { captured = $0 }
        let provider = OpenAICompatProvider(config: endpoint, session: session())

        var deltas: [String] = []
        let result = try await provider.askStreaming(question, about: text, context: context) { deltas.append($0) }

        let json = try Self.body(of: XCTUnwrap(captured))
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        assertFollowUpPayload(system: messages[0]["content"], user: messages[1]["content"], stream: json["stream"] as? Bool, streaming: true)
        XCTAssertEqual(deltas, ["论点一", "论点一；论点二"], "流式追问同样逐增量回调累积正文")
        XCTAssertEqual(result.content, "论点一；论点二")
    }

    // MARK: - Anthropic Messages

    func test_anthropicAskSendsSystemTopLevelWithMaxTokens() async throws {
        var captured: URLRequest?
        stub(#"{"content":[{"type":"text","text":"划词即释义"}]}"#) { captured = $0 }
        let provider = AnthropicProvider(config: endpoint, session: session())

        let result = try await provider.ask(question, about: text, context: context)

        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test")
        let json = try Self.body(of: request)
        XCTAssertEqual(json["max_tokens"] as? Int, 512, "max_tokens 必填")
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"], "user")
        assertFollowUpPayload(system: json["system"] as? String, user: messages[0]["content"], stream: json["stream"] as? Bool)
        assertResult(result, answer: "划词即释义")
    }

    func test_anthropicAskStreamingDecodesTextDeltas() async throws {
        stub(sse([
            #"{"type":"content_block_start","content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hidden"}}"#,
            #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"划词"}}"#,
            #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"即释义"}}"#,
            #"{"type":"message_stop"}"#,
        ]))
        let provider = AnthropicProvider(config: endpoint, session: session())

        var deltas: [String] = []
        let result = try await provider.askStreaming(question, about: text, context: nil) { deltas.append($0) }

        XCTAssertEqual(deltas, ["划词", "划词即释义"], "thinking 增量不得泄漏到正文")
        assertResult(result, answer: "划词即释义")
    }

    // MARK: - OpenAI Responses

    func test_openAIResponsesAskPutsInstructionsAndInputAtTopLevel() async throws {
        var captured: URLRequest?
        stub(#"{"output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"要点：划词"}]}]}"#) { captured = $0 }
        let provider = OpenAIResponsesProvider(config: endpoint, session: session())

        let result = try await provider.ask(question, about: text, context: context)

        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        let json = try Self.body(of: request)
        XCTAssertNil(json["messages"], "Responses 协议没有 messages，system 走顶层 instructions")
        assertFollowUpPayload(system: json["instructions"] as? String, user: json["input"] as? String, stream: json["stream"] as? Bool)
        assertResult(result, answer: "要点：划词")
    }

    // MARK: - Gemini

    func test_geminiAskSendsSystemInstructionAndContents() async throws {
        var captured: URLRequest?
        stub(#"{"candidates":[{"content":{"parts":[{"text":"hidden","thought":true},{"text":"划词即释义"}]}}]}"#) { captured = $0 }
        let provider = GeminiProvider(config: endpoint, session: session())

        let result = try await provider.ask(question, about: text, context: context)

        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/models/model:generateContent", "非流式走 generateContent")
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test")
        let json = try Self.body(of: request)
        let system = try XCTUnwrap((json["systemInstruction"] as? [String: Any])?["parts"] as? [[String: String]])
        let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.count, 1)
        XCTAssertEqual(contents[0]["role"] as? String, "user")
        let parts = try XCTUnwrap(contents[0]["parts"] as? [[String: String]])
        assertFollowUpPayload(system: system.first?["text"], user: parts.first?["text"], stream: nil)
        assertResult(result, answer: "划词即释义")
    }

    /// 追问不传上下文（隐私开关关闭）：user 消息里不得出现「上下文」段落
    func test_askWithoutContextOmitsContextSection() async throws {
        var captured: URLRequest?
        stub(#"{"choices":[{"message":{"content":"ok"}}]}"#) { captured = $0 }
        _ = try await OpenAICompatProvider(config: endpoint, session: session())
            .ask(question, about: text, context: nil)

        let json = try Self.body(of: XCTUnwrap(captured))
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        let user = try XCTUnwrap(messages[1]["content"])
        XCTAssertFalse(user.contains("上下文"))
        XCTAssertFalse(user.contains(context), "未提供上下文时原文不得泄漏进请求")
    }

    // MARK: - 多轮对话历史

    private var history: [FollowUpTurn] {
        [
            FollowUpTurn(question: "第一问", answer: "第一答"),
            FollowUpTurn(question: "第二问", answer: "第二答"),
        ]
    }

    /// 默认只回传最近若干轮：再多只是线性抬 token 与延迟
    func test_historyForRequestKeepsOnlyRecentTurns() {
        let turns = (1...12).map { FollowUpTurn(question: "问\($0)", answer: "答\($0)") }
        let kept = FollowUpPrompt.historyForRequest(turns)
        XCTAssertEqual(kept.count, AppConfig.defaultFollowUpHistoryTurns)
        XCTAssertEqual(kept.first?.question, "问5")
        XCTAssertEqual(kept.last?.question, "问12")
    }

    /// 轮数可配：按传入上限取最近 N 轮；0 或负数表示每问独立、不带上文
    func test_historyForRequestRespectsConfiguredLimit() {
        let turns = (1...5).map { FollowUpTurn(question: "问\($0)", answer: "答\($0)") }
        XCTAssertEqual(FollowUpPrompt.historyForRequest(turns, limit: 3).map(\.question), ["问3", "问4", "问5"])
        XCTAssertEqual(FollowUpPrompt.historyForRequest(turns, limit: 99).count, 5, "上限大于轮数时全量回传")
        XCTAssertTrue(FollowUpPrompt.historyForRequest(turns, limit: 0).isEmpty)
        XCTAssertTrue(FollowUpPrompt.historyForRequest(turns, limit: -1).isEmpty)
    }

    /// 轮数放开后由字符预算兜底：超出预算时从最早轮次丢弃，最近轮次优先保留
    func test_historyForRequestTrimsOldestTurnsOverCharacterBudget() {
        let turns = [
            FollowUpTurn(question: "问1", answer: String(repeating: "答", count: 6_000)),
            FollowUpTurn(question: "问2", answer: String(repeating: "答", count: 6_000)),
            FollowUpTurn(question: "问3", answer: "短答"),
        ]
        let kept = FollowUpPrompt.historyForRequest(turns, limit: 10, characterBudget: 9_000)
        XCTAssertEqual(kept.map(\.question), ["问2", "问3"], "最早的一轮先被丢弃")
    }

    /// 单轮就超预算：仍保留最近一轮，否则把轮数调大反而丢掉当前语境
    func test_historyForRequestKeepsLatestTurnEvenOverBudget() {
        let turns = [FollowUpTurn(question: "问1", answer: String(repeating: "答", count: 50_000))]
        let kept = FollowUpPrompt.historyForRequest(turns, limit: 5)
        XCTAssertEqual(kept.count, 1)
    }

    /// OpenAI 兼容：历史按 user/assistant 交替插在 system 与当前问题之间，顺序原样
    func test_openAICompatibleAskReplaysHistoryTurns() async throws {
        var captured: URLRequest?
        stub(#"{"choices":[{"message":{"content":"ok"}}]}"#) { captured = $0 }
        _ = try await OpenAICompatProvider(config: endpoint, session: session())
            .ask(question, about: text, context: context, history: history)

        let messages = try XCTUnwrap(try Self.body(of: XCTUnwrap(captured))["messages"] as? [[String: String]])
        XCTAssertEqual(
            messages.map { $0["role"] ?? "" },
            ["system", "user", "assistant", "user", "assistant", "user"]
        )
        XCTAssertEqual(messages[1]["content"], "第一问")
        XCTAssertEqual(messages[2]["content"], "第一答")
        XCTAssertEqual(messages[3]["content"], "第二问")
        XCTAssertEqual(messages[4]["content"], "第二答")
        XCTAssertEqual(messages[5]["content"],
                       FollowUpPrompt.userPrompt(question: question, about: text, context: context))
    }

    /// Anthropic：历史同样交替回传，system 仍在顶层
    func test_anthropicAskReplaysHistoryTurns() async throws {
        var captured: URLRequest?
        stub(#"{"content":[{"type":"text","text":"ok"}]}"#) { captured = $0 }
        _ = try await AnthropicProvider(config: endpoint, session: session())
            .ask(question, about: text, context: nil, history: history)

        let json = try Self.body(of: XCTUnwrap(captured))
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] ?? "" }, ["user", "assistant", "user", "assistant", "user"])
        XCTAssertEqual(messages[1]["content"], "第一答")
        XCTAssertEqual(json["system"] as? String, endpoint.followUpSystemPrompt)
    }

    /// Gemini：assistant 角色叫 model，历史与当前问题合并在 contents 里
    func test_geminiAskReplaysHistoryAsUserModelTurns() async throws {
        var captured: URLRequest?
        stub(#"{"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}"#) { captured = $0 }
        _ = try await GeminiProvider(config: endpoint, session: session())
            .ask(question, about: text, context: nil, history: history)

        let json = try Self.body(of: XCTUnwrap(captured))
        let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.map { $0["role"] as? String ?? "" }, ["user", "model", "user", "model", "user"])
        let second = try XCTUnwrap(contents[1]["parts"] as? [[String: String]])
        XCTAssertEqual(second.first?["text"], "第一答")
    }

    /// Responses：有历史时 input 从字符串升为消息数组（空历史仍保持字符串，见上方用例）
    func test_openAIResponsesAskReplaysHistoryAsInputItems() async throws {
        var captured: URLRequest?
        stub(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#) { captured = $0 }
        _ = try await OpenAIResponsesProvider(config: endpoint, session: session())
            .ask(question, about: text, context: nil, history: history)

        let json = try Self.body(of: XCTUnwrap(captured))
        let input = try XCTUnwrap(json["input"] as? [[String: String]])
        XCTAssertEqual(input.map { $0["role"] ?? "" }, ["user", "assistant", "user", "assistant", "user"])
        XCTAssertEqual(input[2]["content"], "第二问")
        XCTAssertEqual(json["instructions"] as? String, endpoint.followUpSystemPrompt)
    }
}

/// 按快照装配追问 Provider：只有真正走 LLM 时才有追问能力。
@MainActor
final class FollowUpFactoryTests: XCTestCase {
    private func snapshot(
        apiProtocol: APIProtocol, baseURL: String = "https://api.example.com", model: String = "m",
        apiKey: String = "k", localDictionaryOnly: Bool = false
    ) -> QuerySnapshot {
        QuerySnapshot(
            profileID: UUID(), apiProtocol: apiProtocol, baseURL: baseURL, model: model,
            apiKey: apiKey, localDictionaryOnly: localDictionaryOnly
        )
    }

    /// 无配置 / 缺密钥走词典兜底：系统词典回答不了问题，返回 nil 让入口隐藏
    func test_makeFollowUpAskerIsNilForDictionaryFallback() {
        XCTAssertNil(ProviderFactory.makeFollowUpAsker(
            .init(profileID: nil, apiProtocol: .openAICompatible, baseURL: "", model: "", apiKey: "")
        ))
        XCTAssertNil(ProviderFactory.makeFollowUpAsker(snapshot(apiProtocol: .openAICompatible, apiKey: "")))
    }

    /// 开了「仅本地词典」：即使配置齐全也不得把选中文本发给任何供应商
    func test_makeFollowUpAskerIsNilWhenLocalDictionaryOnly() {
        XCTAssertNil(ProviderFactory.makeFollowUpAsker(snapshot(apiProtocol: .anthropic, localDictionaryOnly: true)))
    }

    /// 四种协议都要具备流式追问能力（面板按 streamsResults 二选一调用）
    func test_makeFollowUpAskerYieldsStreamingAskerPerProtocol() {
        let expectations: [(APIProtocol, (any FollowUpAsking) -> Bool)] = [
            (.openAICompatible, { $0 is OpenAICompatProvider }),
            (.openAIResponses, { $0 is OpenAIResponsesProvider }),
            (.anthropic, { $0 is AnthropicProvider }),
            (.gemini, { $0 is GeminiProvider }),
        ]
        for (apiProtocol, isExpectedType) in expectations {
            let asker = ProviderFactory.makeFollowUpAsker(snapshot(apiProtocol: apiProtocol))
            XCTAssertNotNil(asker, "\(apiProtocol.rawValue) 应可追问")
            XCTAssertTrue(asker.map(isExpectedType) ?? false, "应按协议装配对应 Provider")
            XCTAssertTrue(asker is any StreamingFollowUpAsking, "\(apiProtocol.rawValue) 应支持流式追问")
        }
    }

    // MARK: - 协议 → 追问能力表

    /// 能力表的静态判定：四种通用协议支持追问，翻译专用协议一律不支持
    func test_supportsFollowUpPerProtocol() {
        let supported: Set<APIProtocol> = [.openAICompatible, .openAIResponses, .anthropic, .gemini]
        for apiProtocol in APIProtocol.allCases {
            XCTAssertEqual(
                ProviderFactory.supportsFollowUp(apiProtocol),
                supported.contains(apiProtocol),
                "\(apiProtocol.rawValue) 的追问能力与能力表不符"
            )
        }
    }

    /// 翻译专用协议（B 站翻译）不得露出「提问」入口：它的 Provider 不实现 FollowUpAsking
    func test_translationOnlyProtocolDoesNotSupportFollowUp() {
        for apiProtocol in APIProtocol.allCases where apiProtocol.isTranslationOnly {
            XCTAssertFalse(ProviderFactory.supportsFollowUp(apiProtocol))
            XCTAssertNil(
                ProviderFactory.makeFollowUpAsker(snapshot(apiProtocol: apiProtocol)),
                "翻译专用协议装配不出追问 Provider"
            )
        }
        XCTAssertFalse(ProviderFactory.supportsFollowUp(.bilibiliTranslate))
    }

    /// 能力表与实际装配不得漂移：静态判定与 `makeFollowUpAsker` 的结果逐协议一致。
    /// 两者一旦分叉，就会出现「按钮显示了但点了没反应」。
    func test_capabilityTableMatchesAssembledProvider() {
        for apiProtocol in APIProtocol.allCases {
            let candidate = snapshot(apiProtocol: apiProtocol)
            XCTAssertEqual(
                ProviderFactory.supportsFollowUp(candidate),
                ProviderFactory.makeFollowUpAsker(candidate) != nil,
                "\(apiProtocol.rawValue) 的入口判定与实际装配不一致"
            )
        }
    }

    /// 走系统词典（usesLLM 为假）时无论协议如何都不可追问：词典回答不了问题
    func test_supportsFollowUpIsFalseWithoutLLM() {
        for apiProtocol in APIProtocol.allCases {
            XCTAssertFalse(
                ProviderFactory.supportsFollowUp(snapshot(apiProtocol: apiProtocol, apiKey: "")),
                "\(apiProtocol.rawValue) 缺密钥走词典时不得可追问"
            )
            XCTAssertFalse(
                ProviderFactory.supportsFollowUp(
                    snapshot(apiProtocol: apiProtocol, localDictionaryOnly: true)
                ),
                "\(apiProtocol.rawValue) 仅本地词典时不得可追问"
            )
        }
        XCTAssertFalse(ProviderFactory.supportsFollowUp(
            QuerySnapshot(
                profileID: nil, apiProtocol: .openAICompatible, baseURL: "", model: "", apiKey: ""
            )
        ))
    }
}
