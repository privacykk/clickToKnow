# AGENTS.md — ClickToKnow 智能体开发指南

面向在本仓库工作的 AI 编码智能体与新加入的开发者。改动代码前先读本文的「核心不变量」与「已知陷阱」，多数回归事故都出在那几节。

## 项目概览

ClickToKnow 是 macOS 菜单栏划词释义应用：全局快捷键取词（AX 直读为主、模拟 ⌘C 兜底）→ 悬浮窗就地展示释义（系统词典兜底 / 五种 LLM 协议）→ 本地 SQLite 历史（生词本）。

- 纯 SwiftPM 可执行目标，**无第三方依赖**：网络全部 URLSession 手写对接，哈希用 CryptoKit，历史库用系统 SQLite。
- 最低支持 macOS 13；CI 跑在 macOS 15，最低版本需单独实机验证。
- 界面语言与代码注释一律**中文**。

## 环境与常用命令

```bash
swift build          # 构建（必须完整 Xcode 工具链，见下）
swift test           # 全量单测（当前 504 项，含 1 项默认跳过的性能基准）
./Scripts/package.sh # 本机打包统一入口，产出 dist/ClickToKnow.app + dmg/zip
```

- **工具链**：SwiftUI 的 `@State` 等已是编译器宏，实现库 `libSwiftUIMacros.dylib` 只随完整 Xcode 分发。`xcode-select` 指向 CommandLineTools 时会报 `external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`。本机已用 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`（写入 ~/.zshrc）解决；非交互 shell 不加载 .zshrc，必要时显式带上该环境变量。不要执行 `sudo xcode-select -s`。
- **性能基准**（默认跳过，发布前单独跑）：
  `CLICKTOKNOW_RUN_HISTORY_BENCHMARK=1 swift test -c release --filter HistoryPerformanceTests`
- **打包**：禁止手写 swift build + codesign 组合，统一走 `Scripts/package.sh`。本机快速验证用 `ARCHS=arm64` 单架构；脚本自动探测本机自签名证书，找不到才回退 ad-hoc。**修改源码后必须重新打包并覆盖安装，正在运行的 App 才会生效**；`swift test` 通过不代表用户手上的 App 已更新。
- 构建失败归因：先 `git stash` 在干净基线复现同一命令，确认是否改动引入，再逐文件排查；不要直接在报错信息上推断归因。

## 目录结构与模块职责

```
Sources/ClickToKnow/
├── App/            AppDelegate（查询编排）/ 菜单栏 / 设置窗口壳 / 系统设置直达
├── Selection/      全局快捷键（Carbon）+ AX 直读 + ⌘C 抓词事务 + 剪贴板保护 + 划词触发引擎（SelectionPopupMonitor）
├── Interpretation/ 提示词合成 + 五种 API 协议 Provider（释义 / 追问，B站翻译仅释义侧）+ 查询快照/缓存/指纹 + 连接测试
├── Config/         AppConfig（UserDefaults 多配置、追问开关与快捷词、划词开关与最小字数）/ 钥匙串密钥存储 / 供应商预设 / 日志
├── Status/         AppStatusModel 状态聚合 + 辅助功能授权三态 + 历史存储（SQLite）
└── UI/             悬浮窗 ResultPopover / 划词操作条 SelectionPopupPanel / 追问面板 FollowUpPanel / Markdown 渲染 / 设置中心 / 历史窗口
Tests/ClickToKnowTests/   全部单测（网络 mock、密钥替身、独立 defaults suite）
Scripts/                  打包 / 建签名证书 / 卸载
docs/                     本地优化清单与方案（已 gitignore，不入库）
.spec-workflow/specs/     需求规格与任务清单
```

## 核心不变量（改代码前必读）

### 查询链路
- `AppDelegate.handleSelectedText` 入口取一次 `ProviderFactory.snapshot()`，**缓存键、Provider、历史归属全部取自同一份快照**；查询往返期间不得再读 `AppConfig.shared` 的可变值。
- 查询顺序：内存缓存 → 匹配的本地历史（按指纹）→ 实际请求。「重新查询」绕过前两层。
- 所有增量/成功/失败结果落地前必须过 `QuerySession.isCurrent(_:)` 代际校验；关闭弹窗 / 新查询 / 暂停都会让旧会话失效。
- 加载态不排自动关闭（时间上限交给网络层：单请求 20s / 资源 45s），结果落地后才开始阅读倒计时。
- **追问（对选中内容提问）走独立链路**：`ProviderFactory.makeFollowUpAsker(snapshot)` 只在 `usesLLM` 时返回 Provider；追问的选中文本 / 上下文 / 快照取自 `AppDelegate.pendingFollowUp`（与当前释义同一份快照），`invalidateCurrentQuery` 必须连带关闭追问面板。追问结果**不进内存缓存、不参与历史复用**（历史 fingerprint 留空），所以不升 `promptVersion` / `QueryFingerprint.version`。
- 追问面板是释义弹窗的**伴随窗口**：打开期间通过 `ResultPopover.holdOpen` → `AutoCloseScheduler.setHeld` 按住倒计时；两者的「点击外部关闭」互相豁免对方 `windowNumber`；`Esc` 由追问面板优先消费（`escapeHandledByCompanion`），只关追问面板。
- 追问回传的历史轮数由 `AppConfig.followUpHistoryTurns` 决定（0…9999，默认 8；0 = 每问独立不带上文），`FollowUpPanel` 在每次发送时实时读取并经 `FollowUpPrompt.historyForRequest(_:limit:characterBudget:)` 截取：先取最近 N 轮，再按 `FollowUpPrompt.maxHistoryCharacters`（16k 字符）从最早轮次裁剪，单轮超预算时仍保留最近一轮（否则轮数调大反而丢掉当前语境）。轮数上限刻意放开，token 与延迟由字符预算兜底，不随设置值膨胀。该配置只影响追问请求、不进释义缓存键，属纯行为开关：不广播。上下文取词长度由 `AppConfig.contextCharacterLimit` 决定（0…2000，默认 200，按选区两端各取 N 字符），它改变实际发送内容（进缓存键），写入走 `privacyChangedNotification`。设置页这两项都用 `NumericSettingField`（可手输 + 步进器，提交时经 `NumericInput.committedValue` 收敛），不要退回只给 Stepper 的形态。
- 「追问面板常驻」开关（`AppConfig.pinsFollowUpPanel`，默认开启）打开时，点外部**两个窗口都不关**：只让追问面板忽略外部点击没有用——点外部会先关释义弹窗，`invalidateCurrentQuery` 随即把追问面板连带关掉。两个判定入口（`FollowUpPanel.pinsOnOutsideClick` / `ResultPopover.companionHoldsOpen`）都用闭包实时读配置，属于纯 UI 开关：不广播、不进缓存键。
- 追问面板的拖动入口固定为「标题区 `HeaderView` + 卡片空白」：`borderless + nonactivating` 面板没有标题栏，`HeaderView` 覆写 `hitTest` 才不会被 `NSTextField` 吞掉按下事件；输入区必须反向禁止背景拖动（点击聚焦输入框）。拖动后靠 `pinnedTopLeft` 钉住顶边，流式内容变高只向下长。
- 对话区自动跟随以 `ChatTranscriptView.sticksToBottom` 为准（监听 clipView `boundsDidChangeNotification`，距底 ≤ 24pt 即贴底）：流式增量调用不带参数的 `scrollToBottom()`，用户翻看上一轮时不被拽回；只有新提问 / 新回答块才 `scrollToBottom(force: true)`。`render` 与 `scrollToBottom` 必须成对调用——内容变高本身不触发滚动通知，`sticksToBottom` 只在滚动时重判。
- **划词弹窗是第二条取词入口，不是第二条查询路径**：`SelectionPopupMonitor`（鼠标 down/drag/up 序列 → 200ms 防抖 → 代际校验 → 五重抑制 → AX 直读 → 展示前复核）只负责「什么时候取词」，`SelectionPopupPanel`（无边框 nonactivating 胶囊、纯 AppKit 手排）只负责「把动作按钮画出来」，查询一律回到 `handleSelectedText(_:at:context:bypassCache:styleOverride:)`。`styleOverride` 只经 `QuerySnapshot.overridingExplanationStyle(_:)` 覆写模板一个维度（不重推 `usesLLM` / `sendsContext`、不改持久化设置），`promptVersion` / `QueryFingerprint.version` 不升（R6.5）。「翻译」在 `usesLLM == false` 时**不回落系统词典**、不写缓存与历史，只给引导 + 重新查询。
- **翻译模型可与释义模型拆分**（`AppConfig.usesSeparateTranslationModel`，默认关闭）：`ProviderFactory.snapshot(for:from:)` 的 `style` 参数同时决定模板与配置——本次模板是 `.translation` 且开关打开、`translationProfileID` 命中现存配置时，端点 / 模型 / 协议 / 密钥 / 配置指纹改取翻译配置，否则回落生效配置。**`AppDelegate` 必须用 `snapshot(for: styleOverride)` 一次定好「模板 + 模型」**，不得先按释义配置建快照再 `overridingExplanationStyle`（那会把翻译请求发给释义模型）。缓存键 / 历史指纹因含 profileID、apiProtocol、model 天然分键，`promptVersion` / `QueryFingerprint.version` 不升。翻译专用协议（`bilibiliTranslate`）不实现 `FollowUpAsking`，`followUpAvailable` 由 `ProviderFactory.supportsFollowUp` 静态判定（与 `makeFollowUpAsker` 共用同一张穷举协议能力表，不为判断按钮显隐去装配 Provider + Session），`presentFollowUp()` 仍真实装配 asker；只按 `usesLLM` 判断会露出一个点了没反应的「提问」按钮，两者语义一致由 `FollowUpAskingTests` 锁定。
- **B站免费翻译接口**（`APIProtocol.bilibiliTranslate`）：端点 `<baseURL>/chat/completions`，请求体是官方示例的**单条 user 消息**（无 system 消息）+ `temperature: 0` + `max_tokens: 1024` + `chat_template_kwargs.enable_thinking: false`；翻译指令由模板 / 输出语言 / 自定义提示词生成，上下文前置并标注「不要翻译这部分」；密钥为空**不发** Authorization（免费端点，空 Bearer 会被网关判为无效）；「免密钥」按协议判定（`APIProtocol.isTranslationOnly`），不只靠 baseURL 反查预设，端点改成镜像地址仍算可用。它只会翻译，设置列表标注「仅翻译」；**不要**给它加追问实现。
- **AX 直读的三级策略**（`AXSelectionReader`）：① 聚焦元素的 `AXSelectedText`；② 读不到就沿祖先链（至多 6 级）找「确实有选中文本」的元素——Safari / Chrome 把网页文本挂在 `AXWebArea` 上，聚焦元素往往只是它的子节点；③ 再退回 `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange`（WebKit/Blink 的网页选区常只暴露标记范围）。选区矩形同理：优先按字符区间算，否则用 `AXBoundsForTextRange` / `AXBoundsForTextMarkerRange`，都拿不到才退回鼠标抬起点。Chromium 系（Chrome / Edge / Electron）默认**不构建 AX 树**（连 `kAXFocusedUIElement` 都返回 NoValue）：先按需设置 `AXManualAccessibility` / `AXEnhancedUserInterface` 再重试，该开关留在目标进程内、读完不关（反复开关会让每次取词多付一次树重建）。诊断日志只记层级 / role / 错误码，**不记选中文本**。
- **输出期间点外部不关闭**：`ResultPopover.showLoading` 会把 `isReceivingOutput` 置真、`show` / `close` 置假；点外部判定收敛在 `ResultPopover.shouldDismiss(isPinned:isReceivingOutput:companionHoldsOpen:clickedWindowNumber:panelWindowNumber:companionWindowNumbers:)`（`PopoverDismissPolicyTests` 覆盖）。输出中点别的窗口（鼠标失焦）只会让弹窗留在原处，不会取消流式请求；`Esc` 与关闭按钮仍可主动取消。
- **翻译长文本的原文/译文对照是纯展示**：`TranslationPresentation` 只对「模板是 `.translation` + 真走 LLM + 原文 ≥ `originalDisplayMinLength`（30）字或含换行」生效；`AppDelegate` 在查询开始时排一次原文块，流式增量只重排译文。历史/缓存/复制都只含译文，`AppConfig.showsTranslationOriginal`（默认开）属纯 UI 开关：不进缓存键、不广播，下一次查询生效。
- 划词操作条的关闭全集：点按钮 / 点外部 / 任意按键 / 10 秒无操作 / 前台应用切换 / 暂停取词 / 关开关 / LLM 或隐私配置变更 / **任一查询开始或取词失败提示**（`handleSelectedText` 与 `handleSelectionFailure` 入口都会 `close()`，幂等）。它与结果弹窗**互不持有状态**：不暂停、不刷新结果弹窗的阅读倒计时。自动路径**永不触碰剪贴板**（不模拟 ⌘C），键盘选区不触发，任何抑制都静默（debug 日志不含选中文本）。

### 提示词与指纹
- 系统提示词合成单点收敛在 `ExplanationStyle.systemPrompt(outputLanguage:customPrompt:)`，各协议统一经 `LLMEndpointConfig.systemPrompt` 取用（B站翻译在非翻译模板下同样取它当指令）。自定义提示词是**附加要求**，不替换模板。
- 追问有独立的提示词合成 `FollowUpPrompt.systemPrompt(userPrompt:)`（经 `LLMEndpointConfig.followUpSystemPrompt` 取用）：不套释义模板的字段格式，但沿用输出语言与自定义要求两条约束；用户消息固定「问题在前、选中文本围栏包裹、上下文可选（空串等同 nil）」。
- 缓存键必须覆盖所有改变释义内容的输入：来源（词典/LLM）、词条（保留大小写）、上下文摘要、端点、模型、协议、配置 id、模板、输出语言、自定义提示词摘要。
- **提示词语义或指纹维度变化时，必须递增 `InterpretationCache.promptVersion` 与 `QueryFingerprint.version`**；历史指纹由缓存键派生，两处不得漂移。自定义提示词只以 SHA-256 摘要进指纹，原文不落日志与历史库。

### 历史与线程归组
- 历史仍按**扁平行**存 SQLite（追问可单独删除 / 收藏 / 导出），归属靠 `HistoryEntry.threadID` 指针：释义记录为 nil，追问指向所属词条 id（`threadID` 是持久化契约，不得改语义；结构版本 `HistoryDatabase.schemaVersion` 已到 2）。
- 追问落库必须走 `FollowUpPrompt.historyContent(answer:about:)` 统一加 `_针对：…_` 标记；`AppDelegate.pendingFollowUp.threadID` 在释义记录落盘（`recordHistory`）与复用历史（`showReused`）两处回填，漏一处就会出现孤儿追问。
- 列表按线程归组：`HistoryListing` 一次派生出 `Thread` / `sections.threads` / `visibleThreads(collapsedDays:)`，**UI 一律遍历线程而非记录**；关键词筛选与收藏判定都以整组为单位（任一记录命中即整组可见），否则会读到半截对话。
- 旧的追问数据没有 `threadID`，归组靠 `FollowUpPrompt.historySubject(in:)` 解析正文标记 + 同名词条 / 摘要「…」前缀匹配兜底（`HistoryListing.legacyParent`）；根记录缺失时仍以 `root == nil` 的线程成组展示，标题从标记恢复。
- 删除词条必须**级联删除其追问**（`HistoryStore.remove(id:)`），`HistoryListing.visible` 的逐条口径只用于导出与计数，两者不能混用。
- **长文本词条在详情页不当标题**：`HistoryListing.Thread.hasLongTitle`（含换行或 > 80 字）为真时，标题只显示 `compactTitle`（首行非空、空白压缩、最多 80 字 + …，列表行同样用它）；完整原文放进详情页「原文」块，默认 `lineLimit(4)`，可展开 / 收起（`expandedOriginalThreads` 按记录 id 记忆）并支持「复制原文」。否则整段原文按 `title2.bold()` 渲染会把详情页上半屏撑满、动作按钮与元信息被挤到中部（实机截图反馈）。
- **学习热力图只读当前保留的历史**：`HistoryActivity` 在 entries / 年份变化时一次性派生，每条释义与追问各计一次，按当前时区自然日、周一起始与固定五档统计；不受历史搜索 / 来源 / 收藏筛选影响。自动裁剪后早期数据随之消失，页面必须保留这一说明，不得把零值包装成完整全量历史。热力图与历史列表共用 `HistoryView.entries` 和 `didChangeNotification` 刷新链路；日清单跳转用未筛选 `HistoryListing.thread(containing:)` 反查线程后写手动 selection，不改数据库结构、不新增 Store 订阅、不恢复 `List(selection:)`。

### 配置与状态
- `AppConfig` 任何写配置的入口（setter / 密钥读写 / profile 增删）都必须发 `llmConfigChangedNotification`：AppDelegate 据此清内存缓存，AppStatusModel 据此刷新。漏发 = 跨页状态过期 + 旧缓存串味。**唯一例外**是不改变释义内容、也不进缓存键的纯 UI 开关（`showsFollowUpPrompt` / `followUpShortcuts` / `pinsFollowUpPanel`）：它们刻意不广播，否则 AppDelegate 会清缓存并关掉正在展示的弹窗。`showsDockIcon`（程序坞图标显隐）同属这类纯 UI 开关，但额外发一条**专用**广播 `dockIconVisibilityChangedNotification`，AppDelegate 只据此切激活策略（`.regular` ↔ `.accessory`），不碰查询会话与缓存。划词弹窗的两条键同理：`selectionPopupEnabled` 只在值变化时发专用广播 `selectionPopupSettingsChangedNotification`（AppDelegate 据此装卸鼠标监听并收起操作条，**不发** llmConfigChanged），`selectionPopupMinLength` 属纯行为开关，**不广播**（触发器每次判定实时读取，读侧按 `1...20` 收敛）。翻译模型两条键（`usesSeparateTranslationModel` / `translationProfileID`）**不是纯 UI 开关**：它们决定翻译实际发往哪个端点 / 模型，会改变释义内容，setter 值变化即发 `llmConfigChangedNotification`。删除配置要清掉指向它的 `translationProfileID`；编辑导致端点主机变化（生成新 UUID）时要把 `translationProfileID` 重映射到 replacement，否则选中项悬空、设置页显示一个不存在的选择。
- LLM 可用性判定唯一口径是 `AppConfig.LLMStatus` 三态（notConfigured / missingKey / ready），任何页面不得自行用布尔值重新推断。
- 密钥读取优先级：环境变量 → 本次运行 → 按 profile 的钥匙串条目 → 已归属的遗留明文。密钥按 profile 隔离写入（`setAPIKey(_:for:)`）。

### 隐私
- AX 直读与剪贴板兜底两条路径都在**交付前**复核隐私条件（目标应用切换 / 安全输入 / 黑名单）；剪贴板兜底不得误用或覆盖用户手动复制。
- 内置密码管理类应用黑名单永不抓取；错误响应体经脱敏（打码凭证、去标签、限长）后才可进 UI/日志。

## 编码规范

- 注释用中文：属性/类型用 `///` 文档注释，实现细节用 `//` 行内说明；解释「为什么」而非复述代码。
- **持久化 rawValue 是契约**：`APIProtocol` / `ExplanationStyle` / `OutputLanguage` 等枚举的 rawValue 直接进 UserDefaults / SQLite，已发布值不得修改（`openAICompatible` 是保留的历史键名）。
- SwiftUI 约束：设置窗口固定 contentSize（当前高 700）不可调大小，加行要评估高度；`NSViewRepresentable` 进 Form 必须 `.frame(maxWidth: .infinity)` 否则塌陷为 0 宽。
- 设置中心交互分工：LLM 页只做「结论卡 + 列表」，字段编辑与连接测试一律进弹窗（`LLMProfileEditorSheet` / `CustomPromptEditorSheet` / `FollowUpShortcutsEditorSheet`）；快捷键页先录制后「应用」两步式。弹窗提示分校验错误（红）与中性信息（secondary）两级。
- 新增 LLM 协议：实现 `InterpretationProvider`（可选 `StreamingInterpretationProvider` / `LLMPinging` / `StreamingFollowUpAsking`），在 `ProviderFactory` 注册；请求统一走 `LLMProviderSupport.makeSession()`。释义与追问只差 system/user 两段文本，请求体构造必须复用同一个 body 函数，不得复制粘贴鉴权与消息结构；OpenAI 兼容类的**响应解析与流式解析**统一走 `LLMProviderSupport.fetchChatContent` / `streamChatContent` / `makeLLMResult`，不要各写一份 `choices[].message.content`。
- `nonactivating` 面板要接收键盘输入必须子类放开 `canBecomeKey`（见 `FollowUpPanel.KeyablePanel`），不要改成激活应用抢前台焦点；无边框窗口的高度不能依赖 `systemLayoutSizeFitting`（NSStackView 不支持），用「根视图给足高度 → 两次 `layoutSubtreeIfNeeded()` → 量内容 frame」回填。

## 测试规范

- 回归门槛：`swift build` + `swift test` 全绿；**不启动 GUI / NSApplication**（会抢焦点、触发权限弹窗），视觉验收留给用户实机。
- 配置类用例用独立 `UserDefaults(suiteName:)` + `TestHelpers.InMemorySecretStore`，tearDown 清理 suite 与 plist，不污染真实配置、不触碰真实钥匙串。
- 网络用例全部经 `MockURLProtocol`（`TestHelpers.bodyData(of:)` 取请求体），不发真实请求；请求体级断言是验证提示词/鉴权头的主要手段。
- 不触碰真实剪贴板与辅助功能授权；取词事务用可注入替身覆盖。
- 性能基准放在 `HistoryPerformanceTests`，默认 `XCTSkip`，环境变量开启。

## Git 与发布规范

- 提交信息：Conventional Commits + **中文描述**。单模块带 scope（`feat(app): …` / `fix(ci): …`）；docs / test / build 等横切类不带 scope；跨模块可拆原子提交或不带 scope 的 `feat:` 正文分段。
- **git 配置只改项目 local（`git config --local`），绝不修改全局 ~/.gitconfig**（user.name / user.email 等）。仓库为单一作者身份，唯一远端 origin；操作身份后验证 local 与 global 实际生效值。
- 分支随任务新建（如 `feature/<主题>-<日期>`），以 `git status` 当前分支为准；**推送需用户显式要求**，提交前跑 `swift test` 门禁。
- 发布靠推版本号 tag 触发 `.github/workflows/release.yml`（校验 tag 名 → package.sh → 创建 Release）。CI 为 ad-hoc 签名未公证；不要删除重建同名 tag（关联 Release 会变草稿）。
- 本机自签名证书是为保住 TCC 辅助功能授权；签名相关改动先读 `Scripts/make_signing_cert.sh` 与清单里的签名决策。

## 已知陷阱（历史事故，勿复现）

1. **鉴权头含换行被 CFNetwork 静默剥离 → 401**：所有构造 Authorization / x-api-key / x-goog-api-key 头的路径必须经 `LLMProviderSupport.sanitizedAPIKey`（剥除**全部**空白，不是 trim 首尾）。绕过 `LLMEndpointConfig` 的直连请求（如 ModelCatalogFetcher）要自行清洗。回归用例同时断言「脏值变干净」与「合法值不被改动」。
2. **计算属性当缓存用**：SwiftUI body 里多处读同一计算属性 = 每次渲染多遍全量扫描。大列表派生结果用一次性计算 + 状态持有（参考 `HistoryListing`）。
3. **批量注释/编辑错位**：SearchReplace 多处编辑先确认锚点唯一，编辑后重读区间，防止注释插到声明之后或函数名与函数体错位。
4. **管道末端恒成功误判**：`cmd | grep | head && echo FAIL` 无法判定被测命令成败，先捕获输出到变量再判空。
5. **覆盖安装后辅助功能失效**：先 `tccutil reset Accessibility <bundleID>` 再触发授权提示；App 内有授权三态识别与一键修复兜底，勿改回两态。
6. **SwiftPM 产物目录漂移**：`.build/release` 是指向最近一次构建架构目录的符号链接，逐架构构建再 lipo 时不得写死该路径；用 `swift build -c release --arch <arch> --show-bin-path` 取真实产物目录，切片复制到独立目录再合并。
7. **`List(.sidebar)` 的 `Section` 折叠态不可控**：原生组标题被渲染成灰底整高行、折叠后整组隐藏且无法指定默认展开（历史窗口实机事故）。要「可折叠分组」用平铺行 + 自管 `collapsedDays: Set<Date>`：不透明色带底遮掉原生行高亮、`onTapGesture` 切换折叠、`onHover` 里 `NSCursor.pointingHand.set()` 给小手（`disabled(true)` 会连手势一起禁掉，不可用；`selectionDisabled` 需 macOS 14）。**选中也不要走 `List(selection:)`**：无 tag 的标题行会以隐式索引参与原生选中映射，与有 tag 的条目行混排时点击位置与实际选中 id 错位（左侧高亮与右侧详情脱节，二次实机事故）；改行内 `onTapGesture` 手动写 selection + 自绘选中底，方向键导航用 `onMoveCommand` + `HistoryListing.visibleThreads(collapsedDays:)`。
8. **纯 AppKit 壳窗口不桥接 SwiftUI `.toolbar`**：`NSWindow` + `NSHostingController` 不像 WindowGroup 会自动建工具栏，窗口没有 `NSToolbar` 时 `.toolbar` 内容（含 NavigationSplitView 原生侧栏开关）整体不渲染——侧栏折叠后无任何开关可再展开（历史窗口实机事故）。壳里必须显式 `window.toolbar = NSToolbar(...)`；侧栏显隐自管 `columnVisibility` 绑定 + 工具栏显式开关按钮，macOS 14+ 用 `.toolbar(removing: .sidebarToggle)` 去原生开关防双份。
9. **固定签名保得住辅助功能授权，保不住钥匙串密钥**：钥匙串条目 ACL 有两层——「受信任应用」（固定证书后稳定）与「分区列表」（自签名证书没有 Team ID，securityd 按二进制 cdhash 划分分区，重新打包即变）。覆盖安装后密钥必须再「始终允许」一次，这不是 bug：`SecItemUpdate + kSecAttrAccess` 返回 0 但不改分区，非创建者删除条目报 `-25244 errSecInvalidOwnerEdit`，`kSecUseDataProtectionKeychain` 对无 Apple entitlement 的进程报 `-34018`。不要再尝试程序化免除（探针见 `.debug/aclprobe*.swift`）；可做的是把授权入口做顺（菜单栏密钥条目 + 状态页按钮），根治只能换 Developer ID 证书。
10. **AppKit 枚举成员名跨 SDK 改名 → 本地过、CI 挂**：macOS 27 SDK 把 `NSTextTableAutomaticLayoutAlgorithm` 的 Swift 名改成 `.automatic`、`NSTextBlockAbsoluteValueType` 改成 `.absolute`，旧名以 `NS_SWIFT_NAME` 别名保留（见 `NSTextTable.h`）；CI 的 macOS 15 SDK 只认旧名。本机写新名 → `swift build` 通过，CI 报 `type 'NSTextBlock.ValueType' has no member 'absolute'`。遇到「本机通过、CI 编译失败」先查是否用了新 SDK 的改名成员；两边都有名称时写旧名（本机不产生弃用警告，已实测）。

## 文档维护

- `docs/optimization-backlog.md`（本地，不入库）：区分「已实现并有单测」「待 GUI 实机验收」「仍待处理」，**不得把未做实机验证的项写成已完成**；每轮改动后更新测试计数与条目。
- `README.md`：面向用户的功能描述，功能变更时同步。
- `.spec-workflow/specs/`：需求编号（R1…/NFR）与任务清单，大改动先对照规格。