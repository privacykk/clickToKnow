# Tasks Document — 翻译模型拆分与免费 B 站翻译接口

> 依赖顺序执行；每步 `swift build`，收尾 `swift test`。对应需求见 `requirements.md`（R1 接口 / R2 拆分 / R3 设置 / R4 验证）。

## 写范围边界

| 任务 | 文件 | 说明 |
| --- | --- | --- |
| T1 | `Interpretation/APIProtocol.swift`、`Interpretation/LLMProviderSupport.swift`、`Interpretation/OpenAICompatProvider.swift` | 新增协议；把 OpenAI 兼容的收发/解析抽成共享支撑件（避免两个 Provider 复制鉴权与响应结构） |
| T2 | `Interpretation/BilibiliTranslateProvider.swift`（新增） | 免费翻译客户端：请求体、指令/上下文排版、SSE、ping |
| T3 | `Config/ProviderPresets.swift` | 免费预设 + 一键创建所需稳定 id |
| T4 | `Config/AppConfig.swift` | 两个配置键、翻译配置解析、删除/换端点重映射、状态 |
| T5 | `Interpretation/ProviderFactory.swift` | `snapshot(for:from:)` 按模板选配置；注册新协议 |
| T6 | `App/AppDelegate.swift` | 改用 `snapshot(for:)`；更新翻译守门文案；追问入口按实际能力隐藏 |
| T7 | `Interpretation/LLMConnectionTester.swift`、`ModelCatalogFetcher.swift`、`UI/Settings/LLMProfileEditorSheet.swift` | 新协议的连接测试、模型目录、占位符与说明 |
| T8 | `UI/Settings/LLMSettingsTabView.swift` | 「翻译模型」分区与一键添加 |
| T9 | `Tests/ClickToKnowTests/BilibiliTranslateProviderTests.swift`（新增）、`TranslationModelTests.swift`（新增）、`ProviderPresetsTests.swift`、`LLMConnectionTesterTests.swift` | 单测与既有用例适配 |
| T10 | `README.md`、`AGENTS.md`、`docs/optimization-backlog.md`、本目录 | 收尾 |

**零改动清单：** `InterpretationCache.swift` / `QueryFingerprint.swift`（键维度与版本号不变，R2.4）、`QuerySnapshot.swift`（覆写语义保留，翻译模型选择在 Factory 完成）、`HistoryStore` 及历史层、`FollowUpPrompt.swift` / `FollowUpPanel*.swift`、`SelectionPopup*`（只经 `styleOverride` 触达翻译）。

## 契约常量（冻结）

```swift
// APIProtocol rawValue（UserDefaults / JSON 持久化）
"bilibiliTranslate"             // 展示名「B站翻译（免费）」，isTranslationOnly == true

// UserDefaults 键
"usesSeparateTranslationModel"  // Bool，默认 false；setter 广播 llmConfigChanged
"translationProfileID"          // UUID 字符串，可空；setter 广播 llmConfigChanged

// 免费预设
ProviderPresets.bilibiliTranslateID = "bilibili-translate"
baseURL  = "https://index-translate.bilibili.com/v1"
model    = "Index-Translate-35B-A3B"
apiKeyOptional = true

// 请求体（官方示例）
temperature = 0
max_tokens  = 1024
chat_template_kwargs = ["enable_thinking": false]
messages    = 单条 role=user（无 system）
```

## 执行记录

1. **T1**：`APIProtocol` 加 `bilibiliTranslate` / `isTranslationOnly`；`LLMProviderSupport` 新增 `ChatCompletionResponse`、`ChatCompletionChunk`、`fetchChatContent(_:session:timeoutSeconds:)`、`streamChatContent`、`makeLLMResult`，`OpenAICompatProvider` 改为调用共享实现（行为不变，既有 SSE 用例通过）。
2. **T2**：新增 `BilibiliTranslateProvider`：URL 拼接、单条 user 消息、上下文前置、`ping`（max_tokens 16 / 15s）、空密钥不发 Authorization、流式与非流式共用共享解析。
3. **T3**：`ProviderPresets.bilibiliTranslate`（静态常量并入 `all`）与 `bilibiliTranslateID`；免密钥判定同时按 `APIProtocol.isTranslationOnly`，端点改成镜像地址也仍可用。
4. **T4**：`usesSeparateTranslationModel` / `translationProfileID` / `translationProfile` / `effectiveTranslationProfile` / `translationLLMStatus`；`deleteProfile` 清理悬空 id；`saveEditedProfile` 换端点时把 id 重映射到 replacement。
5. **T5**：`ProviderFactory.snapshot(for:from:)`——`style` 决定模板，模板为翻译且独立模型可用时取翻译配置；`make(endpoint:apiProtocol:)` 注册新协议。
6. **T6**：`handleSelectedText` 改用 `snapshot(for: styleOverride)`；守门文案补充「检查翻译模型」；`followUpAvailable` 改为实际询问 `ProviderFactory.makeFollowUpAsker`。
7. **T7**：连接测试装配、模型目录（`GET /models`、空密钥不带鉴权）、编辑弹窗占位符 / 协议说明 / 缺密钥预警。
8. **T8**：「翻译模型」分区：开关、模型下拉（含「跟随释义模型」）、一键添加免费 B 站翻译、状态提示；列表行标注「仅翻译」。
9. **T9**：两个新测试文件（18 + 15 项）+ 预设 / 连接测试既有用例适配；`swift test` 486 项全绿。
10. **T10**：文档同步；`ARCHS=arm64 ./Scripts/package.sh` 重新打包覆盖安装后实机验收。

## 实机验收清单（GUI）

1. 「大模型 → 翻译模型」打开开关后能看到下拉与「添加免费 B 站翻译模型」按钮；添加后自动选中、提示可用。
2. 划词弹窗点「翻译」：结果为译文（无密钥、免费接口），且不展示「提问」按钮。
3. 关闭开关后翻译回到释义模型；释义结果与升级前一致。
4. 把释义模板设为「翻译」时同样走翻译模型。
5. 删除/编辑正在被选作翻译模型的配置：下拉自动回落「跟随释义模型」或跟随新 id，不出现悬空选中项。
6. 翻译模型缺密钥时点「翻译」：给出「检查翻译模型」引导，不回落系统词典、不写历史。
7. 设置窗口仍可滚动，高度契约未变；亮暗模式下新增分区文案正常。