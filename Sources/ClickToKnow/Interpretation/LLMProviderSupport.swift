import Foundation

/// 各协议 Provider 共用的支撑件：session 工厂、网络错误翻译、系统提示词、响应清洗。
enum LLMProviderSupport {
    /// 全进程共享的 session：各 Provider / Fetcher 的 `session:` 默认参数都拿它。
    ///
    /// 每次查询新建 session 意味着每次都要重做 TCP + TLS 握手；划词是「高频、短请求」场景，
    /// 握手开销比请求本身还显眼，只有共享 session 才能让连接（HTTP/2 多路复用）真正复用起来。
    /// 仍用 ephemeral 配置而不是 `URLSession.shared`：后者默认超时 60s，
    /// 卡住时悬浮窗会长时间无响应；这里把请求超时压到 20s、资源超时压到 45s。
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        return URLSession(configuration: configuration)
    }()

    /// 兼容既有调用点（6 处 Provider / Fetcher 的默认参数）：现在返回共享 session，签名与调用点都不用改；
    /// 测试仍可经各自的 `init(session:)` 注入自定义 session（挂 `MockURLProtocol` 的那个不受影响）。
    static func makeSession() -> URLSession { shared }

    /// 密钥清洗：剥掉全部空白字符（含换行/Tab）。URLRequest 的 header 值一旦含换行，
    /// CFNetwork 会静默丢弃整个 Authorization 头（服务器侧表现为「没传 key」的 401），
    /// 粘贴密钥时混入的换行必须在构造鉴权头前拦下。API key 本不含合法空白，全剥最稳。
    static func sanitizedAPIKey(_ key: String) -> String {
        key.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    /// 把 URLError 翻译成人能看懂的话；timeoutSeconds 与调用方请求超时一致（ping 为 15s，interpret 为 20s）
    static func networkHint(_ error: URLError, timeoutSeconds: Int = 20) -> String {
        switch error.code {
        case .timedOut: return "请求超时（\(timeoutSeconds)s），请检查网络或稍后重试"
        case .cannotFindHost: return "找不到主机，请检查 Base URL"
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
            return "无法连接服务，请检查网络或 Base URL"
        default: return error.localizedDescription
        }
    }

    /// 网络错误归类（各 Provider 共用）：请求被取消时（关闭弹窗 / 被新查询取代）
    /// URLSession 抛的是 `URLError(.cancelled)` 而非 `CancellationError`，直接归类成服务错误
    /// 会让「关闭弹窗」退化成一次「查询失败」并重新弹窗。这里统一还原成取消语义。
    static func networkError(_ error: URLError, timeoutSeconds: Int = 20) -> Error {
        if error.code == .cancelled { return CancellationError() }
        return InterpretationError.server(networkHint(error, timeoutSeconds: timeoutSeconds))
    }

    /// 端点主机标识（scheme://host:port，小写）。密钥是按端点授权给出去的，
    /// 表单里把 Base URL 改到另一台主机后，已存密钥不应再被自动沿用。
    static func endpointHost(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed), let host = url.host?.lowercased(), !host.isEmpty else {
            return ""
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    static func sameEndpointHost(_ firstURL: String, _ secondURL: String) -> Bool {
        let firstHost = endpointHost(firstURL)
        return !firstHost.isEmpty && firstHost == endpointHost(secondURL)
    }

    /// 非 2xx 时给出**可展示的错误摘要**：只保留状态码与白名单字段，不透传原始正文。
    ///
    /// 正文直接进 UI / 日志是明确的泄漏面：第三方代理常在错误体里回显请求内容、
    /// Authorization 头或整段输入；按字节截断还会切出半个 UTF-8 字符（显示成替换符）。
    static func serverError(status: Int, data: Data) -> InterpretationError {
        .server(serverDetail(status: status, data: data))
    }

    /// 错误摘要最大字符数（按 Character，不按字节）
    static let serverDetailLimit = 120

    /// 构造「HTTP 状态码 + 清洗后摘要」的详情串
    static func serverDetail(status: Int, data: Data, limit: Int = serverDetailLimit) -> String {
        // 只解开头一段：错误体动辄整页 HTML，没必要全解；解不出的部分随后被清洗掉
        let body = String(decoding: data.prefix(8 * 1024), as: UTF8.self)
        let extracted = extractedMessage(from: body) ?? body
        let cleaned = sanitizeDetail(extracted, limit: limit)
        return cleaned.isEmpty ? "HTTP \(status)" : "HTTP \(status) \(cleaned)"
    }

    /// 探测 SSE `data:` 帧是否携带服务端错误载荷（`{"error": …}`），命中则给出可展示的摘要。
    ///
    /// SSE 的错误帧没有 HTTP 状态码可报（流本身已是 2xx），也没有 `choices` 字段——
    /// 交给增量块解码器只会被 `try?` 静默跳过，最终退化成空 `badResponse`，用户看不到服务端到底报了什么。
    /// 因此单独探测 error 对象，摘要复用同一套脱敏流程（打码凭证、去标签、限长）。
    /// 返回 nil 表示这不是错误帧，调用方继续原有解析。
    static func streamErrorDetail(from payload: String, limit: Int = serverDetailLimit) -> String? {
        // 字面量快筛：正常增量帧几乎不会带 "error" 字样，避免每帧都多解一次 JSON；
        // 快筛命中后仍以结构化判定为准，正文里恰好提到 error 的帧不会被误判
        guard payload.contains("\"error\""),
              let data = payload.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any],
              carriesErrorPayload(object) else { return nil }
        // 拿不到结构化字段时退回整帧文本（与 serverDetail 口径一致），随后照样过脱敏
        let extracted = extractedMessage(from: payload) ?? payload
        let cleaned = sanitizeDetail(extracted, limit: limit)
        // 固定两段前缀：`InterpretationError.logCategory` 取 detail 的**第二个词**当 status
        // （见 Interpretation/InterpretationProvider.swift 的 `logCategory`）。这里必须保持
        // 「<固定标记> <可变正文>」两段结构：日志只落固定标记、不落服务端正文，
        // 一旦把前缀改短/改长，类别就会退化成 `server(status=流式响应)` 这类无信息值。
        return cleaned.isEmpty ? "流式响应 error 无详情" : "流式响应 error \(cleaned)"
    }

    /// 只认「非空 error 对象 / 非空 error 字符串」：`{"error": null}`、`{"error": {}}` 出现在正常流里
    /// 不能误判成服务端报错，否则一次正常查询会被当成失败。
    private static func carriesErrorPayload(_ object: [String: Any]) -> Bool {
        if let error = object["error"] as? [String: Any] { return !error.isEmpty }
        if let error = object["error"] as? String { return !error.isEmpty }
        return false
    }

    /// 从错误响应体里挑可定位问题的结构化字段（OpenAI / Anthropic 风格的 error.message 等）。
    /// 拿不到结构化字段时返回 nil，由调用方退回纯文本清洗。
    static func extractedMessage(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any] else { return nil }

        var parts: [String] = []
        if let error = object["error"] as? [String: Any] {
            for key in ["type", "code", "message"] {
                if let value = error[key] as? String, !value.isEmpty { parts.append(value) }
            }
        } else if let error = object["error"] as? String, !error.isEmpty {
            parts.append(error)
        }
        for key in ["message", "msg", "error_description", "detail"] {
            if let value = object[key] as? String, !value.isEmpty { parts.append(value) }
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " / ")
    }

    /// 清洗错误摘要：去控制字符与替换符 → 打码凭证 → 压空白 → 按字符截断
    static func sanitizeDetail(_ text: String, limit: Int) -> String {
        var stripped = ""
        for scalar in text.unicodeScalars {
            if scalar == "\u{FFFD}" { continue } // 容错解码残留的替换符不展示
            if CharacterSet.controlCharacters.contains(scalar) {
                if scalar == "\n" || scalar == "\r" || scalar == "\t" { stripped.append(" ") }
                continue
            }
            stripped.unicodeScalars.append(scalar)
        }
        // 错误页常是整页 HTML：标签留着只会污染提示（NSTextView 不走 HTML 渲染，但没必要展示）
        let detagged = strippingTags(from: redactingSecrets(in: stripped))
        let collapsed = detagged
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// 去掉 HTML/XML 标签（限长匹配，避免病态输入上爆栈）
    private static let tagPattern = try! NSRegularExpression(pattern: "<[^>]{0,2000}>")

    /// 剥离标签，替换为空格以免相邻文字粘连
    static func strippingTags(from text: String) -> String {
        tagPattern.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: " "
        )
    }

    /// 凭证打码：密钥前缀、Bearer 头、超长无分隔串
    private static let secretPatterns: [NSRegularExpression] = [
        // sk-xxx / ghp_xxx / xoxb-xxx 之类
        try! NSRegularExpression(pattern: "(?i)\\b(sk|pk|ghp|gho|ghs|xoxb|xoxp)[-_][A-Za-z0-9_\\-]{6,}"),
        // Authorization: Bearer xxx
        try! NSRegularExpression(pattern: "(?i)\\bbearer\\s+[A-Za-z0-9._\\-]{6,}"),
        // 任意 32 字符以上的无分隔串（Base64 / hex 凭证）
        try! NSRegularExpression(pattern: "\\b[A-Za-z0-9_\\-]{32,}\\b"),
    ]

    /// 把疑似凭证替换成 `***`（宁可多打码，也不让错误体把密钥带进 UI 或日志）
    static func redactingSecrets(in text: String) -> String {
        var result = text
        for pattern in secretPatterns {
            result = pattern.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "***"
            )
        }
        return result
    }

    /// 兜底：模型偶尔无视指令仍包一层 ```markdown 围栏，剥掉以免显示噪音。
    static func stripCodeFence(_ text: String) -> String {
        guard text.hasPrefix("```") else { return text }
        var result = text.dropFirst(3)
        if let newline = result.firstIndex(of: "\n") {
            result = result[result.index(after: newline)...]
        }
        if result.hasSuffix("```") {
            result = result.dropLast(3)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 用户消息：词条 + 可选的选区前后文（AX 直读路径提供）。
    /// 上下文是领域判断的关键素材——「helm」出现在 K8s 段落里应判为包管理器而非"舵"。
    static func userPrompt(term: String, context: String?) -> String {
        var prompt = "请解释这个词：\"\(term)\""
        if let context, !context.isEmpty {
            prompt += "\n\n上下文（选区前后文，据此判断该词的技术领域）：\n\"\"\"\n\(context)\n\"\"\""
        }
        return prompt
    }

    /// 系统提示词：约束输出字段（音标/拼音、领域、含义、相关术语）、
    /// 逐字段篇幅与风格；各协议 Provider 直接复用，保证不同供应商行为一致。
    /// v3：合并旧「含义 / 一句话解释」为单字段（二者语义重复、占全文近半篇幅）；
    /// 中文仅多音字/生僻字给拼音（全量拼音价值低且易幻觉）；逐字段限长比单一总量上限更可控。
    static let systemPrompt = """
    你是技术文档领域的专家。用户正在阅读技术文章/网页，遇到陌生词汇时选中它来问你。
    用 Markdown 简洁回答，字段与篇幅如下：
    - **音标/拼音**：英文单词（含缩写）给 IPA 音标（如 /hɛlm/）；中文词条仅含多音字或生僻字时给拼音，否则省略本行
    - **领域**：所属技术领域（如 Kubernetes/云原生、前端、数据库、算法、网络等），不超过 15 字
    - **含义**：优先给领域术语义，而非字面义（例如 helm 在容器语境是 Kubernetes 的包管理器，不是"舵"）；用 1-2 句把解释说完，不超过 60 字，不再另给"一句话解释"
    - **相关术语**：0-2 个；没有则省略本行
    全文控制在 150 字以内，直接回答，不要寒暄，不要重复用户输入，不要用代码围栏包裹。
    """

    // MARK: - OpenAI 兼容 chat/completions 的共享收发

    /// 响应里表示「输出被 max_tokens 截断」的 finish_reason 取值。
    /// 只有它才需要在展示层提示「可能不完整」；`stop` / `content_filter` 等一律不算。
    static let lengthFinishReason = "length"

    /// 一次 chat/completions 收发的结果：正文 + 是否触及输出长度上限。
    ///
    /// 截断标志刻意走**带外通道**而不是塞进 `Interpretation`：结果一旦带上它就会随内存缓存与历史
    /// 一起固化，下次复用旧结果时仍提示「被截断」与事实不符；这里只把它交给展示层决定加不加提示。
    struct ChatContent {
        let content: String
        /// 响应 `finish_reason == "length"`：输出被长度上限截断，正文可能不完整
        let reachedLengthLimit: Bool
    }

    /// 非流式响应：正文在 choices[0].message.content
    struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String }
            let message: Message
            /// 结束原因（可选）：老端点 / 其它协议不带这个字段时解码为 nil，不影响既有解析
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }

            /// 手写解码：`message` 仍严格解码（缺了就是坏响应），
            /// `finish_reason` 容错——非标 OpenAI 兼容端点会把它写成数字 / 数组 / 对象
            /// （`0` / `["stop"]` / `{"type":"stop"}`），合成 init 的 `decodeIfPresent(String.self)`
            /// 会抛 typeMismatch，把一个只影响「是否提示被截断」的字段升级成整包 badResponse
            /// （改动前这类响应是能正常拿到正文的）。类型不匹配一律按「无 finish_reason」处理。
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                message = try container.decode(Message.self, forKey: .message)
                finishReason = try? container.decodeIfPresent(String.self, forKey: .finishReason)
            }
        }
        let choices: [Choice]
    }

    /// SSE 增量块：正文在 choices[0].delta.content（首块只带 role，content 为 nil）
    struct ChatCompletionChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            /// delta 可选：收尾帧常只带 `finish_reason` 而完全省略 delta，
            /// 缺了它整帧就解不出来，截断标志会跟着丢
            let delta: Delta?
            /// 结束原因（可选）：常与空 delta 一起出现在最后一帧
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }

            /// 手写解码：`delta` 仍按原样解码（可选字段，缺了不算错），`finish_reason` 容错。
            /// 流式路径对整帧用 `try?`，一旦这里抛 typeMismatch 整帧会被静默跳过——
            /// 正文与截断标志一起丢，最终退化成空 badResponse；字段类型不匹配不该有这种后果。
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                delta = try container.decodeIfPresent(Delta.self, forKey: .delta)
                finishReason = try? container.decodeIfPresent(String.self, forKey: .finishReason)
            }
        }
        let choices: [Choice]
    }

    /// 发起 chat/completions 非流式请求并取回正文。
    /// 所有 OpenAI 兼容类协议（含哔哩哔哩翻译）共用，错误归类与「空正文即坏响应」口径一致。
    static func fetchChatContent(
        _ request: URLRequest, session: URLSession, timeoutSeconds: Int = 20
    ) async throws -> String {
        try await fetchChatResult(request, session: session, timeoutSeconds: timeoutSeconds).content
    }

    /// 非流式请求的完整结果（正文 + 截断标志）。
    /// `fetchChatContent` 只是它的薄封装：既有调用点的 `String` 签名与语义保持不变。
    static func fetchChatResult(
        _ request: URLRequest, session: URLSession, timeoutSeconds: Int = 20
    ) async throws -> ChatContent {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw networkError(urlError, timeoutSeconds: timeoutSeconds)
        }
        guard let http = response as? HTTPURLResponse else {
            throw InterpretationError.badResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw serverError(status: http.statusCode, data: data)
        }
        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw InterpretationError.badResponse
        }
        guard let choice = decoded.choices.first, !choice.message.content.isEmpty else {
            throw InterpretationError.badResponse
        }
        return ChatContent(
            content: choice.message.content,
            reachedLengthLimit: choice.finishReason == lengthFinishReason
        )
    }

    /// 发起 chat/completions SSE 请求：逐行解析 `data: {...}`，返回累积正文。
    /// 每个增量经 onDelta 回调一次（累积正文，不是单片增量）；取消时 URLSession 抛 CancellationError/取消类 URLError。
    static func streamChatContent(
        _ request: URLRequest, session: URLSession,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        try await streamChatResult(request, session: session, onDelta: onDelta).content
    }

    /// 流式请求的完整结果（累积正文 + 截断标志）。
    /// `streamChatContent` 只是它的薄封装：既有调用点的 `String` 签名与语义保持不变。
    static func streamChatResult(
        _ request: URLRequest, session: URLSession,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> ChatContent {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let urlError as URLError {
            throw networkError(urlError)
        }

        guard let http = response as? HTTPURLResponse else {
            throw InterpretationError.badResponse
        }
        guard (200...299).contains(http.statusCode) else {
            // 非 2xx 时收集错误响应体：状态码 + 片段是定位 401/404 的关键
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte) }
            throw serverError(status: http.statusCode, data: errorData)
        }

        var accumulated = ""
        var reachedLengthLimit = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            // 先探测错误载荷：error 帧结构与增量块不同，解不出会被下面的 try? 静默跳过，
            // 服务端明确报错时用户只看到空 badResponse，排查无从下手
            if let detail = streamErrorDetail(from: payload) {
                throw InterpretationError.server(detail)
            }
            guard let jsonData = payload.data(using: .utf8),
                  let chunk = try? JSONDecoder().decode(ChatCompletionChunk.self, from: jsonData) else { continue }
            let choice = chunk.choices.first
            // finish_reason 常与空 delta 一起出现在最后一帧：必须在判空 content 之前记下来，
            // 否则这一帧会被 continue 跳过，截断标志就丢了
            if choice?.finishReason == lengthFinishReason { reachedLengthLimit = true }
            guard let piece = choice?.delta?.content else { continue }
            accumulated += piece
            await onDelta(accumulated)
        }
        guard !accumulated.isEmpty else {
            throw InterpretationError.badResponse
        }
        return ChatContent(content: accumulated, reachedLengthLimit: reachedLengthLimit)
    }

    /// LLM 结果收尾：去首尾空白、剥偶发代码围栏，统一标为 LLM 来源（释义与追问共用）
    static func makeLLMResult(term: String, raw: String) -> Interpretation {
        Interpretation(
            term: term,
            content: stripCodeFence(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
            source: .llm
        )
    }
}
