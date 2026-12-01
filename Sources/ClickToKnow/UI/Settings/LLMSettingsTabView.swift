import SwiftUI

/// 大模型配置：顶部是「当前使用」结论卡（状态与状态总览同一口径），
/// 下方是已配置的 API 列表（点行编辑 / 圆点切换启用 / 删除需确认），
/// 新增与编辑统一走弹窗（LLMProfileEditorSheet），避免长表单常驻把列表挤到屏幕外。
@MainActor
struct LLMSettingsTabView: View {
    @State private var explanationStyle = AppConfig.shared.explanationStyle
    @State private var outputLanguage = AppConfig.shared.outputLanguage
    @State private var streamsResults = AppConfig.shared.streamsLLMResults
    /// 自定义提示词摘要（弹窗保存/关闭后从 AppConfig 重新拉取）
    @State private var customPrompt = AppConfig.shared.customPrompt
    /// 自定义提示词编辑弹窗
    @State private var customPromptEditorPresented = false
    /// 「对选中内容提问」开关（纯 UI 开关，不触发 LLM 配置广播）
    @State private var showsFollowUp = AppConfig.shared.showsFollowUpPrompt
    /// 追问面板常驻开关（同为纯 UI 开关，面板与释义弹窗在判定时实时读取）
    @State private var pinsFollowUp = AppConfig.shared.pinsFollowUpPanel
    /// 追问快捷提示词摘要（弹窗保存后从 AppConfig 重新拉取）
    @State private var followUpShortcuts = AppConfig.shared.followUpShortcuts
    @State private var followUpEditorPresented = false
    @EnvironmentObject private var statusModel: AppStatusModel

    /// 已配置的 API 列表（保存/删除/切换后从 AppConfig 重新拉取）
    @State private var profiles: [APIProfile] = []

    /// 弹窗编辑目标；nil = 不显示弹窗
    @State private var editorTarget: EditorTarget?
    /// 待确认删除的配置
    @State private var pendingDeletion: APIProfile?
    /// 操作结果提示（保存/切换/删除/授权）
    @State private var notice: String?
    /// notice 是否为错误（错误红色，普通提示次要色）
    @State private var noticeIsError = false

    /// 弹窗身份：每次打开都生成新 id，保证「同一配置连续编辑」也能重新呈现
    private struct EditorTarget: Identifiable {
        let id = UUID()
        let profile: APIProfile?
    }

    var body: some View {
        // 一次性计算待授权列表：横幅与结论卡共用，避免 body 每次渲染重复全量扫描
        let pendingAuthorization = authorizationPendingProfiles
        Form {
            Section {
                statusCard
                if let notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(noticeIsError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // 重装后密钥需要重新授权：把入口从「编辑弹窗里的小按钮」提到页面顶部，
            // 一次系统授权即恢复全部配置（钥匙串已聚合为单条目存储）
            if !pendingAuthorization.isEmpty {
                Section {
                    authorizationBanner(pendingAuthorization)
                }
            }

            Section("释义偏好") {
                Picker("释义模板", selection: $explanationStyle) {
                    ForEach(ExplanationStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .onChange(of: explanationStyle) { AppConfig.shared.explanationStyle = $0 }
                Picker("输出语言", selection: $outputLanguage) {
                    ForEach(OutputLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                .onChange(of: outputLanguage) { AppConfig.shared.outputLanguage = $0 }
                .help("「跟随模板」沿用模板自身的语言规则；显式语言对翻译模板是目标语言。")
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自定义提示词")
                        Text(customPromptSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    Button("编辑…") { customPromptEditorPresented = true }
                        .neutralActionStyle()
                }
                .help("附加在所选模板之后的额外要求，不会替换模板。")
                Toggle("允许对选中内容提问", isOn: $showsFollowUp)
                    .onChange(of: showsFollowUp) { AppConfig.shared.showsFollowUpPrompt = $0 }
                    .help("释义弹窗的动作条出现「提问」按钮，可对选中文本继续提问（需大模型可用，系统词典无法追问）。")
                if showsFollowUp {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("追问快捷提示词")
                            Text(followUpShortcutsSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer()
                        Button("编辑…") { followUpEditorPresented = true }
                            .neutralActionStyle()
                    }
                    .help("追问面板里的快捷按钮：点一下把提示词填入输入框。")
                    Toggle("追问面板常驻", isOn: $pinsFollowUp)
                        .onChange(of: pinsFollowUp) { AppConfig.shared.pinsFollowUpPanel = $0 }
                        .help("打开后，问完不会因点击别处而消失：追问面板与释义弹窗都保持显示，直到点 × 或按 Esc。")
                }
                Toggle("流式显示释义", isOn: $streamsResults)
                    .onChange(of: streamsResults) { AppConfig.shared.streamsLLMResults = $0 }
                    .help("如果 API 端点或代理仅支持整包响应，可关闭此项。")
            }

            Section("已配置的 API") {
                if profiles.isEmpty {
                    Text("还没有配置。添加后可一键切换、随时编辑，保存即生效。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(profiles) { profile in
                    profileRow(profile)
                }
                Button {
                    editorTarget = EditorTarget(profile: nil)
                } label: {
                    Label("添加 API 配置…", systemImage: "plus")
                }
                .neutralActionStyle()
                .help("新建一套端点 / 模型配置")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            reload()
            statusModel.refresh()
        }
        .sheet(item: $editorTarget, onDismiss: {
            // 弹窗里也可能清除密钥/保存配置，关闭后统一重新拉取，列表不会显示过期信息
            reload()
            statusModel.refresh()
        }) { target in
            LLMProfileEditorSheet(existing: target.profile, statusModel: statusModel) { result in
                handleSaved(result)
            }
        }
        .sheet(isPresented: $customPromptEditorPresented, onDismiss: {
            customPrompt = AppConfig.shared.customPrompt
        }) {
            CustomPromptEditorSheet {
                notice = AppConfig.shared.customPrompt.isEmpty
                    ? "已清除自定义提示词，下次查询恢复模板默认行为。"
                    : "自定义提示词已更新，下次查询即生效。"
            }
        }
        .sheet(isPresented: $followUpEditorPresented, onDismiss: {
            followUpShortcuts = AppConfig.shared.followUpShortcuts
        }) {
            FollowUpShortcutsEditorSheet { emptied in
                notice = emptied
                    ? "已清空追问快捷提示词，面板只保留输入框。"
                    : "追问快捷提示词已更新，下次打开提问面板即生效。"
                noticeIsError = false
            }
        }
        .confirmationDialog(
            deletionTitle,
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { profile in
            Button("删除", role: .destructive) { removeProfile(profile) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("该配置及其已保存的 API Key 将被永久删除，无法恢复。")
        }
    }

    // MARK: - 当前使用结论卡

    /// 自定义提示词行内摘要：未设置给中性说明，已设置显示首行内容
    private var customPromptSummary: String {
        guard !customPrompt.isEmpty else { return "未设置（可选）" }
        return customPrompt.components(separatedBy: .newlines).first { !$0.isEmpty } ?? customPrompt
    }

    /// 追问快捷词行内摘要：按顺序列出按钮文案；一条都没有时给中性说明
    private var followUpShortcutsSummary: String {
        guard !followUpShortcuts.isEmpty else { return "未设置（面板只显示输入框）" }
        return followUpShortcuts.map(\.title).joined(separator: " · ")
    }

    private var activeProfile: APIProfile? {
        AppConfig.shared.activeProfile
    }

    private var statusCard: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: cardIcon)
                .font(.system(size: 24))
                .foregroundStyle(cardColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(cardTitle)
                    .font(.headline)
                Text(cardDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let activeProfile, statusModel.llmStatus != .ready {
                if statusModel.keySource == .keychainNeedsAuthorization {
                    // 一键就地授权，不再让用户钻进编辑弹窗找小按钮
                    Button("一键授权密钥") { authorizeAll() }
                        .repairActionStyle()
                } else {
                    Button("补全配置") { editorTarget = EditorTarget(profile: activeProfile) }
                        .buttonStyle(.borderedProminent)
                }
            } else if activeProfile == nil {
                Button("添加配置") { editorTarget = EditorTarget(profile: nil) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 密钥授权横幅

    /// 需要授权密钥的配置（环境变量密钥对所有配置优先生效，此时无需授权）
    private var authorizationPendingProfiles: [APIProfile] {
        guard !AppConfig.shared.apiKeyFromEnvironment else { return [] }
        return profiles.filter { AppConfig.shared.storedKeySource(for: $0) == .keychainNeedsAuthorization }
    }

    /// 顶部醒目横幅：讲清「为什么弹授权、点哪里、选什么」，小白也能一步完成
    private func authorizationBanner(_ pending: [APIProfile]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 24))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("已存密钥需要授权（\(pending.count) 个配置）")
                    .font(.headline)
                Text("重新安装后，macOS 需要您重新授权一次才能读取已保存的密钥。点右侧按钮，在系统弹窗中选择「始终允许」，全部配置一次恢复，无需挨个授权。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                authorizeAll()
            } label: {
                Label("授权访问密钥", systemImage: "key.fill")
            }
            .repairActionStyle()
            .help("系统弹出钥匙串授权框时选「始终允许」，对所有配置生效")
        }
        .padding(.vertical, 4)
    }

    /// 一键授权全部配置：聚合存储下系统只弹一次授权框
    private func authorizeAll() {
        let authorized = AppConfig.shared.authorizeAllAPIKeys()
        reload()
        statusModel.refresh()
        notice = authorized
            ? "密钥授权完成，全部配置已恢复可用。"
            : "授权未完成：请在系统弹窗中选择「允许」或「始终允许」后重试。"
        noticeIsError = !authorized
    }

    private var cardIcon: String {
        switch statusModel.llmStatus {
        case .ready: return "checkmark.seal.fill"
        case .missingKey: return "exclamationmark.triangle.fill"
        case .notConfigured: return activeProfile == nil ? "sparkles" : "exclamationmark.triangle.fill"
        }
    }

    private var cardColor: Color {
        switch statusModel.llmStatus {
        case .ready: return .green
        case .missingKey: return .orange
        case .notConfigured: return activeProfile == nil ? .secondary : .orange
        }
    }

    private var cardTitle: String {
        switch statusModel.llmStatus {
        case .ready: return "大模型已就绪"
        case .missingKey:
            return statusModel.keySource == .keychainNeedsAuthorization ? "API Key 需要授权" : "已配置，但还缺 API Key"
        case .notConfigured:
            return activeProfile == nil ? "尚未添加 API 配置" : "当前配置不完整"
        }
    }

    private var cardDetail: String {
        switch statusModel.llmStatus {
        case .ready:
            return "当前使用「\(statusModel.activeModel)」· \(statusModel.activeBaseURL)"
        case .missingKey:
            if statusModel.keySource == .keychainNeedsAuthorization {
                return "「\(statusModel.activeModel)」暂用系统词典。授权访问钥匙串后可继续用大模型。"
            }
            return "「\(statusModel.activeModel)」已保存为当前使用，填入密钥后立即生效；否则划词仍走系统词典。"
        case .notConfigured:
            return activeProfile == nil
                ? "现在由 macOS 系统词典兜底；添加配置后划词释义改由大模型生成。"
                : "缺少端点或模型，请打开编辑补全后保存。"
        }
    }

    // MARK: - 已配置列表

    private func profileRow(_ profile: APIProfile) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                activate(profile)
            } label: {
                Image(systemName: isActive(profile) ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isActive(profile) ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isActive(profile) ? "当前使用中" : "设为当前使用")
            .padding(.top, 3)

            // 整行包进 Button 时，Form 的行高估算会偏向控件行高：三行文本被压扁、内容溢出到相邻行，
            // 表现为模型名被徽标压住、状态行压住分隔线、右侧箭头/删除图标被裁。这里改成普通内容 +
            // 点击手势，让行高完全由内容决定，再用 fixedSize(vertical:) 兜底，避免被外层压回一行高。
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(profile.model.isEmpty ? "（未设模型）" : profile.model)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // 空间不够时先压模型名（截断成 …），保证徽标/钥匙图标完整可见
                        .layoutPriority(-1)
                        .help(profile.model)
                    Text(profile.apiProtocol.displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .fixedSize()
                    if hasStoredKey(profile) {
                        Image(systemName: "key.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .help("已配置密钥")
                    }
                }
                Text(profile.baseURL)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(profile.baseURL)
                HStack(spacing: 5) {
                    Circle()
                        .fill(rowStatusColor(profile))
                        .frame(width: 6, height: 6)
                    Text(rowStatusText(profile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // 箭头与文字同属一个点击区域：整块（含箭头）都能打开编辑，不再是「看着能点、点了没反应」
            .contentShape(Rectangle())
            .onTapGesture { openEditor(for: profile) }
            .help("编辑该配置")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("编辑该配置")
            .accessibilityAction { openEditor(for: profile) }

            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
                .contentShape(Rectangle())
                .onTapGesture { openEditor(for: profile) }
                .accessibilityHidden(true)

            Button(role: .destructive) {
                pendingDeletion = profile
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("删除该配置（连同其密钥），需二次确认")
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 打开编辑弹窗（列表行点击与无障碍默认动作共用）
    private func openEditor(for profile: APIProfile) {
        editorTarget = EditorTarget(profile: profile)
    }

    /// 该配置是否当前启用
    private func isActive(_ profile: APIProfile) -> Bool {
        activeProfile?.id == profile.id
    }

    /// 该配置是否已有可用密钥（环境变量对所有配置生效）
    private func hasStoredKey(_ profile: APIProfile) -> Bool {
        AppConfig.shared.storedKeyMask(for: profile) != nil || AppConfig.shared.apiKeyFromEnvironment
    }

    private func rowStatusColor(_ profile: APIProfile) -> Color {
        switch AppConfig.shared.llmStatus(for: profile) {
        case .ready: return .green
        case .missingKey: return .orange
        case .notConfigured: return .red
        }
    }

    /// 行内状态：启用与否 + 可用性，与状态总览使用同一判定
    private func rowStatusText(_ profile: APIProfile) -> String {
        let prefix = isActive(profile) ? "使用中" : "未启用"
        switch AppConfig.shared.llmStatus(for: profile) {
        case .ready: return "\(prefix) · 可用"
        case .missingKey:
            if AppConfig.shared.storedKeySource(for: profile) == .keychainNeedsAuthorization {
                return "\(prefix) · 需要授权访问密钥"
            }
            return "\(prefix) · 缺少密钥，划词回落系统词典"
        case .notConfigured: return "\(prefix) · 配置不完整"
        }
    }

    private var deletionTitle: String {
        let name = pendingDeletion?.model ?? ""
        return "删除配置「\(name)」？"
    }

    // MARK: - 行为

    /// 从 AppConfig 重新拉取列表（任何写操作后都走这里，避免内存与磁盘不一致）
    private func reload() {
        profiles = AppConfig.shared.apiProfiles
        followUpShortcuts = AppConfig.shared.followUpShortcuts
    }

    /// 弹窗保存成功：刷新列表并给出结果提示
    private func handleSaved(_ result: LLMProfileSaveResult) {
        reload()
        var text = result.activated
            ? "已保存并启用「\(result.model)」"
            : "已保存「\(result.model)」（当前使用未变）"
        if result.sessionOnly {
            text += "。API Key 仅在本次运行中有效。"
        }
        notice = text
        noticeIsError = false
        statusModel.refresh()
    }

    /// 一键切换启用配置
    private func activate(_ profile: APIProfile) {
        guard !isActive(profile) else { return }
        AppConfig.shared.activeProfileID = profile.id
        reload()
        notice = "已切换当前使用的 API：「\(profile.model)」"
        noticeIsError = false
        statusModel.refresh()
    }

    /// 删除配置（连同其钥匙串密钥）；正在编辑/已启用都会被妥善收尾
    private func removeProfile(_ profile: APIProfile) {
        let config = AppConfig.shared
        let wasActive = isActive(profile)
        guard config.deleteProfile(id: profile.id) else {
            notice = "无法确认密钥已删除。请授权访问钥匙串后重试。"
            noticeIsError = true
            return
        }
        reload()
        if wasActive {
            if let next = config.activeProfile {
                notice = "已删除「\(profile.model)」；当前改用「\(next.model)」"
            } else {
                notice = "已删除「\(profile.model)」；已无配置，划词将回落系统词典"
            }
        } else {
            notice = "已删除「\(profile.model)」"
        }
        noticeIsError = false
        statusModel.refresh()
    }
}
