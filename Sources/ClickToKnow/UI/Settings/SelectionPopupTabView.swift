import AppKit
import SwiftUI

/// 划词弹窗设置：启用开关、辅助功能授权内联引导、触发最小字数。
///
/// 视图只做「展示 + 写回配置」：开关的 setter 自带持久化与专用广播
/// （AppDelegate 据此装卸鼠标监听），最小字数 setter 刻意不广播（触发器每次判定时实时读取），
/// 因此这里除调用配置属性外不自行发任何通知，也不做业务计算。
@MainActor
struct SelectionPopupTabView: View {
    @EnvironmentObject private var statusModel: AppStatusModel
    private let config = AppConfig.shared

    /// 开关的本地副本：写入即经 config 的 setter 落盘并广播，视图不再自己通知
    @State private var enabled = AppConfig.shared.selectionPopupEnabled
    /// 最小字数的本地副本：滑杆拖动过程中只在本地更新，每次变更写回 config（setter 不广播）
    @State private var minLength = AppConfig.shared.selectionPopupMinLength

    /// 滑杆范围：配置契约是 Int 闭区间，`Slider` 只接受 Double 闭区间，这里换算一次
    private static let sliderRange =
        Double(AppConfig.selectionPopupMinLengthRange.lowerBound)
        ... Double(AppConfig.selectionPopupMinLengthRange.upperBound)

    var body: some View {
        Form {
            Section("划词弹窗") {
                Toggle("启用划词弹窗", isOn: $enabled)
                    .onChange(of: enabled) { config.selectionPopupEnabled = $0 }
                Text("开启后，在任意应用里用鼠标选中文字并松开即会弹出释义，与全局快捷键共用同一条查询链路。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // 授权引导只在开启状态下出现：关闭时划词本来就不会触发，
                // 此时还挂一条红字只会制造无谓的焦虑，所以选择「关闭时隐藏」而不是淡化。
                if let warning = permissionWarning {
                    Text(warning)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    permissionActions
                }
                // 修复授权的结果与状态页同源：点完没有反馈等于「点了没反应」，失败原因要就地可见
                if enabled, let notice = repairNotice {
                    Text(notice.text)
                        .font(.footnote)
                        .foregroundStyle(notice.isError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("触发条件") {
                HStack(spacing: CTKSpacing.l) {
                    Slider(value: minLengthBinding, in: Self.sliderRange, step: 1)
                        .accessibilityLabel("最小字数")
                    // 数字跟着滑杆实时变，宽度固定避免拖动时行内抖动
                    Text("\(minLength) 个字符")
                        .font(.callout.monospacedDigit())
                        .frame(minWidth: 64, alignment: .trailing)
                }
                .onChange(of: minLength) { config.selectionPopupMinLength = $0 }

                Text("少于 \(minLength) 个字符的选区不会触发弹窗（按去首尾空白后的字符数计算），避免拖动、误触这类短选区频繁打扰。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("划词弹窗同样受菜单栏「暂停取词」与应用黑名单约束：暂停期间，以及在禁止取词的应用里选中文字，都不会触发。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("键盘选区（Shift + 方向键）不会触发划词弹窗，请改用全局快捷键取词；鼠标双击选中的单词同样按上面的字数门槛判断。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("自动划词只读取选中的文字，不读写剪贴板，也不会覆盖你手动复制的内容。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        // 本页不做 1s 轮询（轮询只在状态总览可见时跑），进入页面时取一次即可；
        // 用户去系统设置授权后切回来，靠 didBecomeActive 再取一次，提示不会停在过期状态
        .onAppear { statusModel.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            statusModel.refresh()
        }
    }

    // MARK: - 辅助功能授权引导

    /// 授权提示正文：已授权或开关关闭时返回 nil（不显示）。
    /// 两种未授权口径分开：失效态要讲清「列表里还有条目但已不匹配当前程序」，否则用户会以为是没勾上。
    private var permissionWarning: String? {
        guard enabled else { return nil }
        switch statusModel.accessibilityState {
        case .granted:
            return nil
        case .notGranted:
            return "划词弹窗需要辅助功能权限才会生效。未授权期间划词静默不生效，不会每次弹错误提示；"
                + "点「去授权」后在系统设置里勾选 ClickToKnow 即可。"
        case .invalidated:
            return "覆盖安装改变了应用签名，系统设置里原有的辅助功能授权已失效。未授权期间划词静默不生效，"
                + "不会每次弹错误提示；点「修复授权」重建授权记录即可（会重置旧条目并弹出系统授权提示），"
                + "通常无需手动移除再添加。"
        }
    }

    /// 授权按钮：失效态以「修复授权」为主（橙色实心，与状态总览的引导一致），另给一个直达面板的入口；
    /// 未授权态只给系统设置直达，避免同一个动作出现两个同义按钮。
    @ViewBuilder
    private var permissionActions: some View {
        HStack(spacing: CTKSpacing.l) {
            switch statusModel.accessibilityState {
            case .granted:
                EmptyView()
            case .notGranted:
                Button("去授权") { SystemSettingsOpener.openAccessibility() }
                    .repairActionStyle()
            case .invalidated:
                Button("修复授权") { statusModel.repairAccessibilityPermission() }
                    .repairActionStyle()
                Button("去授权") { SystemSettingsOpener.openAccessibility() }
                    .neutralActionStyle()
            }
        }
    }

    /// 修复授权的结果提示：成功不提示（权限状态本身会变），失败按性质分级——
    /// 需用户先做某事的中性指引用 secondary，真正的失败用红字（与状态总览口径保持一致）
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

    // MARK: - 最小字数

    /// 滑杆绑定：Slider 只认 Double，写回前先按配置契约收敛到 1…20
    private var minLengthBinding: Binding<Double> {
        Binding(
            get: { Double(minLength) },
            set: { minLength = AppConfig.clampedSelectionPopupMinLength(Int($0.rounded())) }
        )
    }
}