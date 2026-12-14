# Tasks Document — 划词弹窗（Selection Popup）

> 执行计划：4 个阶段、8 个任务，按依赖顺序排列；同阶段内任务写范围互斥、可并行。
> 每完成一个阶段执行一次 `swift build` 回归；阶段 D 收尾执行 `swift test` + 手动验收清单。
> 需求编号对应 `requirements.md`（R1 设置 / R2 触发 / R3 弹窗 / R4 翻译 / R5 释义 / R6 共存 / NFR 非功能）。

## 一、写范围边界表（防冲突的唯一事实来源）

| 任务 | 允许写动的文件 | 说明 |
| --- | --- | --- |
| T1 | `Sources/ClickToKnow/Config/AppConfig.swift`（修改） | 唯一改配置单例的任务 |
| T2 | `Sources/ClickToKnow/Interpretation/QuerySnapshot.swift`（修改） | 唯一改快照的任务 |
| T3 | `Sources/ClickToKnow/Selection/SelectionPopupMonitor.swift`（**新增**） | 触发引擎，独立成文 |
| T4 | `Sources/ClickToKnow/UI/SelectionPopupPanel.swift`（**新增**） | 弹窗 UI，独立成文 |
| T5 | `Sources/ClickToKnow/App/AppDelegate.swift`（修改） | **唯一**可改 AppDelegate（含 `handleSelectedText` 签名）的任务 |
| T6 | `Sources/ClickToKnow/UI/Settings/SelectionPopupTabView.swift`（**新增**）、`SettingsRootView.swift`（修改）、`StatusTabView.swift`（修改） | 设置 UI |
| T7 | `Tests/ClickToKnowTests/` 内**仅新增**文件 | 单测 |
| T8 | `README.md`、`AGENTS.md`、本目录文档 | 收尾 |

**全程零改动清单（任何任务不得触碰，附理由）：**

- `SelectionMonitor.swift`：快捷键主路径的剪贴板事务互斥与复核逻辑是历史事故修复点，本特性不经过它。
- `ResultPopover.swift`：结果弹窗的行为（含 `QuietActionButton` 等 private 组件）保持不变；划词弹窗是新面板，不借道它。
- `FollowUpPanel*.swift` / `FollowUpPrompt.swift`：追问链路语义不变。
- `ProviderFactory.swift`：快照与装配规则不变；模板覆写在 `QuerySnapshot` 上完成（T2）。
- `InterpretationCache.swift` / `QueryFingerprint.swift`：键维度与版本号不变（R6.5）；翻译/释义靠既有 `explanationStyle` 维度天然分键。
- `HistoryStore` / `HistoryDatabase` 等历史层：schemaVersion 维持 2，落库走既有 `recordHistory` 路径。

**冲突守则：**

1. 并行任务只持有上表内文件；共享契约一律以下面「二、契约常量锁定」为准，不得自行改名。
2. 除 T5 外，任何任务不得修改查询链路（`handleSelectedText` 及其私有辅助方法）；T3/T4 只暴露回调与展示 API。
3. 发现边界表外的改动需求时，先停下来更新本文档并与需求方确认，再动代码。

## 二、契约常量锁定（并行开发不得漂移）

```swift
// UserDefaults 键（首次发布即冻结，rawValue 契约）
"selectionPopupEnabled"        // Bool，默认 false
"selectionPopupMinLength"      // Int，默认 2，读取侧收敛到 1...20

// 通知（AppConfig 静态成员）
AppConfig.selectionPopupSettingsChangedNotification = "ctkSelectionPopupSettingsChanged"
// 仅「启用开关」setter 广播（专用通知，参照 dockIconVisibilityChangedNotification 模式；
// 刻意不发 llmConfigChangedNotification——那会清缓存并关掉正在展示的结果弹窗）。
// 「最小字数」不广播：触发时实时读取（参照 pinsFollowUpPanel 模式）。

// 触发与展示常量（T3/T4 各自文件内定义为 static let，取值以此为准）
triggerDelay      = 0.2s   // mouse-up 后的防抖/选区稳定延迟
dragThreshold     = 5 pt   // 判定「拖拽」的最小位移
autoCloseInterval = 10 s   // 弹窗无操作自动关闭
minLengthRange    = 1...20 // 最小字数收敛范围

// 新类型与关键 API（签名以此为准）
enum SelectionPopupAction { case translate, explain }   // 动作枚举（数组传入弹窗，预留扩展位）

// T3 触发器对外唯一出口（@MainActor）
final class SelectionPopupMonitor {
    /// 文本、选区矩形（可为 nil）、前后文（可为 nil）、鼠标抬起点（屏幕坐标，无矩形时的定位锚）
    var onTrigger: ((String, NSRect?, String?, NSPoint) -> Void)?
    func start(); func stop(); func setPaused(_: Bool)
}

// T4 弹窗对外 API（@MainActor）
final class SelectionPopupPanel {
    var onAction: ((SelectionPopupAction) -> Void)?
    var onClose: (() -> Void)?
    var isVisible: Bool { get }
    func show(actions: [SelectionPopupAction], selectionRect: NSRect?, fallbackAnchor: NSPoint)
    func close()   // 幂等
}

// T2 快照派生（QuerySnapshot 成员方法）
func overridingExplanationStyle(_ style: ExplanationStyle) -> QuerySnapshot
```

**按钮去重规则（T5 计算、T4 只负责渲染）：** `AppConfig.shared.explanationStyle == .translation` 时 `actions = [.translate]`，否则 `[.translate, .explain]`（顺序固定：翻译在前）。

## 三、依赖图

```
T1（配置键/通知）──┬──> T3（读配置触发）──┐
                 └──> T6（设置 UI）     ├──> T5（装配接线）──> T7（单测）──> T8（收尾）
T2（快照覆写）──────────────────────────┘          ▲
T4（弹窗，无配置依赖，可与 T3 并行）─────────────────┘
```

- 阶段 A：T1、T2 并行（写范围互斥）。
- 阶段 B：T3、T4 并行（均为新增文件，T3 依赖 T1 的键名契约、T4 无依赖）。
- 阶段 C：T5（依赖 T2/T3/T4 的 API）、T6（依赖 T1）；T5 与 T6 写范围互斥，可并行。
- 阶段 D：T7 依赖 A–C 全部；T8 最后。

## 阶段 A：契约与配置层（纯逻辑，无 UI 依赖）

- [x] 1. 扩展 AppConfig：划词开关 + 最小字数 + 专用通知
  - File: Sources/ClickToKnow/Config/AppConfig.swift (modify existing)
  - `Key` 新增 `selectionPopupEnabled` / `selectionPopupMinLength` 两个键名常量
  - `var selectionPopupEnabled: Bool`：默认 false；setter 值变化时持久化并发 `selectionPopupSettingsChangedNotification`（**不发** llmConfigChanged，注释写明理由：开/关监听不清缓存、不关结果弹窗）
  - `var selectionPopupMinLength: Int`：默认 2；读取侧 `clampedSelectionPopupMinLength` 收敛 1…20（参照 `followUpHistoryTurns` 的读侧收敛模式）；setter 持久化、**不广播**（触发时实时读取，参照 `pinsFollowUpPanel` 模式，注释写明理由）
  - 新增 `static let selectionPopupSettingsChangedNotification = Notification.Name("ctkSelectionPopupSettingsChanged")`，注释注明监听方（AppDelegate 启停监听）
  - Purpose: 划词功能的配置唯一入口（R1.1/R1.2/R1.3/R1.5/R1.8）
  - _Leverage: 现有 `showsDockIcon`（专用通知模式）、`followUpHistoryTurns`（读侧收敛模式）_
  - _Requirements: 1.1, 1.2, 1.3, 1.5, 1.8_
  - _Prompt: Role: Swift 配置层工程师 | Task: 按本文「契约常量锁定」为 AppConfig 增加两个划词配置项与专用通知 | Restrictions: 不改既有键名与通知语义；开关 setter 只在值变化时广播；最小字数不广播；注释用中文解释「为什么不发 llmConfigChanged」 | Success: 编译通过；单测可注入独立 suite 验证默认值/收敛/通知行为_

- [x] 2. QuerySnapshot 增加模板覆写派生
  - File: Sources/ClickToKnow/Interpretation/QuerySnapshot.swift (modify existing)
  - 新增 `func overridingExplanationStyle(_ style: ExplanationStyle) -> QuerySnapshot`：用既有成员值重走 `init`（`usesLLM` 判定自然保持不变；`sendsContext` 为私有成员，方法定义在同一类型内可直达）
  - 注释写明：仅 `explanationStyle` 一个维度变化，其余字段与判定全等；缓存键/指纹因模板维度本就在键内而天然分键，**不递增 promptVersion / QueryFingerprint.version**（R6.5）
  - Purpose: 「翻译」动作的快照覆写入口（R4.1/R6.4）
  - _Leverage: 既有 `init` 的密钥清洗与 usesLLM 判定、`Equatable` 合成_
  - _Requirements: 4.1, 6.4, 6.5_
  - _Prompt: Role: Swift 工程师 | Task: 为 QuerySnapshot 增加模板覆写派生方法 | Restrictions: 不改 init 签名与判定逻辑；不新增存储属性；方法必须是纯派生（返回新值） | Success: 编译通过；覆写后仅 explanationStyle 变化、其余字段逐项相等可由单测断言_

## 阶段 B：新组件层（只新增文件，零修改共享文件）

- [x] 3. 新建 SelectionPopupMonitor（划词触发引擎）
  - File: Sources/ClickToKnow/Selection/SelectionPopupMonitor.swift (new)
  - `@MainActor final class`，对外只暴露契约中的 `onTrigger` / `start()` / `stop()` / `setPaused(_:)`
  - 文件内自定义 `Environment` 注入结构（isAccessibilityTrusted / isSecureInputEnabled / frontmostBundleID / frontmostPID / blacklistedBundleIDs / mouseLocation（`{ NSEvent.mouseLocation }`，屏幕坐标）/ 开关与最小字数读取闭包），`live` 实现读 `AppConfig.shared`；**不修改、不嵌套引用 `SelectionMonitor`**（两份 Environment 各自独立，避免共享文件改动）
  - 事件源：`NSEvent.addGlobalMonitorForEvents` 监听 `.leftMouseDown` / `.leftMouseDragged` / `.leftMouseUp`；内部状态机记录「按下点、是否已拖拽超 5pt」；抬起时判定 `dragged || clickCount >= 2` 合格
  - 合格序列 → 记录鼠标抬起点（`environment.mouseLocation()`）→ `DelayScheduling.schedule(after: 0.2)`（注入，测试可手动推进）→ 代际 token 校验（新序列作废旧触发）→ 前置检查（开关/暂停/权限/安全输入/黑名单/本应用 bundleID）→ `SelectionReading.read()`（注入；生产实现复用 `AXSelectionReader.readFrontmost`）→ 展示前复核（应用未切换/未进安全输入/未入黑名单，语义对齐 `SelectionMonitor.revalidate`，代码独立实现）→ `onTrigger(text, rect, context, mouseUpPoint)`
  - 最小字数判定：`text.trimmingCharacters(in: .whitespacesAndNewlines).count >= minLength`（grapheme 口径，实时读配置）
  - 任何抑制/失败路径一律静默（`Log.selection.debug` 级日志，不含选中文本）；**永不触碰剪贴板**（本类不 import 剪贴板能力，注释明示）
  - `stop()` 幂等移除全部 monitor；`setPaused(true)` 期间收到事件直接忽略
  - Purpose: R2 全部触发验收项的执行端
  - _Leverage: `AXSelectionReader`（`SelectionReading` 协议注入）、`DelayScheduling`（StreamingCoalescer.swift 内既有协议）、`AppConfig` 黑名单与隐私开关_
  - _Requirements: 1.4, 1.7, 2.1–2.7, NFR-Performance/Security_
  - _Prompt: Role: macOS 系统编程工程师 | Task: 实现鼠标划选序列识别 + 防抖 + AX 读取 + 隐私抑制的触发引擎，接口见契约锁定 | Restrictions: 不修改 SelectionMonitor.swift；不读写剪贴板；不弹任何 UI；全局监听器移除幂等；日志不含选中文本 | Success: 单击不触发、拖拽与双击触发、五重抑制全部可单测复现、连续划词只保留最新一次_

- [x] 4. 新建 SelectionPopupPanel（划词弹窗）
  - File: Sources/ClickToKnow/UI/SelectionPopupPanel.swift (new)
  - `@MainActor final class`，NSPanel(`[.borderless, .nonactivatingPanel]`)、`level = .floating`、`collectionBehavior = [.transient, .ignoresCycle]`、`animationBehavior = .utilityWindow`、`hidesOnDeactivate = false`（对齐 ResultPopover 面板配置）
  - 内容：NSVisualEffectView（.popover 材质）胶囊容器（圆角 = 高度一半）+ 横向按钮行；按钮为文件内自建的等效悬停反馈按钮（`QuietActionButton` 是 ResultPopover 的 private 组件，**不得为复用而改动 ResultPopover.swift**）；「翻译」图标 `globe`、`释义」图标 `book`，字号间距取 `CTKFont`/`CTKSpacing` 既有档位
  - 定位算法：选区矩形上方居中（间距 8pt）；上方空间不足翻转到下方；`selectionRect == nil` 时用 `fallbackAnchor`（鼠标抬起点）；整体钳制在锚点所在 `NSScreen.visibleFrame` 内（多屏各自钳制）
  - 关闭全集（幂等 `close()`，关闭即移除全部监视器与定时器）：
    1. 全局 `.leftMouseDown`/`.rightMouseDown`（点击弹窗自身的事件不进入全局监视器，无需额外豁免；仍按 panel.frame 包含判断兜底）；
    2. 全局 `.keyDown`（任意键，含 Esc/⌘C）；
    3. 10s 无操作定时器（`DispatchWorkItem` 或 Timer，close 时取消）；
    4. `NSWorkspace.didActivateApplicationNotification`（前台应用切换）；
    5. 外部调用 `close()`（暂停/开关关闭/配置变更/查询开始，由 T5 驱动）。
    点击按钮：先 `onAction(action)` 回调、再关闭（顺序固定，由 T5 在回调里发起查询）。
  - `show` 重复调用 = 替换语义：更新按钮集合与位置，不叠加窗口、不重置关闭全集
  - Purpose: R3 全部形态与关闭验收项
  - _Leverage: ResultPopover 的面板配置范式（仅参考，不改它）、`DesignTokens`（CTKFont/CTKSpacing/CTKDuration）_
  - _Requirements: 3.1, 3.2, 3.4, 3.5, NFR-Usability_
  - _Prompt: Role: AppKit 工程师 | Task: 实现无边框不抢焦点的胶囊操作条面板，含定位翻转与五路关闭 | Restrictions: 纯 AppKit、固定高度；不引入 SwiftUI 托管（避免无边框窗口测高陷阱）；不抢 key window；关闭幂等且移除全部监听 | Success: 不抢焦点、定位翻转正确、五路关闭全部生效、重复 show 无叠加_

## 阶段 C：接线与设置 UI（写范围互斥，可并行）

- [x] 5. AppDelegate 装配与查询链路接线（**唯一可改 AppDelegate.swift 的任务**）
  - File: Sources/ClickToKnow/App/AppDelegate.swift (modify existing)
  - 持有 `selectionPopupMonitor` / `selectionPopupPanel`（懒创建或启动时装配，与现有组件同风格）；`applicationDidFinishLaunching` 中按 `selectionPopupEnabled` 决定 `start()`
  - 装配 `monitor.onTrigger`：按「按钮去重规则」算 actions → `panel.show(actions:selectionRect:fallbackAnchor:)`；无 rect 时以触发回调携带的鼠标抬起点为 fallbackAnchor
  - 装配 `panel.onAction`：在回调内直接调 `handleSelectedText(text, at: anchor, context: context, styleOverride:)`（其入口的 `close()` 幂等兜底弹窗关闭）；面板自身的固定顺序是「先回调 onAction、再幂等 close」（见 T4），两处关闭语义一致、不叠加；`.translate` 传 `.translation`，`.explain` 传 nil
  - `handleSelectedText` 增加默认参数 `styleOverride: ExplanationStyle? = nil`：
    1. 入口（`invalidateCurrentQuery()` 之后）先 `selectionPopupPanel?.close()`（任一查询开始即关弹窗，R3.4/R6.1）；
    2. `snapshot` 取得后，若 `styleOverride != nil` 则 `snapshot = snapshot.overridingExplanationStyle(...)`；
    3. 翻译守门：`styleOverride == .translation && !snapshot.usesLLM` → 走 `showFailure` 引导文案（「翻译需要可用的大模型…设置 → 大模型」），不写缓存/历史，return（R4.3）；`pendingFollowUp` 在此路径保持 nil（沿用 `snapshot.usesLLM` 判定的既有赋值即可覆盖）；
    4. 其余流程零改动（缓存/历史/流式/追问全部沿用）。
  - `handleSelectionFailure` 入口同样先关划词弹窗（R3.4）
  - `onTogglePause` 闭包增加：`selectionPopupMonitor?.setPaused(paused)` + `selectionPopupPanel?.close()`（R1.7/R6.2）
  - `observeLLMConfigChanges` 两个观察者（llmConfigChanged / privacyChanged）内增加 `selectionPopupPanel?.close()`（R6.3）
  - 新增 `observeSelectionPopupSettings()`：监听 `selectionPopupSettingsChangedNotification` → 开：`monitor.start()`；关：`monitor.stop()` + `panel.close()` + `statusModel.refresh()`；观察者随 `applicationWillTerminate` 移除
  - Purpose: R3.4/R3.6/R4/R5/R6 的编排收口
  - _Leverage: T2 的覆写方法、T3/T4 的契约 API、既有 QuerySession/缓存/历史链路_
  - _Requirements: 1.3, 1.7, 3.3, 3.4, 3.6, 4.1–4.4, 5.1–5.3, 6.1–6.4_
  - _Prompt: Role: AppKit 应用层工程师 | Task: 装配划词触发器与弹窗，并给 handleSelectedText 加模板覆写与翻译守门 | Restrictions: 快照仍单次取用；除 styleOverride 参数与弹窗关闭联动外不改变既有查询流程；通知观察者全部登记注销 | Success: 划词动作与快捷键共用同一入口；翻译未配置 LLM 时出引导提示；暂停/配置变更/开关切换联动全部生效_

- [x] 6. 设置中心「划词」页签 + 状态总览行
  - File: Sources/ClickToKnow/UI/Settings/SelectionPopupTabView.swift (new), Sources/ClickToKnow/UI/Settings/SettingsRootView.swift (modify), Sources/ClickToKnow/UI/Settings/StatusTabView.swift (modify)
  - SelectionPopupTabView（Form 风格对齐既有页签）：
    1. 「启用划词弹窗」Toggle ↔ `AppConfig.shared.selectionPopupEnabled`（setter 自带广播，T5 监听生效）；
    2. 辅助功能未授权时内联红字提示 +「去授权」按钮（复用 `SystemSettingsOpener.openAccessibility()`，状态读 `AppStatusModel.accessibilityState`，R1.4）；
    3. 「最小字数」Slider(1...20, step: 1) + 当前值文本 ↔ `selectionPopupMinLength`（R1.5）；
    4. 说明文案：划词弹窗同样受「暂停取词」与应用黑名单约束、键盘选区请用快捷键、自动路径不触碰剪贴板。
  - SettingsRootView：`SettingsTab` 增加 `case selectionPopup`，TabView 增加页签 `Label("划词", systemImage: "textformat.abc")`（R1.1）
  - StatusTabView：「快捷键」组内或独立行展示「划词弹窗：已开启 / 已关闭」（读 AppConfig，随 `statusModel.refresh()` 节奏刷新，R1.6）
  - 窗口高度评估：新页签约 4–5 行常规控件，远低于固定高度 700 上限，确认无需调整 contentSize
  - Purpose: R1 全部设置验收项
  - _Leverage: `SystemSettingsOpener`、`AppStatusModel.accessibilityState`、既有设置页 Form 范式_
  - _Requirements: 1.1, 1.3, 1.4, 1.5, 1.6_
  - _Prompt: Role: SwiftUI 工程师 | Task: 实现划词设置页签与状态行 | Restrictions: 表单绑定直接落 AppConfig（setter 已含持久化与广播）；不在视图内做业务计算；中文文案 | Success: 开关即开即停、最小字数实时生效、无权限时内联引导可用、状态页展示同步_

## 阶段 D：验证与收尾

- [x] 7. 单元测试（仅新增文件）
  - File: Tests/ClickToKnowTests/SelectionPopupMonitorTests.swift, QuerySnapshotOverrideTests.swift, AppConfigSelectionPopupTests.swift (new)
  - SelectionPopupMonitorTests（注入假 Environment / SelectionReading / DelayScheduling，不触碰真实授权、剪贴板、前台应用）：
    1. 单击（无拖拽、clickCount=1）不触发；2. 拖拽 ≥5pt 抬起触发；3. 双击（clickCount≥2）触发；4. 防抖期内新序列作废旧触发；5. 文本短于最小字数不触发；6. 五重抑制逐项（开关关/暂停/无权限/安全输入/黑名单/本应用）；7. AX 返回 nil 或空文本静默；8. 读取期间前台应用切换 → 复核拦截；9. `stop()` 后事件不再响应。
  - QuerySnapshotOverrideTests：覆写后仅 `explanationStyle` 变化（Equatable 逐字段对比）；`usesLLM` 不变；同词条下同配置 `.translation` 与 `.technical` 的缓存键与 `QueryFingerprint` 不同（分键断言，R4.2/R6.5）。
  - AppConfigSelectionPopupTests（独立 `UserDefaults(suiteName:)` + `TestHelpers.InMemorySecretStore`，tearDown 清理）：默认值（false / 2）、最小字数越界收敛（0→1、999→20）、开关 setter 发专用通知且**不发** llmConfigChanged、最小字数 setter 不广播。
  - Purpose: 纯逻辑回归保障（R2/R4.2/R6.5/R1.8）
  - _Leverage: 既有 TestHelpers（MockURLProtocol 不需要——本特性无网络新路径）、`DelayScheduling` 注入缝_
  - _Requirements: 1.2, 1.3, 1.5, 1.8, 2.1–2.6, 4.2, 6.5_
  - _Prompt: Role: QA 工程师 | Task: 为触发引擎/快照覆写/配置键实现单测 | Restrictions: 不起 NSApplication；不碰真实剪贴板与辅助功能授权；用例确定可控（注入调度器手动推进时间） | Success: swift test 全绿，九条触发用例覆盖 R2 全集_

- [ ] 8. 构建回归 + 手动验收 + 文档收尾
  - File: README.md (modify), AGENTS.md (modify)
  - 回归门禁：`swift build` 0 警告 + `swift test` 全绿；`ARCHS=arm64 ./Scripts/package.sh` 重新打包并覆盖安装（源码改动必须重打包才对手上的 App 生效）
  - 手动验收清单（用户在 GUI 实机执行，逐项记录）：
    1. 默认关闭：升级后不划词不弹窗，快捷键行为不变；
    2. 开启后在 备忘录/Safari 拖选文字 → 选区上方出现操作条；
    3. 双击选词 → 弹窗；单击 → 不弹窗；
    4. 「翻译」→ 结果弹窗流式展示译文；「释义」→ 与快捷键结果一致；
    5. 最小字数调大后短词不弹；
    6. 点外部 / 按键 / 10 秒 / 切应用 → 弹窗关闭；
    7. 弹窗展示中按 ⌥⌘K → 弹窗关闭、快捷键查询正常；
    8. 暂停取词 → 划词不再触发；恢复可用；
    9. 清空 LLM 配置后点「翻译」→ 引导提示（非词典结果）；点「释义」→ 系统词典；
    10. 黑名单应用（如 1Password）内划词 → 不弹窗；
    11. 释义模板设为「翻译」→ 弹窗只显示「翻译」一个按钮。
  - README「功能」节新增划词弹窗说明（开关、两个动作、隐私口径）；AGENTS.md「核心不变量 → 查询链路」补一条：划词弹窗的触发/关闭全集与「任一查询开始即关弹窗」的从属关系
  - 提交：Conventional Commits + 中文描述（如 `feat(selection): 新增划词弹窗触发与翻译/释义动作`），分支 `feature/selection-popup-<日期>`；**推送需用户显式要求**
  - Purpose: 交付收口
  - _Requirements: All_
  - _Prompt: Role: 发布工程师 | Task: 全量构建回归、按清单手动验收、同步 README/AGENTS | Restrictions: 验收未过项回写对应任务修复后重跑；未实机验收的项不得标记完成 | Success: 构建测试全绿、11 条验收全过、文档与新行为一致_

---

## 执行记录（2026-12-14，分支 `feature/selection-popup-20261214`）

| 任务 | 状态 | 说明 |
| --- | --- | --- |
| T1 AppConfig | ✅ 完成 | `selectionPopupEnabled`（专用广播，值变化才发）/ `selectionPopupMinLength`（1…20 读侧收敛、不广播）/ 专用通知常量；新增 `AppConfigSelectionPopupTests` 7 项 |
| T2 QuerySnapshot 覆写 | ✅ 完成 | `overridingExplanationStyle(_:)` 走逐字段拷贝的私有 init（不重推 `usesLLM`/`sendsContext`）；`QuerySnapshotOverrideTests` 5 项（含两处版本号不升的锁） |
| T3 触发引擎 | ✅ 完成 | 新增 `Selection/SelectionPopupMonitor.swift`（419 行），`SelectionPopupMonitorTests` 27 项覆盖 R2 全集 |
| T4 划词操作条 | ✅ 完成 | 新增 `UI/SelectionPopupPanel.swift`（482 行），`SelectionPopupAction` 定义在此；纯 AppKit、固定高 34pt、五路关闭 + 10s 超时 |
| T5 AppDelegate 接线 | ✅ 完成 | `styleOverride` 参数、翻译守门、「任一查询开始即关弹窗」、开关广播装卸监听、暂停与配置变更联动 |
| T6 设置页签 + 状态行 | ✅ 完成 | 新增 `SelectionPopupTabView.swift`；`SettingsTab.selectionPopup` 排在「大模型」之后；状态总览「快捷键」组内加一行 |
| T7 单测 | ✅ 完成 | 3 个新文件共 39 项；全量 `swift test` **452 项通过**（此前 413 + 39；1 项性能基准默认跳过） |
| T8 收尾 | ⏳ 部分完成 | `swift build` 新增/修改文件 0 警告（仅既有 `KeychainSecretStore` 弃用告警）；`ARCHS=arm64 ./Scripts/package.sh` 产出签名 zip + DMG（`dist/ClickToKnow-0.2.1-20261214-102528.{zip,dmg}`，本机固定签名身份，DMG 校验通过），并已覆盖安装到 `/Applications/ClickToKnow.app`；README / AGENTS / 本站文档 / 本地 backlog 已同步；**11 条手动验收待用户 GUI 实机执行** |

### 验收期修复（2026-12-14，实机反馈驱动）

用户在实机验收第 2 条时反馈「划词后没有弹窗展示」。调试结论：触发引擎无问题，`AXSelectionReader` 只读「聚焦元素」的 `AXSelectedText`，而 Safari / Chrome 把网页选区挂在 `AXWebArea` / 文本标记范围上（快捷键路径之所以正常，是因为读失败后会静默回退模拟 ⌘C，划词路径按 R2.3 不碰剪贴板）。

修复（`Sources/ClickToKnow/Selection/AXSelectionReader.swift`，主路径同时受益）：

1. 聚焦元素读不到文本时沿祖先链（≤6 级）找有选中文本的元素，区间/矩形/上下文同源解析；
2. 退回 `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange`（Safari 实测走这条）；
3. Chromium 系先按需请求开启辅助功能（`AXManualAccessibility` / `AXEnhancedUserInterface`）再重试；
4. 选区矩形补 `AXBoundsForTextMarkerRange` 兜底（Chrome 无 `AXSelectedTextRange`）；
5. 逐层诊断日志（层级 / role / 错误码，不含选中文本）。

回归：`swift build` 0 新增警告 + `swift test` 452 项通过；已重新打包覆盖安装。实机确认：Safari 与 Chrome 划词都出操作条且贴选区（Chrome 的矩形来自文本标记范围）。

**剩余待办（需要用户实机执行）**：打开 `/Applications/ClickToKnow.app`（安装时已退出旧实例），按 T8 的 11 条清单验收；本次覆盖安装后钥匙串 API 密钥可能需再「始终允许」一次（自签名证书机制的已知限制）。验收未过项按任务要求回写对应任务修复后重跑。
