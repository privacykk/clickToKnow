import AppKit
import ApplicationServices
import Combine
import CoreServices
import ServiceManagement

/// 辅助功能授权修复的结果：状态页据此决定是否显示提示以及用哪种级别显示。
/// 失败时附带已脱敏限长的说明文案，不再只写日志让用户面对「点了没反应」。
enum AccessibilityRepairOutcome: Equatable {
    /// TCC 旧条目已重置，并已触发系统授权提示
    case reset
    /// 重置失败：附带原因是 tccutil 的 stderr（脱敏限长）或执行异常说明
    case resetFailed(String)
    /// 当前进程没有 bundle id（裸可执行文件 / 测试进程），无法按 bundle id 重置
    case noBundleID

    /// tccutil 报 -10814（LaunchServices 不认识该 bundle id）时的指引文案；
    /// 状态页据此把它当作中性提示而非错误（用户只需先启动一次应用）
    static let applicationNotRegisteredMessage = "系统尚未登记本应用，请先从「应用程序」启动一次，再点「修复授权」。"
}

/// 运行时状态聚合：SwiftUI 设置页与菜单栏菜单的共同数据源。
/// 只负责「读状态 + 轮询生命周期」，不修改任何配置；轮询 Timer 仅在监控开启期间存在。
@MainActor
final class AppStatusModel: ObservableObject {
    /// 辅助功能授权状态：已授权 / 未授权 / 曾授权但签名变更后失效（覆盖安装的典型症状）
    @Published private(set) var accessibilityState: AccessibilityPermissionState = .notGranted
    /// 辅助功能是否已授权（三态里的可用态，UI 大量沿用此判断）
    var accessibilityGranted: Bool { accessibilityState == .granted }
    /// 当前生效快捷键绑定
    @Published private(set) var hotKeyBinding = CarbonKeyTranslator.defaultBinding
    /// 热键是否注册成功
    @Published private(set) var hotKeyRegistered = false
    /// 取词已暂停（菜单栏开关）：此时 hotKeyRegistered 必为 false，展示层应优先显示「已暂停」而非「注册失败」
    @Published private(set) var hotKeyPaused = false
    @Published private(set) var localDictionaryOnly = false
    /// LLM 细分配置状态：未配置 / 已配置但缺密钥 / 可用（状态总览与「大模型」页共用）
    @Published private(set) var llmStatus: AppConfig.LLMStatus = .notConfigured
    /// 当前生效的模型名；空串 = 尚无配置
    @Published private(set) var activeModel = ""
    /// 当前生效配置的端点（未配置为空串）
    @Published private(set) var activeBaseURL = ""
    /// 当前生效配置的协议名（未配置为空串）
    @Published private(set) var activeProtocolName = ""
    /// 已保存的 API 配置数量（0 = 从未配置过）
    @Published private(set) var profileCount = 0
    /// 密钥实际来源（环境/钥匙串/遗留明文/无）
    @Published private(set) var keySource: AppConfig.APIKeySource = .none
    /// 掩码后的密钥（未配置为 nil）
    @Published private(set) var maskedKey: String?
    /// 最近一次「修复授权」的结果：按钮路径与启动自动修复共用同一份来源，
    /// 状态页据此显示失败原因（避免自动修复吞掉结果让用户无感知）；用户授权成功后清空
    @Published private(set) var lastRepairOutcome: AccessibilityRepairOutcome?

    /// LLM 配置变更监听：任意页面保存/切换/删除配置后立即刷新，两页状态不会再各说各话
    private var llmConfigObserver: NSObjectProtocol?

    /// 读取热键真实注册状态；AppDelegate 装配完成后注入
    weak var selectionMonitor: SelectionMonitor?

    /// 配置来源：生产恒为 `AppConfig.shared`。
    /// 抽成闭包只为让单测能注入隔离配置（真实单例用的是真钥匙串与真 plist，不可断言）；
    /// 默认值保证既有构造与行为完全不变。
    var configProvider: () -> AppConfig = { AppConfig.shared }

    // MARK: - 修复授权的可注入依赖
    // 单测通过替换这些闭包，保证「重置 → 提示 → 打开面板」的编排可以验证而不触碰真实 TCC / AX 弹窗。

    /// 执行 `tccutil reset Accessibility <bundleID>`，返回退出码与 stderr；无法启动进程时返回 nil
    var runTCCUtil: (String) -> (status: Int32, stderr: String)? = { bundleID in
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = ["reset", "Accessibility", bundleID]
        let pipe = Pipe()
        task.standardError = pipe
        task.standardOutput = Pipe() // 丢弃 stdout，避免管道写满阻塞子进程
        do {
            try task.run()
        } catch {
            return nil
        }
        // tccutil 是毫秒级的本地命令，同步等待可保证「重置完成再弹授权」的顺序
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    /// 当前进程的 bundle id；测试注入 nil 覆盖「裸可执行文件」分支
    var bundleIDProvider: () -> String? = { Bundle.main.bundleIdentifier }
    /// 触发系统辅助功能授权提示
    var promptAccessibility: () -> Void = {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
    /// 打开「系统设置 → 隐私与安全 → 辅助功能」面板
    var openAccessibilitySettings: () -> Void = { SystemSettingsOpener.openAccessibility() }
    /// 查询当前进程是否已获辅助功能信任；默认读系统，测试注入固定值避免宿主授权状态影响用例
    var isTrusted: () -> Bool = { AXIsProcessTrusted() }
    /// 向 LaunchServices 登记应用（best-effort）：测试注入空实现避免影响宿主
    var registerApplicationBundle: (URL) -> Void = { url in
        // 返回值不处理：登记失败只是让 tccutil 可能报 -10814，后续有针对性提示。
        // 该 SDK 把 flags 参数桥接为 Bool，传 true 让覆盖安装到同一路径时强制刷新登记
        _ = LSRegisterURL(url as CFURL, true)
    }

    /// 授权记录：用「上次确认授权时的签名」识别覆盖安装导致的授权失效
    private let grantRecord: AccessibilityGrantRecord

    private var pollTimer: Timer?

    init(grantRecord: AccessibilityGrantRecord = AccessibilityGrantRecord()) {
        self.grantRecord = grantRecord
        llmConfigObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    deinit {
        if let llmConfigObserver {
            NotificationCenter.default.removeObserver(llmConfigObserver)
        }
    }

    /// 打包成 .app 时读 Info.plist 的 CFBundleShortVersionString（由 Scripts/package.sh 注入）；
    /// 裸可执行（swift run）没有 bundle 信息，回退 dev 标识
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.2.1-dev"
    }

    /// 可执行文件绝对路径（解析符号链接），供排查裸可执行文件的辅助功能授权问题：
    /// 权限按进程路径记录，swift run 重新编译后路径虽同但二进制已变，授权可能失效
    let executablePath: String = AppStatusModel.resolveExecutablePath()

    /// 开启 1s 轮询（幂等）。设置窗口成为 key / 状态 Tab 出现时调用。
    func startMonitoring() {
        refresh()
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    /// 关闭 1s 轮询（窗口关闭 / 状态 Tab 消失时调用）
    func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 诊断报告：状态汇总文本，供「导出诊断信息」按钮落盘。
    /// 密钥只含掩码与来源，绝不包含明文；日志可用 `log show --predicate 'subsystem == "ClickToKnow"'` 单独收集。
    func diagnosticReport() -> String {
        """
        ClickToKnow 诊断报告
        生成时间：\(Date().formatted(date: .complete, time: .standard))
        版本：\(Self.version)
        可执行路径：\(executablePath)
        辅助功能权限：\(self.accessibilityDiagnosticSummary)
        快捷键：\(hotKeyBinding.displayString)（\(hotKeyPaused ? "已暂停" : (hotKeyRegistered ? "已注册" : "注册失败"))）
        释义来源：\(llmDiagnosticSummary)
        API Key：\(maskedKey ?? "未配置")（来源：\(keySource.rawValue)）
        开机自启：\(SMAppService.mainApp.status == .enabled ? "已开启" : "未开启")
        历史记录：\(HistoryStore.shared.entries.count) 条
        取词路径：AX 直读优先，⌘C 兜底
        """
    }

    /// 诊断报告里的释义来源一句话（区分「未配置」与「已配置但缺密钥」）
    private var llmDiagnosticSummary: String {
        if localDictionaryOnly { return "系统词典（仅本地查询）" }
        switch llmStatus {
        case .ready:
            return "大模型 · \(activeModel)"
        case .missingKey:
            if keySource == .keychainNeedsAuthorization { return "密钥需要授权（当前使用系统词典）" }
            return "已配置「\(activeModel)」但缺少 API Key（当前回落系统词典）"
        case .notConfigured:
            return "系统词典（未配置 LLM）"
        }
    }

    /// 诊断报告里的权限结论（三态区分，覆盖安装失效能一眼看出）
    private var accessibilityDiagnosticSummary: String {
        switch accessibilityState {
        case .granted: return "已授权"
        case .notGranted: return "未授权"
        case .invalidated: return "已授权但当前签名与授权记录不一致（覆盖安装后失效，需重新授权）"
        }
    }

    /// 修复「系统设置里仍列着、却显示未授权」的失效授权：
    /// 先清掉本应用在 TCC 里的旧条目（旧 csreq 与当前二进制签名不匹配，只在面板里勾选不会刷新），
    /// 再触发系统授权提示，让系统按当前签名把本应用重新加入列表——用户随后只需打开开关。
    ///
    /// 顺序约束：只有 tccutil 确认重置成功才丢弃本地签名记录——重置失败时记录还得留着，
    /// 否则下次刷新会被判成「从未授权」，用户失去「修复授权」这个针对性入口。
    ///
    /// 每条路径都把结果写入 `lastRepairOutcome`：启动时的自动修复丢弃返回值，状态页仍能看到失败原因。
    @discardableResult
    func repairAccessibilityPermission() -> AccessibilityRepairOutcome {
        let outcome: AccessibilityRepairOutcome
        if let bundleID = bundleIDProvider(), !bundleID.isEmpty {
            outcome = resetTCCEntry(bundleID: bundleID)
        } else {
            // 裸可执行（swift run）没有 bundle id 无法按 id 重置，但系统按进程路径记录授权：
            // 系统提示与设置面板仍然有效，照常弹出并打开面板
            Log.app.warning("裸可执行文件没有 bundle id，跳过 TCC 条目重置")
            promptAccessibility()
            openAccessibilitySettings()
            outcome = .noBundleID
        }
        lastRepairOutcome = outcome
        refresh()
        return outcome
    }

    /// 按 bundle id 重置 TCC 条目（已确认有非空 bundle id）
    private func resetTCCEntry(bundleID: String) -> AccessibilityRepairOutcome {
        // 先向 LaunchServices 登记一次（best-effort）：tccutil 按 bundle id 找条目，
        // 新覆盖安装的 App 若尚未被登记会报 -10814；只对 .app bundle 做，裸可执行无意义
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            registerApplicationBundle(bundleURL)
        }
        guard let result = runTCCUtil(bundleID) else {
            let message = "无法启动 tccutil，请手动在「系统设置 → 隐私与安全 → 辅助功能」中关闭再打开本应用的开关。"
            Log.app.warning("无法执行 tccutil：\(message)")
            return .resetFailed(message)
        }
        guard result.status == 0 else {
            let stderr = Self.sanitizedTCCUtilStderr(result.stderr)
            Log.app.warning("tccutil reset 失败（status \(result.status)）：\(stderr)")
            if stderr.contains("-10814") {
                // kLSApplicationNotFoundErr：LaunchServices 不认识该 bundle id，常见于刚覆盖安装尚未启动过
                return .resetFailed(AccessibilityRepairOutcome.applicationNotRegisteredMessage)
            }
            return .resetFailed("重置授权记录失败（tccutil 退出码 \(result.status)）\(stderr.isEmpty ? "" : "：\(stderr)")。请手动在「系统设置 → 隐私与安全 → 辅助功能」中关闭再打开本应用的开关。")
        }
        // 重置成功后再丢弃记录：此后状态页会按「从未授权」展示，直到用户重新勾选
        grantRecord.forget()
        promptAccessibility()
        openAccessibilitySettings()
        return .reset
    }

    /// tccutil 的 stderr 进 UI 前先脱敏（打码疑似凭证）并限长，避免把本机路径等噪音整段塞进状态页
    static func sanitizedTCCUtilStderr(_ raw: String) -> String {
        let trimmed = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let redacted = LLMProviderSupport.redactingSecrets(in: trimmed)
        return String(redacted.prefix(160))
    }

    // MARK: - 密钥授权

    /// 一键授权密钥的结果：用户取消指引 / 系统弹窗未放行 / 已恢复
    enum KeyAuthorizationOutcome {
        case authorized
        case cancelled
        case denied
    }

    /// 系统弹窗前的操作指引；默认弹说明框，测试注入固定值避免真弹窗
    var confirmKeyAuthorization: () -> Bool = { AppStatusModel.showKeyAuthorizationHint() }
    /// 触发系统钥匙串授权弹窗并重试读取全部配置的密钥；默认走 AppConfig，测试注入替身
    var authorizeAllKeys: () -> Bool = { AppConfig.shared.authorizeAllAPIKeys() }
    /// 只为单个配置触发系统授权弹窗（编辑弹窗内的授权 / 测试连接前解锁）
    var authorizeSingleKey: (APIProfile) -> Bool = { AppConfig.shared.authorizeAPIKey(for: $0) }

    /// 一键授权访问钥匙串里的全部 API 密钥（菜单栏、状态页、大模型页共用）。
    ///
    /// 覆盖安装后必须再来一次：系统按条目的「分区列表」校验调用者，自签名证书没有 Team ID，
    /// 分区就是二进制 cdhash，重新打包即变；「始终允许」会把当前 cdhash 追加进条目，
    /// 而「允许」只放行本次。分区列表没有公开 API 可改（非创建者连删除条目都被拒），
    /// 所以先弹指引讲清该点哪个按钮，再交给系统弹窗。
    @discardableResult
    func authorizeAPIKeys() -> KeyAuthorizationOutcome {
        runKeyAuthorization(authorizeAllKeys)
    }

    /// 为单个配置触发系统授权（同一聚合条目，授权后全部配置一起恢复）
    @discardableResult
    func authorizeAPIKey(for profile: APIProfile) -> KeyAuthorizationOutcome {
        runKeyAuthorization { authorizeSingleKey(profile) }
    }

    /// 固定顺序：用户确认指引 → 系统弹窗 → 刷新状态；取消指引时不碰钥匙串
    private func runKeyAuthorization(_ authorize: () -> Bool) -> KeyAuthorizationOutcome {
        guard confirmKeyAuthorization() else { return .cancelled }
        let authorized = authorize()
        refresh()
        return authorized ? .authorized : .denied
    }

    /// 系统弹窗前的指引：macOS 的授权框不会解释「允许」与「始终允许」的差别，
    /// 用户很容易点「允许」后每次启动都被再问一遍，这里先把该点的按钮说清楚。
    @discardableResult
    static func showKeyAuthorizationHint() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.icon = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "钥匙串")
        alert.messageText = "接下来请选择「始终允许」"
        alert.informativeText = """
            应用更新后，macOS 要求重新确认 ClickToKnow 访问钥匙串中保存的 API 密钥。
            点「去授权」后会弹出系统窗口，请选择「始终允许」并输入登录密码，\
            当前版本之后不会再询问。
            若只点「允许」，仅本次有效，下次启动仍会再问。
            """
        alert.addButton(withTitle: "去授权")
        alert.addButton(withTitle: "暂不")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 幂等全量拉取：轮询、菜单展开、Tab 切入、保存配置后都会调用。
    /// 状态读取使用静默钥匙串查询和进程内缓存。
    func refresh() {
        accessibilityState = grantRecord.state(
            trusted: isTrusted(),
            signature: CodeSignature.current
        )
        // 用户已完成授权：此前修复的失败 / 中性指引不再有意义，避免误导
        if accessibilityState == .granted, lastRepairOutcome != nil {
            lastRepairOutcome = nil
        }

        let config = configProvider()
        localDictionaryOnly = config.localDictionaryOnly
        if let monitor = selectionMonitor {
            hotKeyBinding = monitor.currentBinding
            hotKeyRegistered = monitor.isHotKeyRegistered
            hotKeyPaused = monitor.isPaused
        } else {
            hotKeyBinding = config.hotKeyBinding
            hotKeyRegistered = false
            hotKeyPaused = false
        }

        // LLM 字段一次快照取回：原先逐个读 llmStatus / activeProfile / baseURL / apiProfiles /
        // apiKeySource / maskedAPIKey，每个属性都会重新解码一次 apiProfiles JSON（实测约 8 次），
        // 1s 轮询下纯属浪费。快照里的各字段与原读取链逐字段同口径
        // （activeProfile / llmStatus / keySource / maskedKey 的推导与旧属性完全一致）。
        let snapshot = config.profileSnapshot()
        llmStatus = snapshot.llmStatus
        activeModel = snapshot.activeProfile?.model ?? ""
        activeBaseURL = snapshot.activeProfile?.baseURL ?? ""
        activeProtocolName = snapshot.activeProfile?.apiProtocol.displayName ?? ""
        profileCount = snapshot.rows.count
        keySource = snapshot.keySource
        maskedKey = snapshot.maskedKey
    }

    /// 解析当前进程可执行文件路径（解析符号链接后的真实路径）
    private static func resolveExecutablePath() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        var size = UInt32(buffer.count)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else {
            return CommandLine.arguments.first ?? "(未知)"
        }
        // swift run 的产物常是指向 .build/debug/ 的符号链接，解析到真实路径
        return URL(fileURLWithPath: String(cString: buffer))
            .resolvingSymlinksInPath().path
    }
}
