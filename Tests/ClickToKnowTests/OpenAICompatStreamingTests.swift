import XCTest

@testable import ClickToKnow

/// OpenAI 兼容 Provider 的 SSE 流式解析与上下文传递。
/// MockURLProtocol 一次返回全量 SSE 报文，bytes.lines 逐行解析路径与真实流式一致。
@MainActor
final class OpenAICompatStreamingTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.responder = nil
        super.tearDown()
    }

    /// 构造走 MockURLProtocol 的被测 Provider
    private func makeProvider() -> OpenAICompatProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return OpenAICompatProvider(
            config: .init(baseURL: "https://api.deepseek.com", apiKey: "sk-test", model: "deepseek-chat"),
            session: URLSession(configuration: configuration)
        )
    }

    /// 构造指定状态码的 HTTP 响应（mock responder 用）
    private func httpResponse(status: Int, url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    func testStreamingAccumulatesDeltas() async throws {
        let sse = """
        data: {"choices":[{"delta":{"role":"assistant"},"index":0}]}

        data: {"choices":[{"delta":{"content":"**音标**"},"index":0}]}

        data: {"choices":[{"delta":{"content":"：/helm/"},"index":0}]}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }

        var deltas: [String] = []
        let result = try await makeProvider().interpretStreaming("helm", context: nil) { partial in
            deltas.append(partial)
        }
        XCTAssertEqual(result.content, "**音标**：/helm/")
        // 首个 chunk 只有 role 无 content，不应产生 delta；之后每次回调都是累积正文
        XCTAssertEqual(deltas, ["**音标**", "**音标**：/helm/"])
    }

    func testStreamingRequestEnablesStreamAndCarriesContext() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n"
            return (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        _ = try await makeProvider().interpretStreaming("helm", context: "在 Kubernetes 中用 helm 安装 chart") { _ in }

        let body = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        let userMessage = try XCTUnwrap(messages.last?["content"])
        XCTAssertTrue(userMessage.contains("\"helm\""), "实际：\(userMessage)")
        XCTAssertTrue(userMessage.contains("在 Kubernetes 中用 helm 安装 chart"), "实际：\(userMessage)")
    }

    /// 流式路径的非 2xx：收集错误响应体，抛出含状态码与片段的 server 错误（401 定位密钥问题靠它）
    func testStreamingNon200ThrowsServerError() async throws {
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 401, url: request.url!), Data(#"{"error":{"message":"invalid key"}}"#.utf8))
        }
        do {
            _ = try await makeProvider().interpretStreaming("helm", context: nil) { _ in }
            XCTFail("预期抛 server 错误")
        } catch let error as InterpretationError {
            guard case .server(let detail) = error else {
                return XCTFail("预期 server，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("401"), "实际：\(detail)")
            XCTAssertTrue(detail.contains("invalid key"), "实际：\(detail)")
        }
    }

    /// SSE 里出现 `{"error":…}` 帧：必须抛出带服务端 message 的 server 错误，
    /// 而不是让 error 帧被静默跳过、最终退化成空 badResponse
    func testStreamingErrorFrameThrowsServerMessage() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"部分正文"},"index":0}]}

        data: {"error":{"type":"rate_limit_error","code":"429","message":"rate limit exceeded"}}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        do {
            _ = try await makeProvider().interpretStreaming("helm", context: nil) { _ in }
            XCTFail("预期抛 server 错误")
        } catch let error as InterpretationError {
            guard case .server(let detail) = error else {
                return XCTFail("预期 server，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("rate limit exceeded"), "实际：\(detail)")
            XCTAssertTrue(detail.contains("rate_limit_error"), "实际：\(detail)")
            // 日志分类只落固定标记，不得把服务端正文带进日志
            XCTAssertEqual(error.logCategory, "server(status=error)")
        }
    }

    /// 正常流不受影响：正文里恰好出现 error 字样、或帧里带 `"error": null`，都不得被误判成错误帧
    func testStreamingFramesMentioningErrorStayNormal() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"error 这个字段"},"index":0}],"error":null}

        data: {"choices":[{"delta":{"content":"不是报错"},"index":0}]}

        data: [DONE]

        """
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        let result = try await makeProvider().interpretStreaming("helm", context: nil) { _ in }
        XCTAssertEqual(result.content, "error 这个字段不是报错")
    }

    /// 错误帧摘要必须过脱敏：凭证打码 + 限长，密钥不得随文案进弹窗
    func testStreamingErrorFrameRedactsSecretsAndBoundsLength() async throws {
        let message = "Incorrect API key provided: sk-live-abcdef1234567890 " + String(repeating: "余额不足 ", count: 60)
        let sse = "data: {\"error\":{\"message\":\"\(message)\"}}\n\ndata: [DONE]\n\n"
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
        }
        do {
            _ = try await makeProvider().interpretStreaming("helm", context: nil) { _ in }
            XCTFail("预期抛 server 错误")
        } catch let error as InterpretationError {
            guard case .server(let detail) = error else {
                return XCTFail("预期 server，实际 \(error)")
            }
            XCTAssertFalse(detail.contains("sk-live-abcdef1234567890"), "密钥不得出现在文案里：\(detail)")
            XCTAssertTrue(detail.contains("***"), "实际：\(detail)")
            XCTAssertTrue(detail.hasSuffix("…"), "超长必须限长：\(detail)")
            XCTAssertLessThanOrEqual(
                detail.count,
                "流式响应 error ".count + LLMProviderSupport.serverDetailLimit + 1
            )
        }
    }

    /// 非流式整包路径同样携带上下文
    func testInterpretCarriesContext() async throws {
        var capturedBody: Data?
        MockURLProtocol.responder = { request in
            capturedBody = TestHelpers.bodyData(of: request)
            let body = #"{"choices":[{"message":{"content":"ok"}}]}"#
            return (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
        }
        _ = try await makeProvider().interpret("helm", context: "容器编排段落")
        let body = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, false)
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertTrue(messages.last?["content"]?.contains("容器编排段落") == true)
    }

    /// 空流（无任何 delta）视为坏响应
    func testStreamingEmptyThrowsBadResponse() async {
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: 200, url: request.url!), Data("data: [DONE]\n\n".utf8))
        }
        do {
            _ = try await makeProvider().interpretStreaming("helm", context: nil) { _ in }
            XCTFail("预期抛 badResponse")
        } catch let error as InterpretationError {
            guard case .badResponse = error else {
                return XCTFail("预期 badResponse，实际 \(error)")
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    // MARK: - finish_reason 类型容错

    /// 非流式：非标 OpenAI 兼容端点把 `finish_reason` 写成数字 / 数组 / 对象时，仍必须正常拿到正文。
    /// 该字段只影响「是否提示被截断」，类型不匹配不得把整包拖成 badResponse（改动前这些响应是成功的）。
    func testInterpretToleratesNonStringFinishReason() async throws {
        for reason in ["0", #"["stop"]"#, #"{"type":"stop"}"#] {
            MockURLProtocol.responder = { request in
                let body = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"# + reason + "}]}"
                return (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
            }
            let result = try await makeProvider().interpret("helm", context: nil)
            XCTAssertEqual(result.content, "ok", "实际 finish_reason：\(reason)")
        }
    }

    /// 流式：整帧解码走 `try?`，`finish_reason` 类型不匹配一旦抛错就会连正文一起被跳过，
    /// 最终退化成空 badResponse——非标端点必须仍能拿到完整正文与增量回调。
    func testStreamingToleratesNonStringFinishReason() async throws {
        for reason in ["0", #"["stop"]"#, #"{"type":"stop"}"#] {
            let sse = """
            data: {"choices":[{"delta":{"content":"Hel"},"finish_reason":\(reason)}]}

            data: {"choices":[{"delta":{"content":"lo"},"finish_reason":\(reason)}]}

            data: [DONE]

            """
            MockURLProtocol.responder = { request in
                (self.httpResponse(status: 200, url: request.url!), Data(sse.utf8))
            }
            var deltas: [String] = []
            let result = try await makeProvider().interpretStreaming("helm", context: nil) { partial in
                deltas.append(partial)
            }
            XCTAssertEqual(result.content, "Hello", "实际 finish_reason：\(reason)")
            XCTAssertEqual(deltas, ["Hel", "Hello"], "实际 finish_reason：\(reason)")
        }
    }
}
