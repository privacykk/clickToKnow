import Foundation

/// LLM 供应商的 API 协议。
/// 绝大多数服务（DeepSeek/通义/智谱/Ollama/LiteLLM 等）走 OpenAI Chat Completions；
/// OpenAI 新推 Responses、Anthropic 与 Gemini 的原生接口各不相同，分别实现。
/// rawValue 一旦发布不得修改（UserDefaults 持久化）；"openAICompatible" 是历史键名，对应 Chat Completions。
enum APIProtocol: String, CaseIterable, Identifiable, Codable {
    /// OpenAI Chat Completions 兼容协议（历史键名，持久化依赖此 rawValue）
    case openAICompatible
    /// OpenAI 新版 Responses API
    case openAIResponses
    /// Anthropic 原生 Messages API
    case anthropic
    /// Google Gemini 原生 API
    case gemini
    /// 哔哩哔哩免费翻译接口（index-translate）：请求体与 Chat Completions 同构，
    /// 但带翻译专用参数（temperature 0 / max_tokens / enable_thinking=false），且无需鉴权
    case bilibiliTranslate

    var id: String { rawValue }

    /// 是否为「只会翻译」的专用协议：这类配置适合放进「翻译模型」槽位，
    /// 用作释义模型时只能按释义模板强行下发，效果不如通用模型（UI 据此给出提示）。
    var isTranslationOnly: Bool { self == .bilibiliTranslate }

    /// 设置页展示用的协议名
    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI Chat Completions"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropic: return "Anthropic Messages"
        case .gemini: return "Gemini API"
        case .bilibiliTranslate: return "B站翻译（免费）"
        }
    }
}

/// 各协议共用的端点三件套配置
struct LLMEndpointConfig {
    var baseURL: String
    var apiKey: String
    var model: String
    let explanationStyle: ExplanationStyle
    /// 释义输出语言（auto = 沿用模板自身的语言规则）
    let outputLanguage: OutputLanguage
    /// 用户自定义提示词：附加在模板系统提示词之后的额外要求（已去首尾空白）
    let customPrompt: String

    /// apiKey 统一清洗：粘贴混入的换行/空白会让 CFNetwork 静默丢弃 Authorization 头，
    /// 在装配端点时剥掉，划词/测试/ping 各 Provider 无需各自防御
    init(
        baseURL: String, apiKey: String, model: String,
        explanationStyle: ExplanationStyle = .technical,
        outputLanguage: OutputLanguage = .auto, customPrompt: String = ""
    ) {
        self.baseURL = baseURL
        self.apiKey = LLMProviderSupport.sanitizedAPIKey(apiKey)
        self.model = model
        self.explanationStyle = explanationStyle
        self.outputLanguage = outputLanguage
        self.customPrompt = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 实际发送的系统提示词：模板 + 输出语言约束 + 自定义要求，各协议 Provider 统一取这里
    var systemPrompt: String {
        explanationStyle.systemPrompt(outputLanguage: outputLanguage, customPrompt: customPrompt)
    }

    /// 追问请求的系统提示词：不套用释义模板的字段格式，只沿用输出语言与自定义要求两条约束
    var followUpSystemPrompt: String {
        FollowUpPrompt.systemPrompt(outputLanguage: outputLanguage, customPrompt: customPrompt)
    }
}

/// 连接测试的最小能力抽象：LLMConnectionTester 面向它编程，不感知具体协议
protocol LLMPinging {
    /// 最小连通探测（验证 baseURL/密钥/模型名三件套），成功返回耗时；失败抛 InterpretationError
    func ping() async throws -> TimeInterval
}
