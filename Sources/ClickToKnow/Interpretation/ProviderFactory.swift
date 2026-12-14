import Foundation

/// 按配置装配 Provider：有 LLM 配置按所选协议装配客户端，否则用系统词典兜底。
enum ProviderFactory {
    /// 取当前配置的快照（查询开始时调用一次）。此后本查询不再读 AppConfig，
    /// 避免响应返回时配置已变导致缓存键/历史归属与实际请求不一致。
    ///
    /// - Parameter style: 本次查询实际使用的释义模板（划词弹窗「翻译」传 `.translation`；nil = 用户配置值）。
    ///   模板是「翻译」且开启了「翻译使用独立模型」时，端点 / 模型 / 协议 / 密钥改取独立翻译配置，
    ///   其余字段（语言 / 自定义提示词 / 流式 / 上下文开关）仍沿用全局设置；
    ///   缓存键与历史归属继续全部取自这一份快照，因此翻译与释义天然分键。
    static func snapshot(
        for style: ExplanationStyle? = nil, from config: AppConfig = .shared
    ) -> QuerySnapshot {
        let effectiveStyle = style ?? config.explanationStyle
        // 独立翻译模型只在「本次查询确实是翻译」时参与：释义请求仍走生效配置，
        // 不能因为用户配了翻译模型就让释义换了端点。未选 / 已删除时自动回落生效配置。
        let profile = (effectiveStyle == .translation ? config.translationProfile : nil)
            ?? config.activeProfile
        let localOnly = config.localDictionaryOnly
        return QuerySnapshot(
            profileID: profile?.id,
            apiProtocol: profile?.apiProtocol ?? .openAICompatible,
            baseURL: profile?.baseURL ?? "",
            model: profile?.model ?? "",
            apiKey: localOnly ? "" : config.effectiveAPIKey(for: profile),
            localDictionaryOnly: localOnly,
            sendsContext: config.sendsQueryContext,
            explanationStyle: effectiveStyle,
            outputLanguage: config.outputLanguage,
            customPrompt: config.customPrompt,
            streamsResults: config.streamsLLMResults
        )
    }

    /// 按快照装配 Provider：快照里已判定走词典时直接返回系统词典实现
    static func make(_ snapshot: QuerySnapshot) -> InterpretationProvider {
        guard snapshot.usesLLM else { return SystemDictionaryProvider() }
        return make(
            endpoint: LLMEndpointConfig(
                baseURL: snapshot.baseURL,
                apiKey: snapshot.apiKey,
                model: snapshot.model,
                explanationStyle: snapshot.explanationStyle,
                outputLanguage: snapshot.outputLanguage,
                customPrompt: snapshot.customPrompt
            ),
            apiProtocol: snapshot.apiProtocol
        )
    }

    /// 按协议装配 LLM Provider（设置页连接测试与划词共用同一套装配规则）
    static func make(endpoint: LLMEndpointConfig, apiProtocol: APIProtocol) -> InterpretationProvider {
        switch apiProtocol {
        case .openAICompatible:
            return OpenAICompatProvider(config: endpoint)
        case .openAIResponses:
            return OpenAIResponsesProvider(config: endpoint)
        case .anthropic:
            return AnthropicProvider(config: endpoint)
        case .gemini:
            return GeminiProvider(config: endpoint)
        case .bilibiliTranslate:
            return BilibiliTranslateProvider(config: endpoint)
        }
    }

    /// 按快照装配追问 Provider：只有真正走 LLM 的协议实现才具备追问能力——
    /// 系统词典回答不了问题，走词典兜底时返回 nil，调用方据此隐藏「提问」入口。
    static func makeFollowUpAsker(_ snapshot: QuerySnapshot) -> (any FollowUpAsking)? {
        guard snapshot.usesLLM else { return nil }
        return make(snapshot) as? any FollowUpAsking
    }
}
