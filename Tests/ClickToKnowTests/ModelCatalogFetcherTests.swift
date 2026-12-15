import XCTest

@testable import ClickToKnow

/// 模型目录拉取：四种协议的路径 / 鉴权头 / 响应解析；不发真实网络请求。
final class ModelCatalogFetcherTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.responder = nil
        super.tearDown()
    }

    /// 构造走 MockURLProtocol 的被测 Fetcher
    private func makeFetcher() -> ModelCatalogFetcher {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return ModelCatalogFetcher(session: URLSession(configuration: configuration))
    }

    /// 构造指定状态码的 HTTP 响应（mock responder 用）
    private func httpResponse(status: Int, url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    /// 设置 mock 响应体与状态码（默认 200）
    private func respond(_ body: String, status: Int = 200) {
        MockURLProtocol.responder = { request in
            (self.httpResponse(status: status, url: request.url!), Data(body.utf8))
        }
    }

    func testOpenAICompatibleParsesDataIDs() async throws {
        respond(#"{"data":[{"id":"deepseek-chat"},{"id":"deepseek-reasoner"}]}"#)
        let models = try await makeFetcher().fetch(
            baseURL: "https://api.deepseek.com", apiKey: "sk", apiProtocol: .openAICompatible
        )
        XCTAssertEqual(models, ["deepseek-chat", "deepseek-reasoner"])
    }

    func testAnthropicHitsV1ModelsWithAnthropicHeaders() async throws {
        var captured: URLRequest?
        MockURLProtocol.responder = { request in
            captured = request
            let body = #"{"data":[{"id":"claude-haiku-4-5"}]}"#
            return (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
        }
        let models = try await makeFetcher().fetch(
            baseURL: "https://api.anthropic.com", apiKey: "sk-ant", apiProtocol: .anthropic
        )
        XCTAssertEqual(models, ["claude-haiku-4-5"])
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "sk-ant")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
    }

    /// Gemini：去掉 models/ 前缀，且过滤不支持 generateContent 的模型（如嵌入模型）
    func testGeminiStripsPrefixAndFiltersNonGenerativeModels() async throws {
        respond(#"""
        {"models":[
          {"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]},
          {"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]},
          {"name":"models/gemini-2.5-pro","supportedGenerationMethods":["generateContent"]}
        ]}
        """#)
        let models = try await makeFetcher().fetch(
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "gkey", apiProtocol: .gemini
        )
        XCTAssertEqual(models, ["gemini-2.5-flash", "gemini-2.5-pro"])
    }

    func testResultsAreSortedAndDeduplicated() async throws {
        respond(#"{"data":[{"id":"b-model"},{"id":"a-model"},{"id":"b-model"}]}"#)
        let models = try await makeFetcher().fetch(
            baseURL: "https://api.example.com/v1", apiKey: "sk", apiProtocol: .openAICompatible
        )
        XCTAssertEqual(models, ["a-model", "b-model"])
    }

    func testInvalidBaseURLFailsAsBadConfiguration() async {
        do {
            _ = try await makeFetcher().fetch(
                baseURL: "ftp://bad", apiKey: "sk", apiProtocol: .openAICompatible
            )
            XCTFail("预期抛 badConfiguration")
        } catch let error as InterpretationError {
            guard case .badConfiguration = error else {
                return XCTFail("预期 badConfiguration，实际 \(error)")
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    func testUnauthorizedPropagatesServerError() async {
        respond(#"{"error":{"message":"invalid key"}}"#, status: 401)
        do {
            _ = try await makeFetcher().fetch(
                baseURL: "https://api.example.com/v1", apiKey: "bad", apiProtocol: .openAICompatible
            )
            XCTFail("预期抛 server 错误")
        } catch let error as InterpretationError {
            guard case .server(let detail) = error else {
                return XCTFail("预期 server 错误，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("401"), "实际文案：\(detail)")
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)")
        }
    }

    /// 粘贴密钥混入换行时：CFNetwork 会静默丢弃含换行的 Authorization 头（表现为「没传 key」），
    /// fetch 必须先清洗再构造鉴权头
    func testAPIKeyWithNewlineIsSanitized() async throws {
        var captured: URLRequest?
        MockURLProtocol.responder = { request in
            captured = request
            let body = #"{"data":[{"id":"m1"}]}"#
            return (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
        }
        _ = try await makeFetcher().fetch(
            baseURL: "https://litellm.example.com", apiKey: "sk-ab\ncd\n", apiProtocol: .openAIResponses
        )
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-abcd")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")?.first(where: { $0.isNewline }))
    }

    // MARK: - 非法 Base URL（不崩、不发请求）

    /// 断言非法 baseURL 抛 badConfiguration，且一个请求都没发出去
    private func assertRejectsBaseURL(
        _ baseURL: String,
        apiProtocol: APIProtocol = .openAICompatible,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var requested = false
        MockURLProtocol.responder = { request in
            requested = true
            return (self.httpResponse(status: 200, url: request.url!), Data(#"{"data":[{"id":"m"}]}"#.utf8))
        }
        do {
            _ = try await makeFetcher().fetch(baseURL: baseURL, apiKey: "sk", apiProtocol: apiProtocol)
            XCTFail("预期抛 badConfiguration", file: file, line: line)
        } catch let error as InterpretationError {
            guard case .badConfiguration = error else {
                return XCTFail("预期 badConfiguration，实际 \(error)", file: file, line: line)
            }
        } catch {
            XCTFail("预期 InterpretationError，实际 \(error)", file: file, line: line)
        }
        XCTAssertFalse(requested, "非法地址必须在发请求之前被拒绝：\(baseURL)", file: file, line: line)
    }

    /// 地址中间夹空格：`URL(string:)` 的容忍度随 Foundation 版本而变（老版本返回 nil、
    /// 强制解包即崩；新版本静默百分号编码、请求被发往被改写的地址），两种都必须先拒绝
    func testBaseURLWithInnerSpaceFailsAsBadConfiguration() async {
        await assertRejectsBaseURL("https://api.example.com/my api")
    }

    /// 非 ASCII 地址（中文域名 / 中文路径）同理：不得崩溃，也不得被静默改写后发出去
    func testBaseURLWithNonASCIIFailsAsBadConfiguration() async {
        await assertRejectsBaseURL("https://api.例子.com")
        await assertRejectsBaseURL("https://api.example.com/模型")
    }

    /// 合法地址仍按协议拼路径：Anthropic 补 /v1，其余一律 /models（不做「智能补 /v1」）
    func testValidBaseURLKeepsProtocolSpecificModelsPath() async throws {
        let cases: [(apiProtocol: APIProtocol, expectedPath: String, body: String)] = [
            (.anthropic, "/v1/models", #"{"data":[{"id":"m"}]}"#),
            (.openAICompatible, "/models", #"{"data":[{"id":"m"}]}"#),
            (.openAIResponses, "/models", #"{"data":[{"id":"m"}]}"#),
            (.bilibiliTranslate, "/models", #"{"data":[{"id":"m"}]}"#),
            (.gemini, "/models", #"{"models":[{"name":"models/m"}]}"#),
        ]
        for (apiProtocol, expectedPath, body) in cases {
            var captured: URLRequest?
            MockURLProtocol.responder = { request in
                captured = request
                return (self.httpResponse(status: 200, url: request.url!), Data(body.utf8))
            }
            _ = try await makeFetcher().fetch(
                baseURL: "https://api.example.com", apiKey: "sk", apiProtocol: apiProtocol
            )
            let request = try XCTUnwrap(captured, "\(apiProtocol) 未发出请求")
            XCTAssertEqual(request.url?.path, expectedPath, "\(apiProtocol) 的模型列表路径不对")
        }
    }

    /// 翻译专用协议（免费端点）一律不发 Authorization：调用方传进来的密钥
    /// （可能是环境变量里给其他厂商配的那把）不得被带到第三方端点
    func testTranslationOnlyProtocolNeverSendsAuthorization() async throws {
        var captured: URLRequest?
        MockURLProtocol.responder = { request in
            captured = request
            return (self.httpResponse(status: 200, url: request.url!), Data(#"{"data":[{"id":"m"}]}"#.utf8))
        }
        _ = try await makeFetcher().fetch(
            baseURL: "https://index-translate.bilibili.com/v1",
            apiKey: "sk-env-secret",
            apiProtocol: .bilibiliTranslate
        )
        let request = try XCTUnwrap(captured)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "免费端点不得带 Authorization")
    }
}
