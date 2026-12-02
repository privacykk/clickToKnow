import Foundation

/// OpenAI Responses API（POST /responses）客户端。
/// 与 Chat Completions 的差异：instructions 是顶层字段（替代 system message），input 可直接为字符串，
/// 响应在 output[] 里按 type 分块（reasoning/message 交错），文本在 message 的 output_text 块中。
final class OpenAIResponsesProvider: StreamingInterpretationProvider, StreamingFollowUpAsking, LLMPinging {
    typealias Config = LLMEndpointConfig

    private let config: Config
    private let session: URLSession

    /// session 可注入，便于测试替换为本地 stub
    init(config: Config, session: URLSession = LLMProviderSupport.makeSession()) {
        self.config = config
        self.session = session
    }

    func interpret(_ text: String, context: String?) async throws -> Interpretation {
        let data = try await send(
            body: queryBody(
                system: config.systemPrompt,
                user: config.explanationStyle.userPrompt(term: text, context: context),
                stream: false
            ),
            timeout: nil
        )
        return Interpretation(term: text, content: try Self.content(from: data), source: .llm)
    }

    func interpretStreaming(
        _ text: String, context: String?, onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation {
        let request = try makeRequest(
            body: queryBody(
                system: config.systemPrompt,
                user: config.explanationStyle.userPrompt(term: text, context: context),
                stream: true
            ),
            timeout: nil
        )
        return try await stream(request, term: text, onDelta: onDelta)
    }

    func ask(
        _ question: String, about text: String, context: String?, history: [FollowUpTurn]
    ) async throws -> Interpretation {
        let data = try await send(
            body: queryBody(
                system: config.followUpSystemPrompt,
                user: FollowUpPrompt.userPrompt(question: question, about: text, context: context),
                history: history,
                stream: false
            ),
            timeout: nil
        )
        return Interpretation(term: question, content: try Self.content(from: data), source: .llm)
    }

    func askStreaming(
        _ question: String,
        about text: String,
        context: String?,
        history: [FollowUpTurn],
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation {
        let request = try makeRequest(
            body: queryBody(
                system: config.followUpSystemPrompt,
                user: FollowUpPrompt.userPrompt(question: question, about: text, context: context),
                history: history,
                stream: true
            ),
            timeout: nil
        )
        return try await stream(request, term: question, onDelta: onDelta)
    }

    /// 整包响应 → 清洗后的正文：output 里可能混有 reasoning 项，取第一个 message 项的第一段 output_text
    private static func content(from data: Data) throws -> String {
        let decoded: ResponsesReply
        do {
            decoded = try JSONDecoder().decode(ResponsesReply.self, from: data)
        } catch {
            throw InterpretationError.badResponse
        }
        let raw = decoded.output
            .first { $0.type == "message" }?
            .content?.first { $0.type == "output_text" }?
            .text
        guard let raw, !raw.isEmpty else {
            throw InterpretationError.badResponse
        }
        return LLMProviderSupport.stripCodeFence(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// SSE 流式请求（释义与追问共用同一套事件解码）
    private func stream(
        _ request: URLRequest, term: String, onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation {
        try await EventStream.interpret(term: term, request: request, session: session, decode: { data in
            let event = try EventStream.decodeJSON(StreamEvent.self, from: data)
            switch event.type {
            case "response.output_text.delta": return .append(event.delta ?? "")
            case "response.completed": return .done()
            case "error", "response.failed", "response.incomplete": throw InterpretationError.badResponse
            default: return .skip
            }
        }, onDelta: onDelta)
    }

    /// 对话请求体：instructions 顶层替代 system message。
    /// 有历史时 input 传消息数组（Responses 的 input item 同样接受 role + content），
    /// 空历史保持纯字符串，与既有请求形态完全一致。
    private func queryBody(
        system: String, user: String, history: [FollowUpTurn] = [], stream: Bool
    ) -> [String: Any] {
        let input: Any
        if history.isEmpty {
            input = user
        } else {
            var messages: [[String: String]] = []
            for turn in history {
                messages.append(["role": "user", "content": turn.question])
                messages.append(["role": "assistant", "content": turn.answer])
            }
            messages.append(["role": "user", "content": user])
            input = messages
        }
        return [
            "model": config.model,
            "instructions": system,
            "input": input,
            "temperature": 0.2,
            "stream": stream
        ]
    }

    /// 最小连通探测：最小输出上限压到 16（Responses 对推理模型要求 max_output_tokens ≥ 16）。
    func ping() async throws -> TimeInterval {
        let body: [String: Any] = [
            "model": config.model,
            "input": "hi",
            "max_output_tokens": 16,
            "stream": false
        ]
        let start = Date()
        _ = try await send(body: body, timeout: 15) // 测试不应久等：15s < session 的 20s
        return Date().timeIntervalSince(start)
    }

    /// 发送请求并做过错归类；timeout 传 nil 用 session 默认（20s），ping 显式压到 15s
    private func makeRequest(body: [String: Any], timeout: TimeInterval?) throws -> URLRequest {
        guard let url = responsesURL else {
            throw InterpretationError.badConfiguration
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func send(body: [String: Any], timeout: TimeInterval?) async throws -> Data {
        let request = try makeRequest(body: body, timeout: timeout)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw LLMProviderSupport.networkError(
                urlError, timeoutSeconds: Int(timeout ?? 20)
            )
        }

        guard let http = response as? HTTPURLResponse else {
            throw InterpretationError.badResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw LLMProviderSupport.serverError(status: http.statusCode, data: data)
        }
        return data
    }

    private struct StreamEvent: Decodable {
        let type: String
        let delta: String?
    }

    /// 端点拼接：剥尾部斜杠后追加 /responses；无 scheme 视为非法配置
    private var responsesURL: URL? {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard base.hasPrefix("http://") || base.hasPrefix("https://") else { return nil }
        return URL(string: base + "/responses")
    }

    /// Responses 响应模型：output[] 按 type 分块，正文取 message 项的 output_text
    private struct ResponsesReply: Decodable {
        struct Item: Decodable {
            struct Content: Decodable {
                let type: String
                let text: String?
            }
            let type: String
            let content: [Content]?
        }
        let output: [Item]
    }
}
