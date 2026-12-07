import AppKit

/// 程序入口：启动即打开「设置与状态中心」窗口，默认在程序坞有图标（可在设置里隐藏）；
/// 菜单栏图标保留作快捷入口，划词热键流程不变。
@main
struct ClickToKnowApp {
    @MainActor
    static func main() {
        EnvLoader.load() // 先加载 .env，让密钥可用
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // 激活策略按配置决定：.regular 显示程序坞图标、支持 reopen（点击 Dock 重新唤起窗口）；
        // 用户关掉「在程序坞中显示应用图标」后走 .accessory，只留菜单栏图标。
        app.setActivationPolicy(AppConfig.shared.showsDockIcon ? .regular : .accessory)
        // run() 阻塞直至 terminate，局部 delegate 在整个运行期存活
        app.run()
    }
}
