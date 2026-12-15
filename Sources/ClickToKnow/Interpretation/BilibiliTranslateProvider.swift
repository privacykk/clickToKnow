import Foundation

/// 可选能力：本次输出是否触及模型的输出长度上限（响应 `finish_reason == "length"`）。
///
/// 标志走**带外通道**而不是塞进 `Interpretation`：结果一旦带上它就会随内存缓存与历史一起固化，
/// 复用旧结果时仍提示「被截断」与事实不符。AppDelegate 只在展示层据此追加一行提示，
/// 缓存键 / 指纹 / 历史内容都不受影响。
protocol OutputTruncationReporting: AnyObject {
    /// 最近一次 `interpret` / `interpretStreaming` 的输出是否被长度上限截断
    var reachedOutputLengthLimit: Bool { get }
}

/// 哔哩哔哩免费翻译接口（index-translate）客户端。
///
/// 端点与请求体按官方示例：**单条 user 消息**（不带 system 消息）+ `temperature: 0` +
/// `max_tokens: 1024` + `chat_template_kwargs.enable_thinking: false`。
/// 专用翻译模型对「指令 + 空行 + 原文」这一种排版最稳；实测 system/user 拆分也能出结果，
/// 这里仍按官方示例的排版，避免指令被当成待翻译内容。
///
/// 免费端点不需要鉴权：密钥为空时**不发** Authorization 头（发 `Bearer ` 空值会被网关判为无效凭证）。
/// 不实现 `FollowUpAsking`：翻译模型回答不了「对选中内容提问」，装配侧据此隐藏追问入口。
final class BilibiliTranslateProvider: StreamingInterpretationProvider, LLMPinging, OutputTruncationReporting {
    typealias Config = LLMEndpointConfig

    private let config: Config
    private let session: URLSession
    /// 最近一次查询的截断标志：Provider 实例按查询创建、读写都在同一条任务链上，
    /// 加锁只是为了让它在并发检查下也成立（不用静态可变状态，避免跨查询串味）
    private let truncationLock = NSLock()
    private var truncatedOutput = false

    /// 最近一次输出是否被 max_tokens 截断（展示层提示用，不进缓存 / 历史）
    var reachedOutputLengthLimit: Bool { truncationLock.withLock { truncatedOutput } }

    private func recordTruncation(_ reached: Bool) {
        truncationLock.withLock { truncatedOutput = reached }
    }

    /// session 可注入，便于测试替换为本地 stub
    init(config: Config, session: URLSession = LLMProviderSupport.makeSession()) {
        self.config = config
        self.session = session
    }

    /// 非流式整包路径（关闭「流式显示释义」时走这里）
    func interpret(_ text: String, context: String?) async throws -> Interpretation {
        let request = try makeRequest(text: text, context: context, stream: false)
        let outcome = try await LLMProviderSupport.fetchChatResult(request, session: session)
        recordTruncation(outcome.reachedLengthLimit)
        return LLMProviderSupport.makeLLMResult(term: text, raw: outcome.content)
    }

    /// 流式路径：端点返回标准 OpenAI SSE，复用共享的逐行解析（增量是累积正文）
    func interpretStreaming(
        _ text: String,
        context: String?,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation {
        let request = try makeRequest(text: text, context: context, stream: true)
        let outcome = try await LLMProviderSupport.streamChatResult(
            request, session: session, onDelta: onDelta
        )
        recordTruncation(outcome.reachedLengthLimit)
        return LLMProviderSupport.makeLLMResult(term: text, raw: outcome.content)
    }

    /// 最小连通探测：按翻译请求格式发一句最短文本，验证端点 / 模型名可用。
    /// 失败抛 InterpretationError（网络错误已翻译为中文提示）。
    func ping() async throws -> TimeInterval {
        guard let url = chatCompletionsURL else {
            throw InterpretationError.badConfiguration
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15 // 测试不应久等：15s < session 的 20s
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": "请将以下文本翻译为英语，直接输出翻译结果，不要进行任何解释。\n\n你好"]],
            "temperature": 0,
            "max_tokens": 16,
            "chat_template_kwargs": ["enable_thinking": false],
            "stream": false,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let start = Date()
        _ = try await LLMProviderSupport.fetchChatContent(
            request, session: session, timeoutSeconds: 15
        )
        return Date().timeIntervalSince(start)
    }

    // MARK: - 提示词与请求构造

    /// 翻译指令：翻译模板按输出语言给出目标语言（跟随模板时中英互译，与释义模板的规则一致）；
    /// 非翻译模板退回模板原文当指令——该端点只擅长翻译，至少让输出有个遵循的目标。
    static func instruction(for config: Config) -> String {
        guard config.explanationStyle == .translation else {
            return config.systemPrompt
        }
        let base: String
        if config.outputLanguage == .auto {
            base = "请将以下文本翻译：原文为中文则译为英语，否则译为简体中文。直接输出翻译结果，不要进行任何解释。"
        } else {
            base = "请将以下文本翻译为\(config.outputLanguage.title)，直接输出翻译结果，不要进行任何解释。"
        }
        guard !config.customPrompt.isEmpty else { return base }
        return base + "\n额外要求：\(config.customPrompt)"
    }

    /// 用户消息：上下文块在前（明确「不要翻译这部分」），指令 + 空行 + 原文在后。
    /// 上下文前置而不是追加在原文之后：模型只翻译「以下文本」，把上下文挂在原文后面
    /// 有被一起译出的风险（实测前置时上下文不会被译出）。
    static func userContent(text: String, context: String?, config: Config) -> String {
        var content = ""
        if let context, !context.isEmpty {
            content += "上下文（仅供理解语义，不要翻译这部分）：\n\"\"\"\n\(context)\n\"\"\"\n\n"
        }
        return content + instruction(for: config) + "\n\n" + text
    }

    /// 构造 chat/completions 请求：单条 user 消息 + 翻译专用参数；免费端点不要求鉴权。
    private func makeRequest(text: String, context: String?, stream: Bool) throws -> URLRequest {
        guard let url = chatCompletionsURL else {
            throw InterpretationError.badConfiguration
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": Self.userContent(text: text, context: context, config: config)]],
            "temperature": 0,
            "max_tokens": 1024,
            "chat_template_kwargs": ["enable_thinking": false],
            "stream": stream,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 端点拼接：剥尾部斜杠后追加 /chat/completions；无 scheme 视为非法配置
    private var chatCompletionsURL: URL? {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard base.hasPrefix("http://") || base.hasPrefix("https://") else { return nil }
        return URL(string: base + "/chat/completions")
    }
}