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
    /// 追问回传给模型的历史轮数（0 = 每问独立、不带上文）
    @State private var followUpTurns = AppConfig.shared.followUpHistoryTurns
    /// 追问快捷提示词摘要（弹窗保存后从 AppConfig 重新拉取）
    @State private var followUpShortcuts = AppConfig.shared.followUpShortcuts
    @State private var followUpEditorPresented = false
    /// 翻译长文本是否在译文上方显示原文（默认开启；纯展示开关，不广播）
    @State private var showsTranslationOriginal = AppConfig.shared.showsTranslationOriginal
    /// 翻译是否使用独立模型（默认关闭 = 与释义共用）；开启后下方选择具体配置
    @State private var usesSeparateTranslationModel = AppConfig.shared.usesSeparateTranslationModel
    /// 独立翻译模型选中的配置 id（nil = 跟随释义模型）
    @State private var translationProfileID = AppConfig.shared.translationProfileID
    @EnvironmentObject private var statusModel: AppStatusModel

    /// 配置列表的刷新信号：保存/删除/切换后经 reload() 重新赋值，
    /// 让 body 顶部的快照重新读取；列表内容本身以快照为准。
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
        // 一次读出全部派生信息（生效项 / 每行状态与密钥来源），渲染期间不再触达 AppConfig
        let snapshot = AppConfig.shared.profileSnapshot()
        Form {
            Section {
                statusCard(snapshot)
                if let notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(noticeIsError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // 重装后密钥需要重新授权：把入口从「编辑弹窗里的小按钮」提到页面顶部，
            // 一次系统授权即恢复全部配置（钥匙串已聚合为单条目存储）
            if !snapshot.authorizationPending.isEmpty {
                Section {
                    authorizationBanner(snapshot.authorizationPending)
                }
            }

            Section("释义偏好") {
                Picker("释义模板", selection: persisted($explanationStyle) { AppConfig.shared.explanationStyle = $0 }) {
                    ForEach(ExplanationStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                Picker("输出语言", selection: persisted($outputLanguage) { AppConfig.shared.outputLanguage = $0 }) {
                    ForEach(OutputLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                .help("「跟随模板」沿用模板自身的语言规则；显式语言对翻译模板是目标语言。")
                Toggle(
                    "翻译时显示原文",
                    isOn: persisted($showsTranslationOriginal) {
                        AppConfig.shared.showsTranslationOriginal = $0
                    }
                )
                .help("开启后，翻译较长内容（≥\(TranslationPresentation.originalDisplayMinLength) 字或含换行）时，"
                      + "弹窗上方显示原文、下方显示译文，便于长文对照；短词翻译由标题行显示原文，不再重复。")
                HStack {
                    VStack(alignment: .leading, spacing: CTKSpacing.xs) {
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
                Toggle("允许对选中内容提问", isOn: persisted($showsFollowUp) { AppConfig.shared.showsFollowUpPrompt = $0 })
                    .help("释义弹窗的动作条出现「提问」按钮，可对选中文本继续提问（需大模型可用，系统词典无法追问）。")
                if showsFollowUp {
                    HStack {
                        VStack(alignment: .leading, spacing: CTKSpacing.xs) {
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
                    Toggle("追问面板常驻", isOn: persisted($pinsFollowUp) { AppConfig.shared.pinsFollowUpPanel = $0 })
                        .help("打开后，问完不会因点击别处而消失：追问面板与释义弹窗都保持显示，直到点 × 或按 Esc。")
                    NumericSettingField(
                        title: "回传对话轮数",
                        unit: "轮",
                        value: persisted($followUpTurns) { AppConfig.shared.followUpHistoryTurns = $0 },
                        range: AppConfig.followUpHistoryTurnsRange
                    )
                    .help("可手输 0–9999 后按 ⏎ 生效；实际回传还受 \(FollowUpPrompt.maxHistoryCharacters) 字符预算约束，"
                          + "超出时从最早轮次丢弃。0 = 每问独立、不带上文。下一问生效。")
                }
                Toggle("流式显示释义", isOn: persisted($streamsResults) { AppConfig.shared.streamsLLMResults = $0 })
                    .help("如果 API 端点或代理仅支持整包响应，可关闭此项。")
            }

            Section("翻译模型") {
                Toggle(
                    "翻译使用独立模型",
                    isOn: persisted($usesSeparateTranslationModel) {
                        AppConfig.shared.usesSeparateTranslationModel = $0
                    }
                )
                .help("开启后，「翻译」动作（划词弹窗的翻译按钮，或释义模板选「翻译」）使用下面的翻译模型；"
                      + "关闭则与释义共用同一个模型。")
                if usesSeparateTranslationModel {
                    Picker(
                        "翻译模型",
                        selection: persisted($translationProfileID) {
                            AppConfig.shared.translationProfileID = $0
                        }
                    ) {
                        Text("跟随释义模型").tag(UUID?.none)
                        ForEach(snapshot.rows, id: \.profile.id) { row in
                            Text(translationProfileTitle(row.profile)).tag(Optional(row.profile.id))
                        }
                    }
                    .help("从已配置的 API 里选一套给翻译用；也可以点下面的按钮添加免费的 B 站翻译模型。")
                    HStack(alignment: .firstTextBaseline) {
                        Button { addFreeBilibiliTranslationModel() } label: {
                            Label("添加免费 B 站翻译模型", systemImage: "plus.circle")
                        }
                        .neutralActionStyle()
                        .help("哔哩哔哩 index-translate 接口，无需 API Key；添加后会自动选为翻译模型。")
                        Spacer(minLength: CTKSpacing.m)
                        translationModelStatus(snapshot)
                    }
                } else {
                    Text("关闭时翻译与释义共用同一个模型；开启后可指定另一套模型，或一键添加免费的 B 站翻译。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("已配置的 API") {
                if snapshot.rows.isEmpty {
                    Text("还没有配置。添加后可一键切换、随时编辑，保存即生效。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot.rows, id: \.profile.id) { row in
                    profileRow(row)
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
                noticeIsError = false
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

    private func statusCard(_ snapshot: AppConfig.ProfileSnapshot) -> some View {
        HStack(alignment: .center, spacing: CTKSpacing.l) {
            Image(systemName: cardIcon(snapshot))
                .font(.system(size: CTKFont.cardIcon))
                .foregroundStyle(cardColor(snapshot))
            VStack(alignment: .leading, spacing: 3) {
                Text(cardTitle(snapshot))
                    .font(.headline)
                Text(cardDetail(snapshot))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let activeProfile = snapshot.activeProfile, snapshot.llmStatus != .ready {
                if snapshot.keySource == .keychainNeedsAuthorization {
                    // 一键就地授权，不再让用户钻进编辑弹窗找小按钮
                    Button("授权访问密钥") { authorizeAll() }
                        .repairActionStyle()
                } else {
                    Button("补全配置") { editorTarget = EditorTarget(profile: activeProfile) }
                        .buttonStyle(.borderedProminent)
                }
            } else if snapshot.activeProfile == nil {
                Button("添加 API 配置…") { editorTarget = EditorTarget(profile: nil) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, CTKSpacing.s)
    }

    // MARK: - 密钥授权横幅

    /// 顶部醒目横幅：讲清「为什么弹授权、点哪里、选什么」，小白也能一步完成
    private func authorizationBanner(_ pending: [AppConfig.ProfileSnapshot.Row]) -> some View {
        HStack(alignment: .center, spacing: CTKSpacing.l) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: CTKFont.cardIcon))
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
        .padding(.vertical, CTKSpacing.s)
    }

    /// 一键授权全部配置：先弹指引再交给系统授权框（聚合存储下系统只弹一次）
    private func authorizeAll() {
        switch statusModel.authorizeAPIKeys() {
        case .authorized:
            notice = "密钥授权完成，全部配置已恢复可用。"
            noticeIsError = false
        case .cancelled:
            notice = "已取消授权。需要时再点「授权访问密钥」，在系统弹窗中选择「始终允许」。"
            noticeIsError = false
        case .denied:
            notice = "授权未完成：请在系统弹窗中选择「始终允许」并输入登录密码后重试。"
            noticeIsError = true
        }
        reload()
    }

    private func cardIcon(_ snapshot: AppConfig.ProfileSnapshot) -> String {
        switch snapshot.llmStatus {
        case .ready: return "checkmark.seal.fill"
        case .missingKey: return "exclamationmark.triangle.fill"
        case .notConfigured: return snapshot.activeProfile == nil ? "sparkles" : "exclamationmark.triangle.fill"
        }
    }

    private func cardColor(_ snapshot: AppConfig.ProfileSnapshot) -> Color {
        switch snapshot.llmStatus {
        case .ready: return .green
        case .missingKey: return .orange
        case .notConfigured: return snapshot.activeProfile == nil ? .secondary : .orange
        }
    }

    private func cardTitle(_ snapshot: AppConfig.ProfileSnapshot) -> String {
        switch snapshot.llmStatus {
        case .ready: return "大模型已就绪"
        case .missingKey:
            return snapshot.keySource == .keychainNeedsAuthorization ? "API Key 需要授权" : "已配置，但还缺 API Key"
        case .notConfigured:
            return snapshot.activeProfile == nil ? "尚未添加 API 配置" : "当前配置不完整"
        }
    }

    private func cardDetail(_ snapshot: AppConfig.ProfileSnapshot) -> String {
        let model = snapshot.activeProfile?.model ?? ""
        switch snapshot.llmStatus {
        case .ready:
            return "当前使用「\(model)」· \(snapshot.activeProfile?.baseURL ?? "")"
        case .missingKey:
            if snapshot.keySource == .keychainNeedsAuthorization {
                return "「\(model)」暂用系统词典。授权访问钥匙串后可继续用大模型。"
            }
            return "「\(model)」已保存为当前使用，填入密钥后立即生效；否则划词仍走系统词典。"
        case .notConfigured:
            return snapshot.activeProfile == nil
                ? "现在由 macOS 系统词典兜底；添加配置后划词释义改由大模型生成。"
                : "缺少端点或模型，请打开编辑补全后保存。"
        }
    }

    // MARK: - 翻译模型

    /// 翻译模型下拉里的单行标题：模型名 + 协议（协议名能直接看出是不是 B 站免费翻译）
    private func translationProfileTitle(_ profile: APIProfile) -> String {
        profile.model.isEmpty
            ? profile.apiProtocol.displayName
            : "\(profile.model) · \(profile.apiProtocol.displayName)"
    }

    /// 翻译模型行内状态：说明当前实际生效的翻译配置与可用性。
    /// 只从 body 顶部那份 snapshot 派生，不在渲染期再回读 AppConfig 做全量解码。
    private func translationModelStatus(_ snapshot: AppConfig.ProfileSnapshot) -> some View {
        let status = translationModelStatusText(snapshot)
        return Text(status.text)
            .font(.footnote)
            .foregroundStyle(status.isWarning ? Color.orange : Color.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 状态文案的纯逻辑部分：ViewBuilder 里不能写「分支赋值」的普通语句，故单独成函数
    private func translationModelStatusText(
        _ snapshot: AppConfig.ProfileSnapshot
    ) -> (text: String, isWarning: Bool) {
        let selected = translationProfileID.flatMap { id in
            snapshot.rows.first { $0.profile.id == id }
        }
        let model = selected?.profile.model
            ?? snapshot.activeProfile?.model
            ?? ""
        guard let selected else {
            guard snapshot.activeProfile != nil else {
                return ("还没有可用的翻译模型", true)
            }
            return ("未选择，翻译跟随释义模型「\(model)」", snapshot.llmStatus != .ready)
        }
        switch selected.status {
        case .ready:
            return ("翻译将使用「\(model)」", false)
        case .missingKey:
            return ("「\(model)」缺少密钥，翻译会提示不可用", true)
        case .notConfigured:
            return ("「\(model)」配置不完整，翻译会提示不可用", true)
        }
    }

    /// 一键添加免费 B 站翻译模型并选用：已有同端点同协议的配置就复用，避免每点一次多一条。
    /// 添加的是普通 API 配置（出现在下方列表），这样还能复用「测试连接 / 拉取模型」等既有能力。
    private func addFreeBilibiliTranslationModel() {
        let preset = ProviderPresets.bilibiliTranslate
        let config = AppConfig.shared
        let existing = config.apiProfiles.first {
            $0.apiProtocol == preset.apiProtocol && $0.baseURL == preset.baseURL
        }
        let profile: APIProfile
        if let existing {
            profile = existing
        } else {
            profile = config.upsertProfile(APIProfile(
                apiProtocol: preset.apiProtocol,
                baseURL: preset.baseURL,
                model: preset.suggestedModels.first ?? "Index-Translate-35B-A3B"
            ))
        }
        config.usesSeparateTranslationModel = true
        config.translationProfileID = profile.id
        notice = existing == nil
            ? "已添加免费 B 站翻译模型「\(profile.model)」，划词「翻译」将使用它。"
            : "已选「\(profile.model)」作为翻译模型（免费，无需 API Key）。"
        noticeIsError = false
        reload()
        statusModel.refresh()
    }

    // MARK: - 已配置列表

    /// 行的全部派生信息（生效 / 状态 / 密钥）来自快照，不再逐行回读 AppConfig
    private func profileRow(_ row: AppConfig.ProfileSnapshot.Row) -> some View {
        let profile = row.profile
        return HStack(alignment: .top, spacing: 10) {
            Button {
                activate(profile)
            } label: {
                Image(systemName: row.isActive ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: CTKFont.title))
                    .foregroundStyle(row.isActive ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(row.isActive ? "当前使用中" : "设为当前使用")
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
                    if row.hasStoredKey {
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
                        .fill(rowStatusColor(row.status))
                        .frame(width: 6, height: 6)
                    Text(rowStatusText(row))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // 整块（含右侧箭头所在的区域）都能打开编辑；箭头只是装饰，不再单独挂手势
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
                .padding(.top, CTKSpacing.xs)
                .accessibilityHidden(true)

            Button(role: .destructive) {
                pendingDeletion = profile
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("删除该配置（连同其密钥），需二次确认")
            .accessibilityLabel("删除该配置")
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 打开编辑弹窗（列表行点击与无障碍默认动作共用）
    private func openEditor(for profile: APIProfile) {
        editorTarget = EditorTarget(profile: profile)
    }

    private func rowStatusColor(_ status: AppConfig.LLMStatus) -> Color {
        switch status {
        case .ready: return .green
        case .missingKey: return .orange
        case .notConfigured: return .red
        }
    }

    /// 行内状态：启用与否 + 可用性，与状态总览使用同一判定
    private func rowStatusText(_ row: AppConfig.ProfileSnapshot.Row) -> String {
        let prefix = row.isActive ? "使用中" : "未启用"
        switch row.status {
        case .ready:
            // 翻译专用协议用作释义模型只能强行按释义模板下发，行内提前点明，避免用户误以为它擅长释义
            return row.profile.apiProtocol.isTranslationOnly ? "\(prefix) · 可用（仅翻译）" : "\(prefix) · 可用"
        case .missingKey:
            if row.keySource == .keychainNeedsAuthorization {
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
        usesSeparateTranslationModel = AppConfig.shared.usesSeparateTranslationModel
        translationProfileID = AppConfig.shared.translationProfileID
        showsTranslationOriginal = AppConfig.shared.showsTranslationOriginal
    }

    /// 把本地 @State 与 AppConfig 写入口接成一个 Binding：选值即持久化，
    /// 替代每个控件后重复的 `.onChange(of:) { AppConfig.shared.x = $0 }` 样板
    private func persisted<Value>(
        _ binding: Binding<Value>, write: @escaping (Value) -> Void
    ) -> Binding<Value> {
        Binding(
            get: { binding.wrappedValue },
            set: { newValue in
                binding.wrappedValue = newValue
                write(newValue)
            }
        )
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
        guard AppConfig.shared.activeProfile?.id != profile.id else { return }
        AppConfig.shared.activeProfileID = profile.id
        reload()
        notice = profile.apiProtocol.isTranslationOnly
            ? "已切换当前使用的 API：「\(profile.model)」。该配置仅擅长翻译，适合配合释义模板「翻译」使用。"
            : "已切换当前使用的 API：「\(profile.model)」"
        noticeIsError = false
        statusModel.refresh()
    }

    /// 删除配置（连同其钥匙串密钥）；正在编辑/已启用都会被妥善收尾
    private func removeProfile(_ profile: APIProfile) {
        let config = AppConfig.shared
        let wasActive = config.activeProfile?.id == profile.id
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
