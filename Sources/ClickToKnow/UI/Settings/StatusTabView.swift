import AppKit
import SwiftUI

/// 状态总览顶部的一句话结论：把「动作 / 图标 / 颜色 / 标题 / 说明」五个属性的判定收敛到一次 `resolve`，
/// 避免五处各写一长串条件时口径漂移（例如标题说缺密钥、按钮却是去配置）。
/// 优先级：辅助功能权限（完全不可用）> 大模型配置 > 快捷键注册 > 就绪；暂停只在「词典可用 / 大模型就绪」后才有意义。
enum StatusSummary: Equatable {
    /// 曾授权但覆盖安装后签名变更：需要「修复授权」重建记录
    case accessibilityInvalidated
    /// 从未授权：需要去系统设置勾选
    case accessibilityMissing
    /// 取词已暂停：热键未注册是预期状态；仅本地词典时说明文案不同
    case paused(localDictionaryOnly: Bool)
    /// 热键注册失败：需要换组合键；仅本地词典时说明文案不同
    case hotKeyUnregistered(localDictionaryOnly: Bool)
    /// 仅本地词典且热键已注册：系统词典即可用
    case localDictionaryReady
    /// 未配置（profileCount == 0）或已保存的配置不完整
    case llmNotConfigured(profileCount: Int)
    /// 已配置但缺密钥：needsAuthorization 表示钥匙串条目待授权，可就地一键授权
    case llmMissingKey(needsAuthorization: Bool, model: String)
    /// 大模型与热键都就绪
    case ready(hotKeyDisplay: String)

    /// 由状态模型各字段一次性得出结论；纯函数，便于单测覆盖优先级
    static func resolve(
        accessibility: AccessibilityPermissionState,
        llmStatus: AppConfig.LLMStatus,
        localDictionaryOnly: Bool,
        hotkeyConfigured: Bool,
        hotKeyPaused: Bool,
        keySource: AppConfig.APIKeySource,
        profileCount: Int,
        activeModel: String,
        hotKeyDisplay: String
    ) -> StatusSummary {
        switch accessibility {
        case .invalidated: return .accessibilityInvalidated
        case .notGranted: return .accessibilityMissing
        case .granted: break
        }
        if localDictionaryOnly {
            if hotKeyPaused { return .paused(localDictionaryOnly: true) }
            return hotkeyConfigured ? .localDictionaryReady : .hotKeyUnregistered(localDictionaryOnly: true)
        }
        switch llmStatus {
        case .notConfigured:
            return .llmNotConfigured(profileCount: profileCount)
        case .missingKey:
            return .llmMissingKey(
                needsAuthorization: keySource == .keychainNeedsAuthorization,
                model: activeModel
            )
        case .ready:
            if hotKeyPaused { return .paused(localDictionaryOnly: false) }
            return hotkeyConfigured ? .ready(hotKeyDisplay: hotKeyDisplay) : .hotKeyUnregistered(localDictionaryOnly: false)
        }
    }
}

/// 状态总览：一屏看清「能不能用、差在哪一步」——顶部一句话结论 + 可点击的去处，
/// 下面按权限 / 快捷键 / 释义 / 运行时分组展示明细。
/// 可见期间由 AppStatusModel 以 1s 轮询（onAppear 启动、onDisappear 停止，避免常驻开销）；
/// 配置变更还会通过通知立即刷新，因此从「大模型」页保存回来不会看到过期状态。
@MainActor
struct StatusTabView: View {
    @EnvironmentObject private var statusModel: AppStatusModel
    /// 根视图页签选择：总览里的「去配置 / 去修改」直接跳转对应页
    @Binding var selection: SettingsTab
    /// 一键授权密钥的结果提示（取消为中性色，失败为红色；成功由结论卡转绿体现）
    @State private var authorizeNotice: String?
    @State private var authorizeNoticeIsError = true
    /// 「修复授权」的结果提示：直接派生自 `statusModel.lastRepairOutcome`，
    /// 按钮路径与启动自动修复共用一份来源；成功为 nil，失败按性质分两级——
    /// 需用户先做某事的中性指引（secondary）/ 真正的失败（红）
    private var repairNotice: (text: String, isError: Bool)? {
        switch statusModel.lastRepairOutcome {
        case nil, .reset:
            return nil
        case .noBundleID:
            return ("当前以裸可执行方式运行，无法自动重置授权；已在辅助功能列表中重新发起授权，请手动移除本应用后重新添加。", false)
        case .resetFailed(let message):
            return (message, message != AccessibilityRepairOutcome.applicationNotRegisteredMessage)
        }
    }

    /// 当前结论：五个展示属性都从它派生，保证标题 / 按钮 / 图标口径一致
    private var summary: StatusSummary {
        StatusSummary.resolve(
            accessibility: statusModel.accessibilityState,
            llmStatus: statusModel.llmStatus,
            localDictionaryOnly: statusModel.localDictionaryOnly,
            hotkeyConfigured: statusModel.hotKeyRegistered,
            hotKeyPaused: statusModel.hotKeyPaused,
            keySource: statusModel.keySource,
            profileCount: statusModel.profileCount,
            activeModel: statusModel.activeModel,
            hotKeyDisplay: statusModel.hotKeyBinding.displayString
        )
    }

    var body: some View {
        Form {
            Section {
                overviewRow
                if let authorizeNotice {
                    Text(authorizeNotice)
                        .font(.footnote)
                        .foregroundStyle(authorizeNoticeIsError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("权限") {
                LabeledContent("辅助功能权限") {
                    HStack(spacing: 10) {
                        StatusBadge(level: permissionBadgeLevel, text: permissionBadgeText)
                        if !statusModel.accessibilityGranted {
                            // 未授权时始终提供「修复授权」：旧版本升级上来的用户本机还没有签名记录，
                            // 会被判成「从未授权」，但实际症状是一样的（列表里条目已失效）
                            repairButton
                            Button("打开系统设置") { SystemSettingsOpener.openAccessibility() }
                                .neutralActionStyle()
                        }
                        Button("刷新") { statusModel.refresh() }
                            .neutralActionStyle()
                    }
                }
                Text(permissionFootnote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // 修复授权的结果就地显示在权限组内（不新增 Section，避免窗口固定高度溢出）：
                // 真正的失败红字，需要用户先做某一步的中性指引用 secondary
                if let repairNotice {
                    Text(repairNotice.text)
                        .font(.footnote)
                        .foregroundStyle(repairNotice.isError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("快捷键") {
                LabeledContent("全局热键") {
                    HStack(spacing: 10) {
                        Text(statusModel.hotKeyBinding.displayString)
                            .font(.system(size: CTKFont.hotkeySmall, weight: .semibold, design: .rounded))
                        StatusBadge(level: hotKeyBadgeLevel, text: hotKeyBadgeText)
                        Button("修改") { selection = .hotKey }
                            .neutralActionStyle()
                    }
                }
                // 划词弹窗是另一条取词入口，与热键同组展示（R1.6）。
                // 值读 AppConfig，但整个 body 依赖 statusModel 的 @Published（1s 轮询与配置通知都会发布），
                // 所以开关一改，回到本页最多 1s 就会重绘；不新增 AppStatusModel 字段。
                LabeledContent("划词弹窗") {
                    HStack(spacing: 10) {
                        Text(AppConfig.shared.selectionPopupEnabled ? "已开启" : "已关闭")
                            .foregroundStyle(AppConfig.shared.selectionPopupEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        Button("去设置") { selection = .selectionPopup }
                            .neutralActionStyle()
                    }
                }
            }

            Section("释义") {
                LabeledContent("当前来源") {
                    HStack(spacing: 10) {
                        StatusBadge(level: llmBadgeLevel, text: llmBadgeText)
                        if statusModel.localDictionaryOnly {
                            Button("隐私设置") { selection = .privacy }
                                .neutralActionStyle()
                        } else if statusModel.llmStatus != .ready {
                            if statusModel.keySource == .keychainNeedsAuthorization {
                                // 就地一键授权，不必再跳页钻弹窗
                                Button("授权访问密钥") { perform(.authorizeKeys) }
                                    .repairActionStyle()
                            } else {
                                Button("去配置") { selection = .llm }
                                    .neutralActionStyle()
                            }
                        }
                    }
                }
                if !statusModel.localDictionaryOnly && statusModel.llmStatus != .notConfigured {
                    LabeledContent("模型") {
                        HStack(spacing: 6) {
                            Text(statusModel.activeModel)
                                .lineLimit(1)
                            if !statusModel.activeProtocolName.isEmpty {
                                Text(statusModel.activeProtocolName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    LabeledContent("端点") {
                        Text(statusModel.activeBaseURL)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(statusModel.activeBaseURL)
                    }
                }
                LabeledContent("API Key") {
                    Text(keyText)
                        .foregroundStyle(
                            statusModel.profileCount > 0 && statusModel.maskedKey == nil && requiresKey
                                ? Color.orange : Color.primary
                        )
                }
            }

            Section("运行时") {
                LabeledContent("版本") {
                    HStack {
                        Text(AppStatusModel.version)
                        if let releases = URL(string: "https://github.com/privacykk/clickToKnow/releases/latest") {
                            Link("查看最新版本", destination: releases)
                        }
                    }
                }
                LabeledContent("可执行路径") {
                    Text(statusModel.executablePath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(statusModel.executablePath)
                }
                LabeledContent("诊断") {
                    Button("导出诊断信息") { exportDiagnostics() }
                        .neutralActionStyle()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { statusModel.startMonitoring() }
        .onDisappear { statusModel.stopMonitoring() }
    }

    // MARK: - 顶部结论

    /// 一句话结论：先处理最影响可用性的那一项，并给出直达按钮
    @ViewBuilder
    private var overviewRow: some View {
        HStack(alignment: .center, spacing: CTKSpacing.l) {
            Image(systemName: summaryIcon)
                // 与「大模型」页结论卡同字号，两页顶部视觉一致
                .font(.system(size: CTKFont.cardIcon))
                .foregroundStyle(summaryColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(summaryTitle)
                    .font(.headline)
                Text(summaryDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let action = summaryAction {
                switch action.action {
                case .repairAccessibility, .authorizeKeys:
                    // 修复 / 授权类：橙色实心，重装后最需要的动作一眼可见
                    Button(action.title) { perform(action.action) }
                        .repairActionStyle()
                case .tab, .openAccessibility:
                    Button(action.title) { perform(action.action) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.vertical, CTKSpacing.s)
    }

    /// 顶部结论对应的动作：页签跳转、直达系统设置、就地修复失效授权或一键授权密钥
    private enum SummaryAction {
        case tab(SettingsTab)
        case openAccessibility
        /// 覆盖安装后签名变更导致的授权失效：重置 TCC 条目再重新授权
        case repairAccessibility
        /// 钥匙串密钥需要授权：聚合存储下一次系统授权恢复全部配置
        case authorizeKeys
    }

    /// 顶部结论对应的动作，全部由 `summary` 派生（优先级见 `StatusSummary.resolve`）
    private var summaryAction: (title: String, action: SummaryAction)? {
        switch summary {
        case .accessibilityInvalidated:
            return ("修复授权", .repairAccessibility)
        case .accessibilityMissing:
            // 与失效态同一个动作：都会先重置 TCC 条目再弹系统授权，首次授权同样适用
            return ("去授权", .repairAccessibility)
        case .paused, .localDictionaryReady, .ready:
            return nil
        case .hotKeyUnregistered:
            return ("去修改快捷键", .tab(.hotKey))
        case .llmNotConfigured:
            return ("去配置大模型", .tab(.llm))
        case .llmMissingKey(needsAuthorization: true, model: _):
            return ("授权访问密钥", .authorizeKeys)
        case .llmMissingKey(needsAuthorization: false, model: _):
            return ("去填写密钥", .tab(.llm))
        }
    }

    private var summaryIcon: String {
        switch summary {
        case .paused: return "pause.circle.fill"
        case .localDictionaryReady, .ready: return "checkmark.seal.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var summaryColor: Color {
        switch summary {
        case .localDictionaryReady, .ready: return .green
        default: return .orange
        }
    }

    private var summaryTitle: String {
        switch summary {
        case .accessibilityInvalidated: return "还不能用：辅助功能授权已失效"
        case .accessibilityMissing: return "还不能用：缺少辅助功能权限"
        case .paused: return "取词已暂停"
        case .hotKeyUnregistered: return "快捷键未注册"
        case .localDictionaryReady: return "系统词典已就绪"
        case .llmNotConfigured(let profileCount):
            return profileCount == 0 ? "尚未配置大模型" : "当前配置不完整"
        case .llmMissingKey(needsAuthorization: true, model: _): return "API Key 需要授权"
        case .llmMissingKey(needsAuthorization: false, model: _): return "大模型已保存，但还缺 API Key"
        case .ready: return "一切就绪"
        }
    }

    private var summaryDetail: String {
        switch summary {
        case .accessibilityInvalidated:
            return "覆盖安装改变了应用签名，系统设置里的旧授权已失效；点「修复授权」重建授权记录即可，通常无需手动移除再添加。"
        case .accessibilityMissing:
            return "划词释义依赖模拟 ⌘C。点「去授权」会弹出系统授权提示并打开辅助功能面板，勾选 ClickToKnow 即可。"
        case .paused(localDictionaryOnly: true),
             .hotKeyUnregistered(localDictionaryOnly: true),
             .localDictionaryReady:
            return "当前查询仅使用 macOS 系统词典。可在「隐私」中更改。"
        case .paused(localDictionaryOnly: false):
            return "可在菜单栏的「暂停取词」处恢复。"
        case .hotKeyUnregistered(localDictionaryOnly: false):
            return "当前绑定被占用或注册失败，换一个组合键即可。"
        case .llmNotConfigured(let profileCount):
            return profileCount == 0
                ? "现在由 macOS 系统词典兜底；添加一个 API 配置即可使用大模型释义。"
                : "已保存的配置缺少端点或模型，请补全后再保存。"
        case .llmMissingKey(needsAuthorization: true, model: _):
            return "当前使用系统词典。覆盖安装改变了应用二进制，系统要求重新确认一次钥匙串访问：点「授权访问密钥」，在系统弹窗中选择「始终允许」，全部配置的密钥一次恢复。"
        case .llmMissingKey(needsAuthorization: false, let model):
            return "「\(model)」划词时仍会回落系统词典，填入密钥后立即生效。"
        case .ready(let hotKeyDisplay):
            return "选中文字后按 \(hotKeyDisplay) 获取释义。"
        }
    }

    private func perform(_ action: SummaryAction) {
        switch action {
        case .tab(let tab):
            selection = tab
        case .openAccessibility:
            SystemSettingsOpener.openAccessibility()
        case .repairAccessibility:
            // 结果写入 statusModel.lastRepairOutcome，权限组内的提示据此派生（与启动自动修复同源）
            statusModel.repairAccessibilityPermission()
        case .authorizeKeys:
            // 指引弹窗与系统弹窗都在 statusModel 内完成；取消不算错误，用中性色提示
            switch statusModel.authorizeAPIKeys() {
            case .authorized:
                authorizeNotice = nil
            case .cancelled:
                authorizeNotice = "已取消授权。需要时再点「授权访问密钥」，在系统弹窗中选择「始终允许」。"
                authorizeNoticeIsError = false
            case .denied:
                authorizeNotice = "授权未完成：请在系统弹窗中选择「始终允许」并输入登录密码后重试。"
                authorizeNoticeIsError = true
            }
        }
    }

    // MARK: - 权限状态

    /// 修复授权按钮：失效态用橙色实心强调（这是覆盖安装后最需要的动作）
    @ViewBuilder
    private var repairButton: some View {
        let button = Button("修复授权") { perform(.repairAccessibility) }
        if statusModel.accessibilityState == .invalidated {
            button.repairActionStyle()
        } else {
            button.neutralActionStyle()
        }
    }

    /// 失效授权用橙色：系统设置里仍列着本应用，只是旧签名上的授权不再匹配当前程序
    private var permissionBadgeLevel: StatusBadge.Level {
        switch statusModel.accessibilityState {
        case .granted: return .ok
        case .notGranted: return .bad
        case .invalidated: return .warn
        }
    }

    private var permissionBadgeText: String {
        switch statusModel.accessibilityState {
        case .granted: return "已授权"
        case .notGranted: return "未授权"
        case .invalidated: return "授权已失效（应用签名已变更）"
        }
    }

    /// 权限说明随三态切换：失效态必须讲清「列表里还有条目、但已不可用」以及怎么修
    private var permissionFootnote: String {
        switch statusModel.accessibilityState {
        case .granted:
            return "抓取选词依赖模拟 ⌘C；AX 直读失败时会回退该路径。"
        case .notGranted:
            return "抓取选词依赖模拟 ⌘C。若系统设置里已经勾选 ClickToKnow 却仍显示未授权（覆盖安装后常见），点「修复授权」重建授权记录即可。"
        case .invalidated:
            return """
            系统设置里仍列着 ClickToKnow，但覆盖安装改变了应用签名，旧授权无法匹配当前程序，\
            因此这里显示未授权。点「修复授权」会重置本应用的授权记录并弹出系统授权提示；\
            若仍不生效，请在列表中先关闭再打开开关，或移除条目后重新添加。
            """
        }
    }

    // MARK: - 释义状态

    /// 生效配置是否要求密钥（Ollama 等本地预设可选）
    private var requiresKey: Bool {
        !(ProviderPresets.matching(baseURL: statusModel.activeBaseURL)?.apiKeyOptional ?? false)
    }

    /// 未配置 / 缺密钥都算「未就绪」，用橙色而非红色：系统词典兜底本身仍可用
    private var llmBadgeLevel: StatusBadge.Level {
        statusModel.localDictionaryOnly || statusModel.llmStatus == .ready ? .ok : .warn
    }

    private var llmBadgeText: String {
        if statusModel.localDictionaryOnly { return "系统词典（仅本地）" }
        switch statusModel.llmStatus {
        case .ready: return statusModel.activeModel
        case .missingKey:
            return statusModel.keySource == .keychainNeedsAuthorization ? "需要授权（回落系统词典）" : "缺少密钥（回落系统词典）"
        case .notConfigured: return "系统词典（未配置 LLM）"
        }
    }

    /// 暂停时热键未注册是预期状态，展示「已暂停」而非误导性的「注册失败」
    private var hotKeyBadgeLevel: StatusBadge.Level {
        if statusModel.hotKeyPaused { return .warn }
        return statusModel.hotKeyRegistered ? .ok : .bad
    }

    /// 热键徽标文案（与等级联动）
    private var hotKeyBadgeText: String {
        if statusModel.hotKeyPaused { return "已暂停（菜单栏可恢复）" }
        return statusModel.hotKeyRegistered ? "已注册" : "注册失败"
    }

    /// 导出诊断报告（脱敏后的状态汇总）到用户选择的文本文件
    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "clicktoknow-diagnostics.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? statusModel.diagnosticReport().write(to: url, atomically: true, encoding: .utf8)
    }

    /// 掩码密钥 + 生效来源（环境来源合并展示「环境变量 / .env」，二者运行时不可分辨）
    private var keyText: String {
        if statusModel.keySource == .keychainNeedsAuthorization { return "需要授权访问钥匙串" }
        guard let masked = statusModel.maskedKey else {
            if statusModel.profileCount == 0 { return "未配置" }
            return requiresKey ? "未配置（该供应商必需）" : "未配置（该供应商可留空）"
        }
        switch statusModel.keySource {
        case .environment: return "\(masked) · 来自环境变量 / .env"
        case .session: return "\(masked) · 仅本次运行使用"
        case .keychain: return "\(masked) · 来自钥匙串"
        case .legacyUserDefaults: return "\(masked) · 旧版明文存储，可迁移到钥匙串"
        case .none, .keychainNeedsAuthorization: return masked
        }
    }
}
