import XCTest

@testable import ClickToKnow

/// 哔哩哔哩免费翻译接口 Provider：端点拼接、翻译专用请求体、提示词排版、鉴权头与响应解析。
///
/// 全部请求经 MockURLProtocol 拦截（不触网）；断言以「捕获到的请求体」为主要手段，
/// 因为请求体就是提示词与鉴权契约本身。MockURLProtocol 一次返回全量 SSE 报文，
/// `bytes.lines` 的逐行解析路径与真实流式一致。
@MainActor
final class BilibiliTranslateProviderTests: XCTestCase {
    /// 非流式成功响应（正文取 "ok"，只用于跑通路径的用例）
    private static let successBody = Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8)

    override func tearDown() {
        MockURLProtocol.responder = nil
        super.tearDown()
    }

    // MARK: - 工厂

    /// 构造走 MockURLProtocol 的被测 Provider
    private func makeProvider(
        baseURL: String = "https://index-translate.bilibili.com/v1",
        apiKey: String = "sk-test",
        model: String = "Index-Translate-35B-A3B",
        explanationStyle: ExplanationStyle = .translation,
        outputLanguage: OutputLanguage = .auto,
        customPrompt: String = ""
    ) -> BilibiliTranslateProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return BilibiliTranslateProvider(
            config: LLMEndpointConfig(
                baseURL: baseURL,
                apiKey: apiKey,
                model: model,
                explanationStyle: explanationStyle,
                outputLanguage: outputLanguage,
                customPrompt: customPrompt
            ),
            session: URLSession(configuration: configuration)
        )
    }

    /// 构造指定状态码的 HTTP 响应（mock responder 用）
    private func httpResponse(status: Int, url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    /// 发一次非流式请求，返回被抓取的请求体 JSON
    private func capturedBody(
        text: String = "hello",
        context: String? = nil,
        baseURL: String = "https://index-translate.bilibili.com/v1",
        apiKey: String = "sk-test",
        explanationStyle: ExplanationStyle = .translation,
        outputLanguage: OutputLanguage = .auto,
        customPrompt: String = "",
        responseBody: Data = successBody
    ) async throws -> [String: Any] {
        var body: Data?
        MockURLProtocol.responder = { request in
            body = TestHelpers.bodyData(of: request)
            return (self.httpResponse(status: 200, url: request.url!), responseBody)
        }
        _ = try await makeProvider(
            baseURL: baseURL,
            apiKey: apiKey,
            explanationStyle: explanationStyle,
            outputLanguage: outputLanguage,
            customPrompt: customPrompt
        ).interpret(text, context: context)
        let data = try XCTUnwrap(body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// 取请求体里唯一那条 user 消息的 content（提示词断言用）
    private func capturedUserContent(
        text: String = "hello",
        context: String? = nil,
        explanationStyle: ExplanationStyle = .translation,
        outputLanguage: OutputLanguage = .auto,
        customPrompt: String = ""
    ) async throws -> String {
        let json = try await capturedBody(
            text: text,
            context: context,
            explanationStyle: explanationStyle,
            outputLanguage: outputLanguage,
            customPrompt: customPrompt
        )
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first?["content"] as? String)
    }

    // MARK: - 端点

    /// baseURL 去尾斜杠后拼 /chat/completions（官方示例的端点是带 /v1 的根地址）
    func testRequestTargetsChatCompletionsEndpoint() async throws {
        var capturedURL: URL?
        MockURLProtocol.responder = { request in
            capturedURL = request.url
            return (self.httpResponse(status: 200, url: request.url!), Self.successBody)
        }
        _ = try await makeProvider(baseURL: "https://index-translate.bilibili.com/v1/")
            .interpret("hello", context: nil)

        XCTAssertEqual(
            capturedURL?.absoluteString,
            "https://index-translate.bilibili.com/v1/chat/completions",
            "端点应为 baseURL 去尾斜杠 + /chat/completions"
        )
    }

    /// 端点缺 scheme 时视为非法配置，直接抛错且不发请求（responder 保持 nil，一旦发请求会失败）
    func testMissingSchemeThrowsBadConfiguration() async {
        do {
            _ = try await makeProvider(baseURL: "index-translate.bilibili.com/v1").interpret("hello", context: nil)
            XCTFail("预期抛 badConfiguration")
        } catch let error as InterpretationError {
            guard case .badConfiguration = error else {
                return XCTFail("预期 badConfiguration，实际 \(error)")
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    // MARK: - 请求体与提示词

    /// 翻译专用参数：model / temperature 0 / max_tokens 1024 / enable_thinking false / 单条 user 消息
    func testRequestBodyUsesTranslationParameters() async throws {
        let json = try await capturedBody(text: "hello")

        XCTAssertEqual(json["model"] as? String, "Index-Translate-35B-A3B")
        XCTAssertEqual(json["temperature"] as? Int, 0)
        XCTAssertEqual(json["max_tokens"] as? Int, 1024)
        XCTAssertEqual(json["stream"] as? Bool, false)
        let templateKwargs = try XCTUnwrap(json["chat_template_kwargs"] as? [String: Any])
        XCTAssertEqual(templateKwargs["enable_thinking"] as? Bool, false, "必须显式关闭思考模式")

        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1, "该端点沿用官方「单条 user 消息」排版，不发 system 消息")
        XCTAssertEqual(messages.first?["role"] as? String, "user")
        let content = try XCTUnwrap(messages.first?["content"] as? String)
        XCTAssertTrue(content.hasSuffix("\n\nhello"), "原文应位于消息末尾，实际：\(content)")
    }

    /// 流式路径把 stream 置为 true（其余参数与非流式一致）
    func testStreamingRequestEnablesStreamFlag() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            // 必须带一个正文块：空流会被判为坏响应，请求体还没断言就抛错
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\ndata: [DONE]\n\n"
            return (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        _ = try await makeProvider().interpretStreaming("hello", context: nil) { _ in }

        let data = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
    }

    /// 输出语言跟随模板（auto）时给中英互译指令
    func testUserContentUsesAutoTranslationInstruction() async throws {
        let content = try await capturedUserContent(outputLanguage: .auto)
        XCTAssertTrue(content.contains("原文为中文则译为英语"), "实际：\(content)")
        XCTAssertTrue(content.contains("不要进行任何解释"), "实际：\(content)")
    }

    /// 显式输出语言时指令写明目标语言
    func testUserContentUsesExplicitLanguageInstruction() async throws {
        let content = try await capturedUserContent(outputLanguage: .english)
        XCTAssertTrue(content.contains("翻译为English"), "实际：\(content)")
        XCTAssertFalse(content.contains("原文为中文则译为英语"), "显式语言不应再走互译规则，实际：\(content)")
    }

    /// 自定义提示词是附加要求，不得替换翻译指令
    func testUserContentAppendsCustomPromptAfterInstruction() async throws {
        let content = try await capturedUserContent(customPrompt: "术语保留原文")
        XCTAssertTrue(content.contains("额外要求：术语保留原文"), "实际：\(content)")
        XCTAssertTrue(content.contains("请将以下文本翻译："), "翻译指令应保留，实际：\(content)")
    }

    /// 上下文块前置于指令之前，并明确「不要翻译这部分」
    func testUserContentPrefixesContextBeforeInstruction() async throws {
        let content = try await capturedUserContent(context: "在 Kubernetes 中用 helm 安装 chart")

        XCTAssertTrue(
            content.hasPrefix("上下文（仅供理解语义，不要翻译这部分）：\n\"\"\"\n"),
            "实际：\(content)"
        )
        XCTAssertTrue(content.contains("在 Kubernetes 中用 helm 安装 chart"), "实际：\(content)")

        let contextRange = try XCTUnwrap(content.range(of: "在 Kubernetes 中用 helm 安装 chart"))
        let instructionRange = try XCTUnwrap(content.range(of: "请将以下文本翻译："))
        XCTAssertLessThan(
            contextRange.lowerBound, instructionRange.lowerBound,
            "上下文必须排在指令之前，否则可能被当成待翻译内容，实际：\(content)"
        )
    }

    /// 没有上下文时不出现上下文块前缀
    func testUserContentOmitsContextBlockWhenNil() async throws {
        let content = try await capturedUserContent(context: nil)
        XCTAssertFalse(content.contains("上下文（仅供理解语义"), "实际：\(content)")
        XCTAssertTrue(content.hasPrefix("请将以下文本翻译："), "实际：\(content)")
    }

    /// 非翻译模板时退回模板系统提示词当指令（该端点只擅长翻译，至少让输出有遵循目标）
    func testNonTranslationStyleFallsBackToTemplateSystemPrompt() async throws {
        let config = LLMEndpointConfig(
            baseURL: "https://index-translate.bilibili.com/v1",
            apiKey: "sk-test",
            model: "Index-Translate-35B-A3B",
            explanationStyle: .technical
        )
        XCTAssertEqual(
            BilibiliTranslateProvider.instruction(for: config), config.systemPrompt,
            "非翻译模板下指令应等于 configured systemPrompt"
        )
        let content = try await capturedUserContent(explanationStyle: .technical)
        XCTAssertTrue(content.contains("你是技术文档领域的专家"), "实际：\(content)")
        XCTAssertFalse(content.contains("原文为中文则译为英语"), "实际：\(content)")
    }

    // MARK: - 鉴权

    /// 免费端点：空密钥不发 Authorization 头（`Bearer ` 空值会被网关判为无效凭证）
    func testRequestOmitsAuthorizationHeaderWhenKeyEmpty() async throws {
        var authorization: String?
        MockURLProtocol.responder = { request in
            authorization = request.value(forHTTPHeaderField: "Authorization")
            return (self.httpResponse(status: 200, url: request.url!), Self.successBody)
        }
        _ = try await makeProvider(apiKey: "").interpret("hello", context: nil)
        XCTAssertNil(authorization)
    }

    /// 有密钥时按 Bearer 方案发送
    func testRequestSendsBearerAuthorizationHeader() async throws {
        var authorization: String?
        MockURLProtocol.responder = { request in
            authorization = request.value(forHTTPHeaderField: "Authorization")
            return (self.httpResponse(status: 200, url: request.url!), Self.successBody)
        }
        _ = try await makeProvider(apiKey: "sk-test").interpret("hello", context: nil)
        XCTAssertEqual(authorization, "Bearer sk-test")
    }

    // MARK: - 响应解析

    /// 非流式整包：正文取自 choices[0].message.content，来源标记为 LLM
    func testNonStreamingParsesContent() async throws {
        MockURLProtocol.responder = { request in
            let body = Data(#"{"choices":[{"message":{"content":"Hello, world."}}]}"#.utf8)
            return (self.httpResponse(status: 200, url: request.url!), body)
        }
        let result = try await makeProvider().interpret("你好", context: nil)
        XCTAssertEqual(result.term, "你好")
        XCTAssertEqual(result.content, "Hello, world.")
        XCTAssertEqual(result.source, .llm)
    }

    /// 流式：多个 chunk 累积成正文，deltas 是累积串（首块只有 role 不产生增量）
    func testStreamingAccumulatesDeltas() async throws {
        let sse = """
        data: {"choices":[{"delta":{"role":"assistant"},"index":0}]}

        data: {"choices":[{"delta":{"content":"Hello"},"index":0}]}

        data: {"choices":[{"delta":{"content":", world."},"index":0}]}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }

        var deltas: [String] = []
        let result = try await makeProvider().interpretStreaming("你好", context: nil) { partial in
            deltas.append(partial)
        }

        XCTAssertEqual(result.content, "Hello, world.")
        XCTAssertEqual(result.term, "你好")
        XCTAssertEqual(result.source, .llm)
        XCTAssertEqual(deltas, ["Hello", "Hello, world."], "每次回调都是累积正文")
    }

    /// 非 2xx：抛含状态码的 server 错误（401 定位密钥问题靠它）
    func testNon200ThrowsServerErrorWithStatusInDetail() async {
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 401, url: request.url!), Data(#"{"error":{"message":"invalid key"}}"#.utf8))
        }
        do {
            _ = try await makeProvider().interpret("hello", context: nil)
            XCTFail("预期抛 server 错误")
        } catch let error as InterpretationError {
            guard case .server(let detail) = error else {
                return XCTFail("预期 server，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("401"), "实际：\(detail)")
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    /// 空 choices 视为坏响应
    func testEmptyChoicesThrowsBadResponse() async {
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(#"{"choices":[]}"#.utf8))
        }
        do {
            _ = try await makeProvider().interpret("hello", context: nil)
            XCTFail("预期抛 badResponse")
        } catch let error as InterpretationError {
            guard case .badResponse = error else {
                return XCTFail("预期 badResponse，实际 \(error)")
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    /// 空正文同样视为坏响应（模型返回空串时不能展示空弹窗）
    func testEmptyContentThrowsBadResponse() async {
        MockURLProtocol.responder = { request in
            let body = Data(#"{"choices":[{"message":{"content":""}}]}"#.utf8)
            return (self.httpResponse(status: 200, url: request.url!), body)
        }
        do {
            _ = try await makeProvider().interpret("hello", context: nil)
            XCTFail("预期抛 badResponse")
        } catch let error as InterpretationError {
            guard case .badResponse = error else {
                return XCTFail("预期 badResponse，实际 \(error)")
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    // MARK: - 连接探测

    /// ping 成功返回非负耗时；请求体是最小请求（max_tokens 16、stream false）
    func testPingSendsMinimalBodyAndReturnsLatency() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            return (self.httpResponse(status: 200, url: request.url!), Self.successBody)
        }

        let latency = try await makeProvider().ping()

        XCTAssertGreaterThanOrEqual(latency, 0)
        let data = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["max_tokens"] as? Int, 16, "ping 应使用最小 max_tokens")
        XCTAssertEqual(json["stream"] as? Bool, false)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["role"] as? String, "user")
    }

    // MARK: - 密钥不外发（端到端）

    /// 环境变量里有密钥时，经 `ProviderFactory.snapshot` 装配出的翻译请求仍不得带 Authorization：
    /// `effectiveAPIKey` 对**所有**配置返回同一把 env key，翻译专用协议必须在消费侧收口，
    /// 否则用户给其他厂商配的密钥会被发往 B 站这个第三方端点。
    func testSnapshotWithEnvironmentKeyStillOmitsAuthorization() async throws {
        let originalKey = ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"]
        setenv("CLICKTOKNOW_API_KEY", "sk-env-secret", 1)
        defer {
            if let originalKey {
                setenv("CLICKTOKNOW_API_KEY", originalKey, 1)
            } else {
                unsetenv("CLICKTOKNOW_API_KEY")
            }
        }

        let suite = TestHelpers.makeIsolatedSuite(prefix: "ctk-bilibili-env")
        defer { suite.cleanUp() }
        let config = TestHelpers.makeConfig(
            defaults: suite.defaults, secrets: TestHelpers.InMemorySecretStore()
        )
        let profile = APIProfile(
            apiProtocol: .bilibiliTranslate,
            baseURL: "https://index-translate.bilibili.com/v1",
            model: "Index-Translate-35B-A3B"
        )
        config.upsertProfile(profile)
        config.activeProfileID = profile.id
        // 前置条件：环境变量确实对所有配置生效，否则本用例什么也测不到
        XCTAssertEqual(config.effectiveAPIKey(for: profile), "sk-env-secret")

        let snapshot = ProviderFactory.snapshot(for: .translation, from: config)
        XCTAssertEqual(snapshot.apiKey, "", "翻译专用协议不得把 env key 带进快照")
        XCTAssertTrue(snapshot.usesLLM, "免费端点无密钥也必须走 LLM，不能退回词典兜底")

        var authorization: String?
        let body = Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8)
        MockURLProtocol.responder = { request in
            authorization = request.value(forHTTPHeaderField: "Authorization")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        // 按快照字段原样装配请求（ProviderFactory.make 不接受 session 注入，这里只复用快照取值）
        _ = try await BilibiliTranslateProvider(
            config: LLMEndpointConfig(
                baseURL: snapshot.baseURL, apiKey: snapshot.apiKey, model: snapshot.model,
                explanationStyle: snapshot.explanationStyle,
                outputLanguage: snapshot.outputLanguage, customPrompt: snapshot.customPrompt
            ),
            session: URLSession(configuration: configuration)
        ).interpret("hello", context: nil)

        XCTAssertNil(authorization, "发往 B 站端点的请求不得带 Authorization")
    }

    // MARK: - 输出长度上限（finish_reason == "length"）

    /// 非流式：finish_reason 为 length 时带外标志置位，且结果正文不带展示层提示
    func testNonStreamingReportsLengthLimitWithoutTouchingResult() async throws {
        MockURLProtocol.responder = { request in
            let body = Data(#"{"choices":[{"message":{"content":"Hello"},"finish_reason":"length"}]}"#.utf8)
            return (self.httpResponse(status: 200, url: request.url!), body)
        }
        let provider = makeProvider()

        let result = try await provider.interpret("你好", context: nil)

        XCTAssertTrue(provider.reachedOutputLengthLimit, "finish_reason == length 时必须置位")
        XCTAssertEqual(result.content, "Hello", "结果正文不得带提示：它会随缓存与历史一起固化")
        XCTAssertFalse(result.content.contains(AppDelegate.outputLengthLimitHint))
    }

    /// finish_reason 为 stop 或字段缺失都不算截断（老端点 / 其它协议不带这个字段）
    func testNonStreamingDoesNotReportLimitForOtherFinishReasons() async throws {
        let bodies = [
            #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#,
            #"{"choices":[{"message":{"content":"ok"}}]}"#,
        ]
        for body in bodies {
            MockURLProtocol.responder = { request in
                (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
            }
            let provider = makeProvider()
            _ = try await provider.interpret("你好", context: nil)
            XCTAssertFalse(provider.reachedOutputLengthLimit, "实际响应：\(body)")
        }
    }

    /// 流式：finish_reason 常与空 delta 一起出现在最后一帧，判空 content 时不得把它跳过
    func testStreamingCapturesLengthLimitFromEmptyDeltaChunk() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"Hello"},"index":0}]}

        data: {"choices":[{"delta":{},"finish_reason":"length"}]}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        let provider = makeProvider()

        let result = try await provider.interpretStreaming("你好", context: nil) { _ in }

        XCTAssertTrue(provider.reachedOutputLengthLimit, "收尾帧的 finish_reason 必须被捕获")
        XCTAssertEqual(result.content, "Hello")
    }

    /// 收尾帧整帧省略 delta 时（部分网关只发 finish_reason）同样要捕获
    func testStreamingCapturesLengthLimitWhenDeltaKeyMissing() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"Hi"}}]}

        data: {"choices":[{"finish_reason":"length"}]}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        let provider = makeProvider()

        let result = try await provider.interpretStreaming("你好", context: nil) { _ in }

        XCTAssertTrue(provider.reachedOutputLengthLimit, "省略 delta 的收尾帧也必须解出 finish_reason")
        XCTAssertEqual(result.content, "Hi")
    }

    /// 展示层边界：提示只在 displayBody 追加；缓存往返与结果正文（进历史的那份）都不含它
    func testLengthLimitHintStaysInDisplayLayerOnly() async throws {
        MockURLProtocol.responder = { request in
            let body = Data(#"{"choices":[{"message":{"content":"Hello"},"finish_reason":"length"}]}"#.utf8)
            return (self.httpResponse(status: 200, url: request.url!), body)
        }
        let provider = makeProvider()
        let result = try await provider.interpret("你好", context: nil)

        let displayed = AppDelegate.displayBody(
            result.content, reachedLengthLimit: provider.reachedOutputLengthLimit
        )
        XCTAssertTrue(displayed.hasSuffix(AppDelegate.outputLengthLimitHint), "展示层应在译文末尾追加提示")
        XCTAssertTrue(displayed.contains("Hello"), "译文本身不得被提示覆盖")

        // 缓存往返：存进去的是不带提示的 result，取出来仍不带（历史写入用的也是这份 result）
        let cache = InterpretationCache()
        let key = InterpretationCache.key(
            term: "你好", context: nil, source: result.source,
            baseURL: "https://index-translate.bilibili.com/v1",
            model: "Index-Translate-35B-A3B",
            apiProtocol: .bilibiliTranslate, profileID: nil,
            explanationStyle: .translation
        )
        cache.put(key, result)
        let cached = try XCTUnwrap(cache.get(key))
        XCTAssertFalse(cached.content.contains(AppDelegate.outputLengthLimitHint), "提示不得进缓存")

        // 未截断时展示正文原样返回，不追加任何东西
        XCTAssertEqual(AppDelegate.displayBody("Hello", reachedLengthLimit: false), "Hello")
    }

    /// 解码兼容：finish_reason 缺失为 nil；流式收尾帧省略 delta 也能解出（否则整帧解码失败会丢掉标志）
    func testChatCompletionDecodingToleratesMissingFinishReasonAndDelta() throws {
        let withoutReason = try JSONDecoder().decode(
            LLMProviderSupport.ChatCompletionResponse.self,
            from: Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8)
        )
        XCTAssertNil(withoutReason.choices.first?.finishReason, "字段缺失应解为 nil，不得抛错")

        let withLength = try JSONDecoder().decode(
            LLMProviderSupport.ChatCompletionResponse.self,
            from: Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"length"}]}"#.utf8)
        )
        XCTAssertEqual(withLength.choices.first?.finishReason, LLMProviderSupport.lengthFinishReason)

        let tailChunk = try JSONDecoder().decode(
            LLMProviderSupport.ChatCompletionChunk.self,
            from: Data(#"{"choices":[{"finish_reason":"length"}]}"#.utf8)
        )
        XCTAssertNil(tailChunk.choices.first?.delta)
        XCTAssertEqual(tailChunk.choices.first?.finishReason, "length")

        let plainChunk = try JSONDecoder().decode(
            LLMProviderSupport.ChatCompletionChunk.self,
            from: Data(#"{"choices":[{"delta":{"content":"Hi"}}]}"#.utf8)
        )
        XCTAssertEqual(plainChunk.choices.first?.delta?.content, "Hi")
        XCTAssertNil(plainChunk.choices.first?.finishReason)
    }
}