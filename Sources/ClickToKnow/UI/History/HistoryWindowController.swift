import AppKit
import SwiftUI

/// 历史记录窗口：AppKit 壳 + SwiftUI 内容，与设置窗口同模式（懒创建复用）。
@MainActor
final class HistoryWindowController: NSWindowController {
    /// 默认窗口尺寸：侧栏（搜索 + 筛选 + 列表）+ 详情两栏，宽一些才不局促
    private static let contentSize = NSSize(width: 900, height: 580)

    /// 构建窗口并挂载 SwiftUI 历史视图
    init() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "历史记录"
        window.isReleasedWhenClosed = false
        // SwiftUI 的 .toolbar 内容只有窗口已持有 NSToolbar 时才会桥接渲染；
        // WindowGroup 场景会自动建工具栏，纯 AppKit 壳不会——缺了它导出/清空按钮
        // 与侧栏开关全部不显示，侧栏一旦折叠就再也拉不回来（实机事故）。
        let toolbar = NSToolbar(identifier: "ClickToKnowHistoryToolbar")
        // 图标 + 文字：导出 / 清空 / 侧栏开关只靠图标不够自解释
        toolbar.displayMode = .default
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        super.init(window: window)

        let hosting = NSHostingController(rootView: HistoryView())
        // 先给宿主视图目标尺寸再挂载（同 SettingsWindowController 的窗口塌陷教训）
        hosting.view.frame = NSRect(origin: .zero, size: Self.contentSize)
        window.contentViewController = hosting
        window.setContentSize(Self.contentSize)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// 每次展示都置前（HistoryView.onAppear 会拉取最新数据）
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
    }
}
