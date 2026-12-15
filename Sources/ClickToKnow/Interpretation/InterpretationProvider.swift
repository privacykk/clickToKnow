import Foundation

/// 释义来源抽象。实现方可替换（系统词典兜底 / OpenAI 兼容 LLM / Anthropic）。
/// context 为选区前后文（AX 直读路径提供）：LLM 据此做领域判断，「helm」在 K8s 段落里
/// 是包管理器而非"舵"；⌘C 兜底路径拿不到上下文时传 nil。
protocol InterpretationProvider {
    func interpret(_ text: String, context: String?) async throws -> Interpretation
}

extension InterpretationProvider {
    /// 无上下文便捷入口：保持既有调用方与测试（interpret("helm")）无需改动
    func interpret(_ text: String) async throws -> Interpretation {
        try await interpret(text, context: nil)
    }
}

/// 可选的流式能力：实现方增量回调「累积正文」（非单片增量），
/// AppDelegate 优先走流式让弹窗边收边渲染，消除长释义的数秒白屏。
/// onDelta 保证在主 actor 调用，可直接驱动 UI。
protocol StreamingInterpretationProvider: InterpretationProvider {
    func interpretStreaming(
        _ text: String,
        context: String?,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation
}

/// 一次已完成的追问往来：多轮对话时按原顺序回传给模型，后续提问才有「接着上文」的语境。
/// 只保留成功轮次（失败的回答不进历史），由 `FollowUpPrompt.historyForRequest(_:)` 截取最近若干轮。
struct FollowUpTurn: Equatable {
    let question: String
    let answer: String
}

/// 可选的追问能力：针对已释义的选中文本回答用户的任意问题（释义弹窗「提问」入口）。
/// 单独成协议而不是塞进 InterpretationProvider：系统词典兜底回答不了问题，
/// ProviderFactory 据此判定能否追问（走词典时入口直接隐藏）。
/// 约定：返回的 `Interpretation.term` 承载问题本身（历史列表以问题作标题），content 为回答。
protocol FollowUpAsking: InterpretationProvider {
    func ask(
        _ question: String, about text: String, context: String?, history: [FollowUpTurn]
    ) async throws -> Interpretation
}

extension FollowUpAsking {
    /// 单轮提问的便捷入口：历史为空，行为与多轮版本的首轮完全一致
    func ask(_ question: String, about text: String, context: String?) async throws -> Interpretation {
        try await ask(question, about: text, context: context, history: [])
    }
}

/// 追问的流式能力，语义与 StreamingInterpretationProvider 一致（onDelta 回调累积正文）
protocol StreamingFollowUpAsking: FollowUpAsking {
    func askStreaming(
        _ question: String,
        about text: String,
        context: String?,
        history: [FollowUpTurn],
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation
}

extension StreamingFollowUpAsking {
    /// 单轮流式提问的便捷入口（历史为空）
    func askStreaming(
        _ question: String,
        about text: String,
        context: String?,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> Interpretation {
        try await askStreaming(
            question, about: text, context: context, history: [], onDelta: onDelta
        )
    }
}

enum InterpretationError: Error {
    case notFound
    case badResponse
    case badConfiguration
    /// 服务端返回非 2xx，携带状态码与响应片段便于排查（如 invalid_api_key、余额不足）
    case server(String)

    var userMessage: String {
        switch self {
        case .notFound:
            return "未找到该词的释义"
        case .badResponse:
            return "服务返回内容异常，请重试"
        case .badConfiguration:
            return "配置无效：请检查 Base URL（如 https://api.deepseek.com）"
        case .server(let detail):
            return "服务返回错误：\(detail)"
        }
    }

    /// 日志用分类：只带错误类型与 HTTP 状态码，**不含服务端正文**。
    /// 正文可能回显密钥或用户选中文本，日志系统不该承担这个泄漏面。
    var logCategory: String {
        switch self {
        case .notFound: return "notFound"
        case .badResponse: return "badResponse"
        case .badConfiguration: return "badConfiguration"
        case .server(let detail):
            // 取 detail 的**第二个词**当 status：第一段是固定标记（`HTTP` / `流式响应`），
            // 第二段才是可聚合的状态（状态码 / `error`）。`LLMProviderSupport.streamErrorDetail`
            // 依赖这条契约把前缀固定成「<固定标记> <可变正文>」两段——
            // 改前缀会让流式错误的类别退化成 `server(status=流式响应)` 这类无信息值。
            let status = detail.split(separator: " ").dropFirst().first.map(String.init) ?? "unknown"
            return "server(status=\(status))"
        }
    }
}
