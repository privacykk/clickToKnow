import Foundation

/// 应用配置，UserDefaults 持久化（线程安全，无需主线程隔离）。
/// 密钥读取优先级：环境变量 → 本次运行 → 钥匙串 → 已归属的遗留明文。
final class AppConfig {
    static let shared = AppConfig()

    /// 快捷键绑定持久化后广播；AppDelegate 监听以刷新状态、菜单栏展示最新绑定
    static let hotKeyBindingChangedNotification = Notification.Name("ctkHotKeyBindingChanged")

    /// LLM 配置（配置列表 / 生效项 / 密钥）变更后广播；
    /// AppStatusModel 监听后立即刷新，保证「大模型」与「状态总览」两页永远同一口径
    static let llmConfigChangedNotification = Notification.Name("ctkLLMConfigChanged")
    static let privacyChangedNotification = Notification.Name("ctkPrivacyChanged")

    /// 程序坞图标显隐变更后广播；AppDelegate 监听以实时切换激活策略（.regular ↔ .accessory）。
    /// 单独一条通知而不是复用 llmConfigChanged：切策略不能清查询缓存、不能关掉正在展示的弹窗。
    static let dockIconVisibilityChangedNotification = Notification.Name("ctkDockIconVisibilityChanged")

    private let defaults: UserDefaults
    /// 密钥存储（生产 = 钥匙串）；单测注入可失败实现以覆盖回退与隔离路径
    private let secrets: any SecretStoring
    private let sessionKeyLock = NSLock()
    private var sessionKeys: [UUID: String] = [:]

    private init() {
        // 显式 suite，配置固定写入 ~/Library/Preferences/ClickToKnow.plist，
        // 不受裸可执行文件缺少 bundle 的影响，也便于 `defaults write ClickToKnow ...` 直接写入。
        defaults = UserDefaults(suiteName: "ClickToKnow") ?? .standard
        secrets = KeychainSecrets()
    }

    /// 注入 UserDefaults / 密钥存储的初始化入口，仅供单元测试使用（独立 suite 防污染真实配置）
    init(defaults: UserDefaults, secrets: any SecretStoring = KeychainSecrets()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    private enum Key {
        static let apiKey = "apiKey" // 遗留明文密钥：只读兼容与迁移，不再新增写入
        /// 遗留全局存储（默认钥匙串 account + 上面这条明文）的归属配置。
        /// 单配置时代的这两个存储都没有 owner，切换生效配置后会被新配置直接读到，
        /// 因此写入/迁移时记录归属，读取时只允许归属配置使用。
        static let legacyKeyOwnerProfileID = "legacyAPIKeyOwnerProfileID"
        static let baseURL = "baseURL" // 遗留单配置端点：迁移后即移除，不再读写
        static let model = "model" // 同上
        static let apiProtocol = "apiProtocol" // 同上
        static let apiProfiles = "apiProfiles"
        static let activeProfileID = "activeProfileID"
        static let usesSeparateTranslationModel = "usesSeparateTranslationModel"
        static let translationProfileID = "translationProfileID"
        static let hotKeyKeyCode = "hotKeyKeyCode"
        static let hotKeyModifiers = "hotKeyModifiers"
        static let blacklistedBundleIDs = "blacklistedBundleIDs"
        static let localDictionaryOnly = "localDictionaryOnly"
        static let sendsQueryContext = "sendsQueryContext"
        static let recordsQueryHistory = "recordsQueryHistory"
        static let explanationStyle = "explanationStyle"
        static let outputLanguage = "outputLanguage"
        static let customPrompt = "customPrompt"
        static let streamsLLMResults = "streamsLLMResults"
        static let showsTranslationOriginal = "showsTranslationOriginal"
        static let showsFollowUpPrompt = "showsFollowUpPrompt"
        static let pinsFollowUpPanel = "pinsFollowUpPanel"
        static let followUpShortcuts = "followUpShortcuts"
        static let followUpHistoryTurns = "followUpHistoryTurns"
        static let contextCharacterLimit = "contextCharacterLimit"
        static let historyRetentionLimit = "historyRetentionLimit"
        static let reusesQueryHistory = "reusesQueryHistory"
        static let showsDockIcon = "showsDockIcon"
        static let selectionPopupEnabled = "selectionPopupEnabled"
        static let selectionPopupMinLength = "selectionPopupMinLength"
    }

    /// 单配置时代遗留的钥匙串 account（无 owner 归属时的历史存储位）
    static let legacyKeychainAccount = "apiKey"

    /// 密钥当前生效来源，用于状态页/设置页展示
    enum APIKeySource: String {
        case environment         // 环境变量 / .env（EnvLoader 注入 env 后两者不可分辨，UI 文案合并展示）
        case session
        case keychain
        case legacyUserDefaults
        case keychainNeedsAuthorization
        case none
    }

    /// LLM 可用性三态：区分「没配置」与「配置了但还差密钥」，
    /// 避免已保存配置却只显示「未配置」、用户不知道差在哪一步。
    enum LLMStatus: Equatable {
        /// 没有任何 API 配置，或生效配置缺少端点/模型
        case notConfigured
        /// 已有完整配置，但缺少该供应商必需的 API Key（划词会回落系统词典）
        case missingKey
        /// 配置完整，划词走大模型
        case ready
    }

    /// 配置任一要素变更后广播（列表增删、切换生效项、密钥写入/清除都会触发）
    private func notifyLLMConfigChanged() {
        NotificationCenter.default.post(name: Self.llmConfigChangedNotification, object: nil)
    }

    // MARK: - 已配置的 API（多配置）

    /// 已保存的 API 配置列表（JSON 持久化）。密钥不在其中：按 profile id 分 account 存钥匙串。
    var apiProfiles: [APIProfile] {
        get {
            guard let data = defaults.data(forKey: Key.apiProfiles) else { return [] }
            return (try? JSONDecoder().decode([APIProfile].self, from: data)) ?? []
        }
        set {
            writeAPIProfiles(newValue)
            notifyLLMConfigChanged()
        }
    }

    /// 不广播地写配置列表：一次操作里的中间步骤走这里，末尾由调用方统一广播一次。
    /// 公开 setter 仍然无条件广播（外部直接赋值的行为不变），收敛只发生在内部多步写入上。
    private func writeAPIProfiles(_ value: [APIProfile]) {
        defaults.set(try? JSONEncoder().encode(value), forKey: Key.apiProfiles)
    }

    /// 当前生效配置的 id（无选中/未设置时为 nil，activeProfile 会回退列表首项）
    var activeProfileID: UUID? {
        get { defaults.string(forKey: Key.activeProfileID).flatMap(UUID.init(uuidString:)) }
        set {
            writeActiveProfileID(newValue)
            notifyLLMConfigChanged()
        }
    }

    /// 不广播地写生效配置 id（语义同 `writeAPIProfiles`）
    private func writeActiveProfileID(_ value: UUID?) {
        defaults.set(value?.uuidString, forKey: Key.activeProfileID)
    }

    /// 当前生效配置：显式选中优先；选中项被删/数据损坏时回退列表第一项，避免莫名静默失能
    var activeProfile: APIProfile? {
        let profiles = apiProfiles
        if let id = activeProfileID, let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return profiles.first
    }

    /// 新增或更新配置；返回落库后的 profile（保留传入 id 幂等更新，不存在则追加）
    @discardableResult
    func upsertProfile(_ profile: APIProfile) -> APIProfile {
        upsertProfileSilently(profile)
        notifyLLMConfigChanged()
        return profile
    }

    /// 不广播的 upsert：保存编辑后的配置等「一次操作多步写入」的场景用它，末尾统一广播一次。
    @discardableResult
    private func upsertProfileSilently(_ profile: APIProfile) -> APIProfile {
        var profiles = apiProfiles
        let isFirstProfile = profiles.isEmpty
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        writeAPIProfiles(profiles)
        // 首个配置出现时收编无主的遗留密钥：此时 owner 唯一可选，不会串给别的配置
        if isFirstProfile { assignLegacyKeyOwnerIfNeeded(to: profile.id) }
        return profile
    }

    enum ProfileSaveResult: Equatable {
        case saved(APIProfile), oldKeyNotCleared, keyNotSaved
    }

    /// 修改端点来源时，保存前确认旧密钥已移除。
    ///
    /// 内部步骤全部走不广播写入：一次保存无论改了多少项都只在末尾广播一条
    /// （原先换 host 分支最多连发 4 条，AppStatusModel 与 AppDelegate 会连刷多遍）。
    /// 失败路径按「确实改动过状态」决定是否广播：密钥已写入 / 遗留存储已清掉都算改动。
    func saveEditedProfile(_ profile: APIProfile, key: String = "", sessionOnly: Bool = false) -> ProfileSaveResult {
        let profiles = apiProfiles
        if let index = profiles.firstIndex(where: { $0.id == profile.id }),
           !LLMProviderSupport.sameEndpointHost(profiles[index].baseURL, profile.baseURL) {
            // 新端点使用独立账号，防止写入阶段失败或退出时把新旧密钥发送到对方的端点。
            let replacement = APIProfile(apiProtocol: profile.apiProtocol, baseURL: profile.baseURL, model: profile.model)
            guard prepareAPIKey(key, for: replacement, sessionOnly: sessionOnly) else { return .keyNotSaved }
            // 新端点的密钥已经落库 / 进本次运行：即使后面失败，状态也已经变过
            var changed = !key.isEmpty
            let cleared = clearAPIKeySilently(for: profiles[index])
            changed = changed || cleared.changed
            guard cleared.success else {
                // 旧端点密钥删不掉：把刚写给新端点的密钥收回来，收回本身也算一次状态改动
                let rollback = clearAPIKeySilently(for: replacement)
                changed = changed || rollback.changed
                if changed { notifyLLMConfigChanged() }
                return .oldKeyNotCleared
            }
            var updated = profiles
            updated[index] = replacement
            writeAPIProfiles(updated)
            if activeProfileID == profile.id { writeActiveProfileID(replacement.id) }
            // 换端点会生成新 id：若它正被选作翻译模型，选择必须跟着换到新 id
            if translationProfileID == profile.id { writeTranslationProfileID(replacement.id) }
            notifyLLMConfigChanged()
            return .saved(replacement)
        }
        guard prepareAPIKey(key, for: profile, sessionOnly: sessionOnly) else { return .keyNotSaved }
        upsertProfileSilently(profile)
        if !key.isEmpty, !sessionOnly { clearSupersededLegacyKey(for: profile) }
        notifyLLMConfigChanged()
        return .saved(profile)
    }

    private func prepareAPIKey(_ key: String, for profile: APIProfile, sessionOnly: Bool) -> Bool {
        guard !key.isEmpty else { return true }
        if sessionOnly {
            sessionKeyLock.withLock { sessionKeys[profile.id] = key }
            return true
        }
        return persistAPIKey(key, for: profile)
    }

    /// 删除配置并清理其钥匙串密钥；激活项被删时切到剩余第一项（无剩余则回到系统词典兜底）
    /// 内部步骤走不广播写入，**一次删除只广播一条**（原先最多连发 4 条）。
    @discardableResult
    func deleteProfile(id: UUID) -> Bool {
        guard let profile = apiProfiles.first(where: { $0.id == id }) else { return false }
        let cleared = clearAPIKeySilently(for: profile)
        guard cleared.success else {
            // 密钥删不掉时配置必须留着（否则密钥悬空）；但遗留存储可能已先被清掉，
            // 那种半途失败确实改过状态，仍要广播一次让两页状态跟上
            if cleared.changed { notifyLLMConfigChanged() }
            return false
        }
        let remaining = apiProfiles.filter { $0.id != id }
        writeAPIProfiles(remaining)
        if activeProfileID == id { writeActiveProfileID(remaining.first?.id) }
        // 被删配置若正被选作「翻译模型」，选择随之失效并回落释义模型，
        // 否则 translationProfileID 会悬空，设置页显示一个不存在的选中项
        if translationProfileID == id { writeTranslationProfileID(nil) }
        notifyLLMConfigChanged()
        return true
    }

    /// 按生效 profile 生成钥匙串 account（"profile-<uuid>"），实现密钥按配置隔离
    static func keychainAccount(for profileID: UUID) -> String {
        "profile-\(profileID.uuidString)"
    }

    // MARK: - 遗留密钥归属（单配置时代的全局存储）

    /// 遗留全局密钥当前归属的配置 id
    private var legacyKeyOwnerID: UUID? {
        get { defaults.string(forKey: Key.legacyKeyOwnerProfileID).flatMap(UUID.init(uuidString:)) }
        set {
            if let newValue {
                defaults.set(newValue.uuidString, forKey: Key.legacyKeyOwnerProfileID)
            } else {
                defaults.removeObject(forKey: Key.legacyKeyOwnerProfileID)
            }
        }
    }

    /// 遗留全局存储（默认钥匙串 account / UserDefaults 明文）是否属于该配置。
    /// 无 owner 的历史数据一律不认（迁移会在启动或建首个配置时补上 owner），
    /// 切换生效配置时不会把 A 的遗留密钥交给 B。
    private func legacyKeyApplies(to profileID: UUID?) -> Bool {
        guard let profileID, let owner = legacyKeyOwnerID else { return false }
        return owner == profileID
    }

    private func assignLegacyKeyOwnerIfNeeded(to profileID: UUID) {
        guard legacyKeyOwnerID == nil else { return }
        if defaults.string(forKey: Key.apiKey)?.isEmpty == false ||
            secrets.read(account: Self.legacyKeychainAccount, allowInteraction: false) != .missing {
            legacyKeyOwnerID = profileID
        }
    }

    /// 清空遗留全局存储（明文 + 默认钥匙串 account + 归属记录）
    @discardableResult
    private func clearLegacyKeyStorage() -> Bool {
        guard secrets.delete(account: Self.legacyKeychainAccount) else { return false }
        defaults.removeObject(forKey: Key.apiKey)
        legacyKeyOwnerID = nil
        return true
    }

    /// 指定配置实际生效的密钥：环境变量 → 该配置自己的钥匙串 → 仅当遗留存储归属它时才回退。
    /// 供设置页「测试连接 / 拉取模型」对非生效配置也能取到正确密钥。
    func effectiveAPIKey(for profile: APIProfile?) -> String {
        if apiKeyFromEnvironment {
            return ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? ""
        }
        guard let profile else { return "" }
        return storedCredential(for: profile).key
    }

    /// 指定配置的已存密钥掩码。legacy 链（默认 account / UserDefaults 明文）只对
    /// 归属该配置时回显，否则会出现「B 显示着 A 的掩码」的误导。
    func storedKeyMask(for profile: APIProfile) -> String? {
        let key = storedCredential(for: profile).key
        return key.isEmpty ? nil : Self.mask(key)
    }

    func storedKeySource(for profile: APIProfile) -> APIKeySource {
        storedCredential(for: profile).source
    }

    func canMigrateLegacyAPIKey(for profile: APIProfile) -> Bool {
        guard legacyKeyApplies(to: profile.id),
              secrets.read(account: Self.keychainAccount(for: profile.id), allowInteraction: false) == .missing else {
            return false
        }
        let source = storedKeySource(for: profile)
        return source == .legacyUserDefaults || source == .keychain
    }

    private func storedCredential(for profile: APIProfile) -> (key: String, source: APIKeySource) {
        if let key = sessionKeyLock.withLock({ sessionKeys[profile.id] }) { return (key, .session) }
        let account = Self.keychainAccount(for: profile.id)
        switch secrets.read(account: account, allowInteraction: false) {
        case .value(let key): return (key, .keychain)
        case .inaccessible: return ("", .keychainNeedsAuthorization)
        case .missing: break
        }
        guard legacyKeyApplies(to: profile.id) else { return ("", .none) }
        switch secrets.read(account: Self.legacyKeychainAccount, allowInteraction: false) {
        case .value(let key): return (key, .keychain)
        case .inaccessible: return ("", .keychainNeedsAuthorization)
        case .missing:
            if let key = defaults.string(forKey: Key.apiKey), !key.isEmpty {
                return (key, .legacyUserDefaults)
            }
            return ("", .none)
        }
    }

    /// 清除指定配置的密钥（含归属它的遗留存储）。返回是否确认清除成功。
    /// 只在真的动过状态时广播：删除失败而什么都没改成时不再触发全量刷新（原先用 defer 无条件广播）。
    @discardableResult
    func clearAPIKey(for profile: APIProfile) -> Bool {
        let outcome = clearAPIKeySilently(for: profile)
        if outcome.changed { notifyLLMConfigChanged() }
        return outcome.success
    }

    /// 清除密钥但不广播：一次操作里的中间步骤走这里。
    /// `changed` 记录是否真的动过状态——成功删除算，先清掉了遗留存储再失败的半途路径也算，
    /// 调用方据此决定要不要广播（宁可多广播一次，也不能漏掉已经发生的改动）。
    private func clearAPIKeySilently(for profile: APIProfile) -> (success: Bool, changed: Bool) {
        var changed = false
        // 先清旧来源，避免删掉当前条目后旧值重新生效。
        if legacyKeyApplies(to: profile.id) {
            guard clearLegacyKeyStorage() else { return (false, changed) }
            changed = true
        }
        guard secrets.delete(account: Self.keychainAccount(for: profile.id)) else {
            return (false, changed)
        }
        changed = true
        _ = sessionKeyLock.withLock { sessionKeys.removeValue(forKey: profile.id) }
        return (true, changed)
    }

    // MARK: - 生效配置的只读视图（ProviderFactory / 状态页 / 测试器共用）

    /// 生效配置实际生效的密钥（读取链见 effectiveAPIKey(for:)）
    var apiKey: String { effectiveAPIKey(for: activeProfile) }

    /// 生效配置的端点/模型/协议只读视图（无配置时给安全默认值，不抛错）
    var baseURL: String { activeProfile?.baseURL ?? "" }
    var model: String { activeProfile?.model ?? "" }
    var apiProtocol: APIProtocol { activeProfile?.apiProtocol ?? .openAICompatible }

    /// 密钥是否由环境变量/.env 提供（true 时设置窗口无需回显，保存留空也不会禁用 LLM）
    var apiKeyFromEnvironment: Bool {
        !(ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "").isEmpty
    }

    /// 判定密钥实际来源，顺序同 apiKey 读取链（环境 → 该配置钥匙串 → 归属它的遗留存储 → 无）
    var apiKeySource: APIKeySource {
        if apiKeyFromEnvironment { return .environment }
        guard let profile = activeProfile else { return .none }
        return storedKeySource(for: profile)
    }

    /// 生效配置的细分可用性（状态总览与「大模型」页共用，保证两页口径一致）。
    /// LLM 是否可用的唯一判定口径就是这里的 `.ready`，不要再派生布尔别名。
    var llmStatus: LLMStatus {
        guard let profile = activeProfile else { return .notConfigured }
        return Self.llmStatus(
            baseURL: profile.baseURL, apiKey: apiKey, model: profile.model,
            apiProtocol: profile.apiProtocol
        )
    }

    /// 指定配置的可用性：判定规则与生效配置完全一致，列表行据此展示「可用 / 缺少密钥」
    func llmStatus(for profile: APIProfile) -> LLMStatus {
        Self.llmStatus(
            baseURL: profile.baseURL,
            apiKey: effectiveAPIKey(for: profile),
            model: profile.model,
            apiProtocol: profile.apiProtocol
        )
    }

    /// 纯函数版判定：先查端点/模型是否齐备，再看密钥（密钥可选协议 / 预设放行空密钥）。
    /// `apiProtocol` 可空以保持旧调用口径；传了翻译专用协议时不再依赖 baseURL 反查预设——
    /// 用户把端点改成镜像/别名地址也仍然免密钥，不会被误判成「缺少密钥」。
    static func llmStatus(
        baseURL: String, apiKey: String, model: String, apiProtocol: APIProtocol? = nil
    ) -> LLMStatus {
        let url = baseURL.trimmingCharacters(in: .whitespaces)
        let name = model.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty, !name.isEmpty else { return .notConfigured }
        if !apiKey.isEmpty { return .ready }
        if apiProtocol?.isTranslationOnly == true { return .ready }
        return ProviderPresets.matching(baseURL: url)?.apiKeyOptional == true ? .ready : .missingKey
    }

    /// 纯函数版判定，供单元测试（apiKey 读取链涉及环境变量/钥匙串，不便于测试隔离）
    static func isLLMReady(baseURL: String, apiKey: String, model: String) -> Bool {
        llmStatus(baseURL: baseURL, apiKey: apiKey, model: model) == .ready
    }

    // MARK: - 设置页快照

    /// 「大模型」设置页一次读取的配置视图。
    /// 列表每行都要查密钥来源与可用性，若逐行调用 apiProfiles / storedKeySource，
    /// 一次渲染就是 3N+ 次 JSON 解码与钥匙串读取；这里只解码一次、每行算一次，
    /// SwiftUI body 里不得再做全量派生。
    struct ProfileSnapshot {
        /// 列表单行的派生信息：状态与密钥都已算好，渲染时不再触达 AppConfig
        struct Row {
            let profile: APIProfile
            /// 是否当前生效
            let isActive: Bool
            /// 该配置的可用性（判定规则与生效配置一致）
            let status: AppConfig.LLMStatus
            /// 该配置的已存密钥来源（不含环境变量）
            let keySource: AppConfig.APIKeySource
            /// 已存密钥掩码；nil = 没有密钥
            let keyMask: String?
            /// 是否已有可用密钥（已存，或环境变量对所有配置生效）
            let hasStoredKey: Bool
        }

        /// 当前生效配置；nil = 没有任何配置
        let activeProfile: APIProfile?
        /// 已配置列表（含每行派生信息），顺序与持久化一致
        let rows: [Row]
        /// 生效配置的可用性
        let llmStatus: AppConfig.LLMStatus
        /// 生效配置的密钥来源
        let keySource: AppConfig.APIKeySource
        /// 生效配置的掩码密钥；nil = 没有密钥
        let maskedKey: String?
        /// 密钥由环境变量 / .env 提供（对所有配置优先生效，此时无需授权）
        let apiKeyFromEnvironment: Bool

        /// 需要用户重新授权钥匙串的配置（环境变量提供密钥时无需授权）
        var authorizationPending: [Row] {
            guard !apiKeyFromEnvironment else { return [] }
            return rows.filter { $0.keySource == .keychainNeedsAuthorization }
        }
    }

    /// 一次读出生效配置、配置列表及各行的密钥来源 / 可用性（apiProfiles 只解码一次）
    func profileSnapshot() -> ProfileSnapshot {
        let profiles = apiProfiles
        let selectedID = activeProfileID
        let active = profiles.first(where: { $0.id == selectedID }) ?? profiles.first
        let fromEnvironment = apiKeyFromEnvironment
        // 与 effectiveAPIKey(for:) 同一优先级：环境变量对所有配置优先生效
        let environmentKey = fromEnvironment
            ? (ProcessInfo.processInfo.environment["CLICKTOKNOW_API_KEY"] ?? "")
            : nil

        let rows = profiles.map { profile -> ProfileSnapshot.Row in
            let credential = storedCredential(for: profile)
            let key = environmentKey ?? credential.key
            return ProfileSnapshot.Row(
                profile: profile,
                isActive: profile.id == active?.id,
                status: Self.llmStatus(
                    baseURL: profile.baseURL, apiKey: key, model: profile.model,
                    apiProtocol: profile.apiProtocol
                ),
                keySource: credential.source,
                keyMask: credential.key.isEmpty ? nil : Self.mask(credential.key),
                hasStoredKey: !credential.key.isEmpty || fromEnvironment
            )
        }

        let activeCredential = active.map { storedCredential(for: $0) }
        let activeKey = environmentKey ?? activeCredential?.key ?? ""
        return ProfileSnapshot(
            activeProfile: active,
            rows: rows,
            llmStatus: Self.llmStatus(
                baseURL: active?.baseURL ?? "", apiKey: activeKey, model: active?.model ?? "",
                apiProtocol: active?.apiProtocol
            ),
            keySource: fromEnvironment ? .environment : (activeCredential?.source ?? .none),
            maskedKey: activeKey.isEmpty ? nil : Self.mask(activeKey),
            apiKeyFromEnvironment: fromEnvironment
        )
    }

    /// 生效配置的掩码密钥（前4后4，如 sk-a••••3456）；未配置密钥时为 nil。UI/日志一律不回显完整密钥。
    var maskedAPIKey: String? {
        let key = apiKey
        guard !key.isEmpty else { return nil }
        return Self.mask(key)
    }

    /// 掩码规则：长度 > 8 保留前4后4，否则整体打点
    static func mask(_ key: String) -> String {
        guard key.count > 8 else { return String(repeating: "•", count: key.count) }
        return "\(key.prefix(4))••••\(key.suffix(4))"
    }

    /// 为生效配置保存或清除密钥。
    @discardableResult
    func setAPIKey(_ value: String) -> Bool {
        guard let profile = activeProfile else {
            // 没有生效配置时无处归属：不写全局明文（否则会被下个新建配置继承）
            if !value.isEmpty {
                Log.config.warning("尚无生效 API 配置，密钥未保存")
                return false
            }
            return clearLegacyKeyStorage()
        }
        return setAPIKey(value, for: profile)
    }

    /// 保存失败时由用户决定是否仅在本次运行中使用。
    @discardableResult
    func setAPIKey(_ value: String, for profile: APIProfile) -> Bool {
        guard !value.isEmpty else { return clearAPIKey(for: profile) }
        guard persistAPIKey(value, for: profile) else { return false }
        clearSupersededLegacyKey(for: profile)
        notifyLLMConfigChanged()
        return true
    }

    private func persistAPIKey(_ value: String, for profile: APIProfile) -> Bool {
        guard secrets.save(value, account: Self.keychainAccount(for: profile.id)) else { return false }
        _ = sessionKeyLock.withLock { sessionKeys.removeValue(forKey: profile.id) }
        return true
    }

    private func clearSupersededLegacyKey(for profile: APIProfile) {
        if legacyKeyApplies(to: profile.id) {
            defaults.removeObject(forKey: Key.apiKey)
            clearLegacyKeyStorage()
        }
    }

    /// 用户主动授权时重试读取，并在可行时迁移归属该配置的旧密钥。
    /// 只在真的改变状态时广播（此前处于「需要授权」态，或把遗留密钥迁入了配置自己的条目）。
    @discardableResult
    func authorizeAPIKey(for profile: APIProfile) -> Bool {
        let outcome = authorizeAPIKeySilently(for: profile)
        if outcome.changed { notifyLLMConfigChanged() }
        return outcome.authorized
    }

    /// 单个配置的授权（不广播）：批量授权靠它把 N 条广播收敛成一条。
    private func authorizeAPIKeySilently(for profile: APIProfile) -> (authorized: Bool, changed: Bool) {
        // 授权前的来源：只有此前不是「已可读」时才可能因为这次读取而改变状态
        let before = storedKeySource(for: profile)
        let account = Self.keychainAccount(for: profile.id)
        switch secrets.read(account: account, allowInteraction: true) {
        case .value: return (true, before != .keychain)
        case .inaccessible: return (false, false)
        case .missing: break
        }
        guard legacyKeyApplies(to: profile.id) else { return (false, false) }
        let key: String
        switch secrets.read(account: Self.legacyKeychainAccount, allowInteraction: true) {
        case .value(let value): key = value
        case .inaccessible: return (false, false)
        case .missing: key = defaults.string(forKey: Key.apiKey) ?? ""
        }
        guard !key.isEmpty else { return (false, false) }
        guard persistAPIKey(key, for: profile) else { return (false, false) }
        clearSupersededLegacyKey(for: profile)
        // 密钥迁入配置自己的条目、遗留存储被清掉：状态必然变化
        return (true, true)
    }

    /// 一键授权全部配置的密钥：钥匙串聚合存储后系统只需授权一条条目，
    /// 首个配置触发系统弹窗，其余配置直接命中已转正的缓存，不再挨个弹窗。
    /// 返回是否所有配置都已脱离「需要授权」态（从未存过密钥的配置不算失败）。
    /// 整批只在真的改动过状态时广播**一条**：逐个广播会让 AppStatusModel / AppDelegate 连刷 N 遍。
    @discardableResult
    func authorizeAllAPIKeys() -> Bool {
        var changed = false
        for profile in apiProfiles {
            if authorizeAPIKeySilently(for: profile).changed { changed = true }
        }
        if changed { notifyLLMConfigChanged() }
        return !apiProfiles.contains { storedKeySource(for: $0) == .keychainNeedsAuthorization }
    }

    /// 启动时迁移旧端点并确定密钥归属。钥匙串写入延后至用户操作。
    func migrateLegacyConfigIfNeeded() {
        if apiProfiles.isEmpty {
            let legacyURL = (defaults.string(forKey: Key.baseURL) ?? "")
                .trimmingCharacters(in: .whitespaces)
            let legacyModel = (defaults.string(forKey: Key.model) ?? "")
                .trimmingCharacters(in: .whitespaces)
            if !legacyURL.isEmpty || !legacyModel.isEmpty {
                let legacyProtocol = defaults.string(forKey: Key.apiProtocol)
                    .flatMap(APIProtocol.init(rawValue:)) ?? .openAICompatible
                let profile = APIProfile(
                    apiProtocol: legacyProtocol, baseURL: legacyURL, model: legacyModel
                )
                apiProfiles = [profile]
                activeProfileID = profile.id
                Log.config.info("单配置已迁移为 API 配置列表（1 项）")
            }
            // 端点三键无论是否建出 profile 都不再读写（profile 已成为唯一事实来源）
            defaults.removeObject(forKey: Key.baseURL)
            defaults.removeObject(forKey: Key.model)
            defaults.removeObject(forKey: Key.apiProtocol)
        }
        if let profile = activeProfile { assignLegacyKeyOwnerIfNeeded(to: profile.id) }
    }

    // MARK: - 释义偏好（模板 / 语言 / 自定义提示词 / 流式）

    var explanationStyle: ExplanationStyle {
        get { defaults.string(forKey: Key.explanationStyle).flatMap(ExplanationStyle.init(rawValue:)) ?? .technical }
        set {
            guard newValue != explanationStyle else { return }
            defaults.set(newValue.rawValue, forKey: Key.explanationStyle)
            notifyLLMConfigChanged()
        }
    }

    /// 释义输出语言（默认跟随模板）；参与缓存键与历史指纹，变更后广播令旧缓存失效
    var outputLanguage: OutputLanguage {
        get { defaults.string(forKey: Key.outputLanguage).flatMap(OutputLanguage.init(rawValue:)) ?? .auto }
        set {
            guard newValue != outputLanguage else { return }
            defaults.set(newValue.rawValue, forKey: Key.outputLanguage)
            notifyLLMConfigChanged()
        }
    }

    /// 自定义提示词上限（按字符）：附加要求而非完整提示词，过长会挤掉模板的格式约束
    static let customPromptLimit = 500

    /// 用户自定义提示词：附加在所选模板系统提示词之后的额外要求；空串 = 未启用。
    /// 写入时去首尾空白并截断到上限；与模板/语言一样参与缓存键，变更后广播。
    var customPrompt: String {
        get { defaults.string(forKey: Key.customPrompt) ?? "" }
        set {
            let trimmed = String(newValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.customPromptLimit))
            guard trimmed != customPrompt else { return }
            defaults.set(trimmed, forKey: Key.customPrompt)
            notifyLLMConfigChanged()
        }
    }

    var streamsLLMResults: Bool {
        get { defaults.object(forKey: Key.streamsLLMResults) as? Bool ?? true }
        set {
            guard newValue != streamsLLMResults else { return }
            defaults.set(newValue, forKey: Key.streamsLLMResults)
            notifyLLMConfigChanged()
        }
    }

    /// 翻译结果是否在译文上方显示原文（默认开启；只对长文本 / 文章生效，短词由标题行承担）。
    /// 纯展示开关：不改请求、不进缓存键与历史，因此刻意不广播（参照 `showsFollowUpPrompt`）——
    /// 每次查询开始时读取，改完下一次查询即生效，也不会打断正在展示的弹窗。
    var showsTranslationOriginal: Bool {
        get { defaults.object(forKey: Key.showsTranslationOriginal) as? Bool ?? true }
        set {
            guard newValue != showsTranslationOriginal else { return }
            defaults.set(newValue, forKey: Key.showsTranslationOriginal)
        }
    }

    // MARK: - 翻译模型（可与释义模型拆分）

    /// 翻译是否使用独立模型（默认关闭：与释义共用生效配置，升级用户行为不变）。
    /// 它决定翻译请求实际发往哪个端点 / 模型，会改变释义内容，因此写入即广播
    /// `llmConfigChangedNotification`（AppDelegate 清缓存、收掉正在展示的旧结果），
    /// 不适用纯 UI 开关的免广播通道。
    var usesSeparateTranslationModel: Bool {
        get { defaults.object(forKey: Key.usesSeparateTranslationModel) as? Bool ?? false }
        set {
            guard newValue != usesSeparateTranslationModel else { return }
            defaults.set(newValue, forKey: Key.usesSeparateTranslationModel)
            notifyLLMConfigChanged()
        }
    }

    /// 独立翻译模型选中的配置 id；nil = 未选择（跟随释义模型）。
    /// 与开关一样影响翻译请求的目标端点，写入即广播。
    var translationProfileID: UUID? {
        get { defaults.string(forKey: Key.translationProfileID).flatMap(UUID.init(uuidString:)) }
        set {
            guard newValue != translationProfileID else { return }
            writeTranslationProfileID(newValue)
            notifyLLMConfigChanged()
        }
    }

    /// 不广播地写翻译配置 id（语义同 `writeAPIProfiles`；公开 setter 仍是「值变化才广播」）
    private func writeTranslationProfileID(_ value: UUID?) {
        defaults.set(value?.uuidString, forKey: Key.translationProfileID)
    }

    /// 独立翻译配置：开关关闭、未选择或选中项已被删除时为 nil（调用方据此回落生效配置）。
    /// 只有「开关打开 + 选中项仍存在」两个条件同时成立才算真正拆分，避免残留 id 改变行为。
    var translationProfile: APIProfile? {
        guard usesSeparateTranslationModel, let id = translationProfileID else { return nil }
        return apiProfiles.first { $0.id == id }
    }

    /// 翻译实际使用的配置：独立翻译模型可用时用它，否则跟随生效配置
    var effectiveTranslationProfile: APIProfile? { translationProfile ?? activeProfile }

    /// 指定配置的翻译可用性（判定口径与 `llmStatus` 完全一致）
    func translationLLMStatus(for profile: APIProfile) -> LLMStatus {
        Self.llmStatus(
            baseURL: profile.baseURL,
            apiKey: effectiveAPIKey(for: profile),
            model: profile.model,
            apiProtocol: profile.apiProtocol
        )
    }

    /// 当前翻译模型的可用性（「翻译模型」设置分区据此提示缺密钥 / 缺配置）
    var translationLLMStatus: LLMStatus {
        guard let profile = effectiveTranslationProfile else { return .notConfigured }
        return translationLLMStatus(for: profile)
    }

    // MARK: - 对选中内容提问

    /// 追问快捷词上限（条数 / 文案字数 / 提示词字数）。按钮太多会把面板挤高，
    /// 提示词过长会稀释问题的权重。
    static let followUpShortcutsLimit = 8
    static let followUpTitleLimit = 20
    static let followUpPromptLimit = 300

    /// 释义弹窗是否显示「提问」入口（默认关闭，保持升级前的体验不变）。
    /// 纯 UI 开关：不改变释义内容，因此不进缓存键；也刻意不发 llmConfigChanged 广播——
    /// 那会让 AppDelegate 清空缓存并关闭弹窗，对一个只影响按钮显隐的开关过重。
    /// 弹窗在每次展示时按需读取，设置页切换后下一次查询即生效。
    var showsFollowUpPrompt: Bool {
        get { defaults.object(forKey: Key.showsFollowUpPrompt) as? Bool ?? false }
        set {
            guard newValue != showsFollowUpPrompt else { return }
            defaults.set(newValue, forKey: Key.showsFollowUpPrompt)
        }
    }

    /// 追问面板是否常驻（默认开启：问完点别处不消失，能一边读回答一边操作别的应用；
    /// 关掉则恢复「点外部即关」的轻量行为）。
    /// 常驻时连底下的释义弹窗一起按住——释义一关，追问面板会因为素材失效被连带关掉，
    /// 只让面板忽略外部点击解决不了「点一下别处全没了」。
    /// 同样是纯 UI 开关：不改变释义内容、不进缓存键、不发 llmConfigChanged 广播；
    /// 面板与弹窗在判定时实时读取，设置页切完立即生效。
    var pinsFollowUpPanel: Bool {
        get { defaults.object(forKey: Key.pinsFollowUpPanel) as? Bool ?? true }
        set {
            guard newValue != pinsFollowUpPanel else { return }
            defaults.set(newValue, forKey: Key.pinsFollowUpPanel)
        }
    }

    /// 追问回传给模型的默认历史轮数
    static let defaultFollowUpHistoryTurns = 8
    /// 可输入范围：0 = 每问独立、不带上文；上限给到手输足够大，不再用「20 轮」这种硬顶卡住用户。
    /// 真正的护栏是 `FollowUpPrompt.maxHistoryCharacters` 字符预算——轮数再多也只回传预算内的最近若干轮，
    /// 不会让 token 与延迟随设置值无限膨胀。
    static let followUpHistoryTurnsRange = 0...9999

    /// 追问面板每次请求回传的已往问答轮数（默认 8）。
    /// 与入口开关同属纯行为开关：不改变释义内容、不进释义缓存键（追问本就不进缓存），
    /// 因此刻意不广播——面板在每次发送时实时读取，改完下一问即生效，也不会打断正在展示的弹窗。
    /// 手改持久化值越界时按 `followUpHistoryTurnsRange` 收敛，负数不会变成「全部回传」。
    var followUpHistoryTurns: Int {
        get {
            guard let stored = defaults.object(forKey: Key.followUpHistoryTurns) as? Int else {
                return Self.defaultFollowUpHistoryTurns
            }
            return Self.clampedFollowUpHistoryTurns(stored)
        }
        set {
            let clamped = Self.clampedFollowUpHistoryTurns(newValue)
            guard clamped != followUpHistoryTurns else { return }
            defaults.set(clamped, forKey: Key.followUpHistoryTurns)
        }
    }

    /// 轮数收敛（读侧兜底手改损坏值）：低于下限归 0，高于上限截断
    static func clampedFollowUpHistoryTurns(_ value: Int) -> Int {
        min(max(value, followUpHistoryTurnsRange.lowerBound), followUpHistoryTurnsRange.upperBound)
    }

    /// 追问面板的快捷提示词列表（JSON 持久化）；未设置或数据损坏时回落默认四条。
    /// 写入时去空白、丢弃文案或提示词为空的条目并截断到上限，读取侧再兜底一次防手改损坏。
    var followUpShortcuts: [FollowUpShortcut] {
        get {
            guard let data = defaults.data(forKey: Key.followUpShortcuts),
                  let decoded = try? JSONDecoder().decode([FollowUpShortcut].self, from: data) else {
                return FollowUpShortcut.defaultShortcuts
            }
            return Self.normalizedShortcuts(decoded)
        }
        set {
            defaults.set(try? JSONEncoder().encode(Self.normalizedShortcuts(newValue)), forKey: Key.followUpShortcuts)
        }
    }

    /// 快捷词规范化：去空白、截断、去重 id、丢弃空条目、限制条数
    static func normalizedShortcuts(_ items: [FollowUpShortcut]) -> [FollowUpShortcut] {
        var seen = Set<UUID>()
        var result: [FollowUpShortcut] = []
        for item in items {
            let title = String(item.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(followUpTitleLimit))
            let prompt = String(item.prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(followUpPromptLimit))
            guard !title.isEmpty, !prompt.isEmpty, seen.insert(item.id).inserted else { continue }
            result.append(FollowUpShortcut(id: item.id, title: title, prompt: prompt))
            guard result.count < followUpShortcutsLimit else { break }
        }
        return result
    }

    // MARK: - 界面入口（程序坞图标）

    /// 是否在程序坞中显示应用图标（默认显示，升级用户行为不变）。
    /// 关闭后激活策略切到 `.accessory`：程序坞与 ⌘Tab 里都不再有本应用，
    /// 菜单栏图标是唯一入口（设置 / 历史记录 / 退出都还在那里）。
    /// 纯 UI 开关：不改变释义内容、不进缓存键，因此刻意不发 llmConfigChangedNotification——
    /// 那会让 AppDelegate 清空缓存并关掉正在展示的弹窗；只发专用广播供 AppDelegate 切策略。
    var showsDockIcon: Bool {
        get { defaults.object(forKey: Key.showsDockIcon) as? Bool ?? true }
        set {
            guard newValue != showsDockIcon else { return }
            defaults.set(newValue, forKey: Key.showsDockIcon)
            NotificationCenter.default.post(name: Self.dockIconVisibilityChangedNotification, object: self)
        }
    }

    // MARK: - 划词弹窗

    /// 划词弹窗开关变更后广播；AppDelegate 监听以「开 = 装鼠标监听，关 = 拆监听并收起已展示的划词弹窗」。
    /// 刻意用专用通知而不复用 `llmConfigChangedNotification`：开关只新增一条触发入口，
    /// 不改变任何释义内容、不进缓存键，若发 llmConfigChanged 会清空查询缓存并关掉正在展示的结果弹窗。
    static let selectionPopupSettingsChangedNotification = Notification.Name("ctkSelectionPopupSettingsChanged")

    /// 是否启用划词弹窗（默认关闭：升级用户行为与升级前完全一致，不注册任何鼠标监听、零触发）
    var selectionPopupEnabled: Bool {
        get { defaults.object(forKey: Key.selectionPopupEnabled) as? Bool ?? false }
        set {
            guard newValue != selectionPopupEnabled else { return }
            defaults.set(newValue, forKey: Key.selectionPopupEnabled)
            NotificationCenter.default.post(name: Self.selectionPopupSettingsChangedNotification, object: self)
        }
    }

    /// 触发划词弹窗所需的最少字符数（按 grapheme 计，去首尾空白后比较）
    static let defaultSelectionPopupMinLength = 2
    /// 可配置范围：1…20。不给 0——空选区本来就读不到文本，不靠「最小字数 = 0」来表达
    static let selectionPopupMinLengthRange = 1...20

    /// 「最小字数」设置（默认 2）。
    /// 与开关不同，setter 刻意不广播：触发器在每次判定时实时读取（参照 `pinsFollowUpPanel` 模式），
    /// 拖滑杆的每个中间值都广播只会带来无意义的通知风暴，也不会改变任何已展示内容。
    var selectionPopupMinLength: Int {
        get {
            guard let stored = defaults.object(forKey: Key.selectionPopupMinLength) as? Int else {
                return Self.defaultSelectionPopupMinLength
            }
            return Self.clampedSelectionPopupMinLength(stored)
        }
        set {
            let clamped = Self.clampedSelectionPopupMinLength(newValue)
            guard clamped != selectionPopupMinLength else { return }
            defaults.set(clamped, forKey: Key.selectionPopupMinLength)
        }
    }

    /// 最小字数收敛（读侧兜底手改损坏值）：低于下限归 1，高于上限截断到 20
    static func clampedSelectionPopupMinLength(_ value: Int) -> Int {
        min(max(value, selectionPopupMinLengthRange.lowerBound), selectionPopupMinLengthRange.upperBound)
    }

    // MARK: - 隐私与历史

    var localDictionaryOnly: Bool {
        get { defaults.bool(forKey: Key.localDictionaryOnly) }
        set { setPrivacyFlag(newValue, forKey: Key.localDictionaryOnly, previous: localDictionaryOnly) }
    }

    var sendsQueryContext: Bool {
        get { defaults.object(forKey: Key.sendsQueryContext) as? Bool ?? true }
        set { setPrivacyFlag(newValue, forKey: Key.sendsQueryContext, previous: sendsQueryContext) }
    }

    /// 选区前后文各截取的默认字符数（与 `AXSelectionReader` 的取词默认值同源）
    static let defaultContextCharacterLimit = 200
    /// 可配置范围：0 = 不取前后文（但选中文字仍会发送）；上限 2000 字符足够覆盖段落级语境
    static let contextCharacterLimitRange = 0...2000

    /// 上下文取词长度：选区前后各截取多少个字符。
    /// 它改变实际发送给模型的内容（因而进入缓存键），不是纯 UI 开关：
    /// 写入后与其它隐私开关一样广播，让 AppDelegate 清空缓存并收掉按旧上下文查出的弹窗。
    /// 手改持久化值越界时按 `contextCharacterLimitRange` 收敛。
    var contextCharacterLimit: Int {
        get {
            guard let stored = defaults.object(forKey: Key.contextCharacterLimit) as? Int else {
                return Self.defaultContextCharacterLimit
            }
            return Self.clampedContextCharacterLimit(stored)
        }
        set {
            let clamped = Self.clampedContextCharacterLimit(newValue)
            guard clamped != contextCharacterLimit else { return }
            defaults.set(clamped, forKey: Key.contextCharacterLimit)
            NotificationCenter.default.post(name: Self.privacyChangedNotification, object: self)
        }
    }

    static func clampedContextCharacterLimit(_ value: Int) -> Int {
        min(max(value, contextCharacterLimitRange.lowerBound), contextCharacterLimitRange.upperBound)
    }

    /// 历史保留条数（默认 500；只接受 HistoryRetention 档位，损坏值回落到默认档）。
    /// 裁剪由设置页在写入后自行调用 HistoryStore.applyRetentionLimit 完成，无需广播。
    var historyRetentionLimit: Int {
        get {
            guard let stored = defaults.object(forKey: Key.historyRetentionLimit) as? Int else {
                return HistoryRetention.defaultLimit
            }
            return HistoryRetention.clamped(stored)
        }
        set {
            let clamped = HistoryRetention.clamped(newValue)
            guard clamped != historyRetentionLimit else { return }
            defaults.set(clamped, forKey: Key.historyRetentionLimit)
        }
    }

    /// 是否优先复用本地历史释义（关闭保存历史时即使开着也不复用，但不删除已有记录）
    var reusesQueryHistory: Bool {
        get { defaults.object(forKey: Key.reusesQueryHistory) as? Bool ?? true }
        set { setPrivacyFlag(newValue, forKey: Key.reusesQueryHistory, previous: reusesQueryHistory) }
    }

    var recordsQueryHistory: Bool {
        get { defaults.object(forKey: Key.recordsQueryHistory) as? Bool ?? true }
        set { setPrivacyFlag(newValue, forKey: Key.recordsQueryHistory, previous: recordsQueryHistory) }
    }

    private func setPrivacyFlag(_ value: Bool, forKey key: String, previous: Bool) {
        guard previous != value else { return }
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: Self.privacyChangedNotification, object: self)
    }

    // MARK: - 应用黑名单

    /// 内置黑名单：密码/密钥管理类应用永不抓取，选中文本不离开本机、也不进剪贴板
    static let builtInBlacklistedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
    ]

    /// 生效黑名单 = 内置 + 用户追加（`defaults write ClickToKnow blacklistedBundleIDs -array com.xxx.app`）
    var blacklistedBundleIDs: Set<String> {
        Self.builtInBlacklistedBundleIDs.union(customBlacklistedBundleIDs)
    }

    var customBlacklistedBundleIDs: [String] {
        get {
            let ids = defaults.stringArray(forKey: Key.blacklistedBundleIDs) ?? []
            return Self.normalizedBundleIDs(ids)
        }
        set {
            let ids = Self.normalizedBundleIDs(newValue)
            guard ids != customBlacklistedBundleIDs else { return }
            defaults.set(ids, forKey: Key.blacklistedBundleIDs)
            NotificationCenter.default.post(name: Self.privacyChangedNotification, object: self)
        }
    }

    private static func normalizedBundleIDs(_ ids: [String]) -> [String] {
        Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .subtracting(builtInBlacklistedBundleIDs).subtracting([""]).sorted()
    }

    // MARK: - 快捷键

    /// 当前热键绑定；无持久化值时返回默认 ⌥⌘K。
    /// setter 只负责持久化 + 广播；注册是否生效由 SelectionMonitor.reloadHotKey 试注册先行决定，
    /// 因此调用顺序必须是「试注册成功 → 再赋值持久化」。
    var hotKeyBinding: HotKeyBinding {
        get {
            guard defaults.object(forKey: Key.hotKeyKeyCode) != nil else {
                return CarbonKeyTranslator.defaultBinding
            }
            let binding = HotKeyBinding(
                keyCode: UInt32(defaults.integer(forKey: Key.hotKeyKeyCode)),
                carbonModifiers: UInt32(defaults.integer(forKey: Key.hotKeyModifiers))
            )
            // 持久化值可能被手改或损坏；缺 ⌘/⌥/⌃ 的绑定会注册成全局裸键，抢占所有输入
            guard CarbonKeyTranslator.hasRequiredModifier(binding.carbonModifiers) else {
                return CarbonKeyTranslator.defaultBinding
            }
            return binding
        }
        set {
            defaults.set(Int(newValue.keyCode), forKey: Key.hotKeyKeyCode)
            defaults.set(Int(newValue.carbonModifiers), forKey: Key.hotKeyModifiers)
            NotificationCenter.default.post(name: Self.hotKeyBindingChangedNotification, object: newValue)
        }
    }
}
