# Requirements Document — 翻译模型拆分与免费 B 站翻译接口

## Introduction

ClickToKnow 的「翻译」能力复用释义大模型（`ExplanationStyle.translation` 模板），模型、端点、密钥全部跟着「当前使用」的 API 配置走。本期解决两个使用痛点：

1. **没有零成本的翻译通道**：用户只想翻译，却必须先配置一套付费大模型。需求方提供哔哩哔哩公开的 `index-translate` 接口（`https://index-translate.bilibili.com/v1/chat/completions`，模型 `Index-Translate-35B-A3B`，无需 API Key），希望作为翻译的免费选项内置。
2. **翻译与释义被迫共用模型**：释义想用推理强的贵模型、翻译想用便宜快的模型时无法拆开。需求方要求用开关控制「翻译模型」与「释义模型」分离。

预期结果：设置页「大模型」新增「翻译模型」分区；关闭开关时行为与升级前完全一致（共用）；打开后可指定另一套已配置 API 专供翻译，并可一键添加免费 B 站翻译（无需密钥）。翻译与释义的缓存、历史、追问语义保持不变。

## Alignment with Product Vision

- **零第三方依赖**：B 站接口按 OpenAI 兼容思路手写 URLSession 对接（SSE 复用既有共享解析），不引入 SDK。
- **隐私与凭证**：免费端点不要求鉴权，密钥为空**不发** Authorization 头；不新增任何遥测。
- **单一查询链路**：只改「用哪套配置」，不改查询编排；缓存键/历史指纹继续由快照派生，天然分键。
- **默认不打扰**：新开关默认关闭，升级用户配置与行为零变化。

## 术语

- **释义模型 / 生效配置**：`AppConfig.activeProfile`，即设置页「当前使用」那套。
- **翻译模型**：`AppConfig.translationProfile`，只有「开关打开 + 选中的配置仍存在」时才非 nil。
- **翻译专用协议**：`APIProtocol.bilibiliTranslate`，只会翻译，不参与追问。
- **翻译动作**：划词弹窗「翻译」按钮（`styleOverride = .translation`）与释义模板被设为「翻译」时的查询。

## Requirements

### Requirement 1：免费 B 站翻译接口

**User Story:** 作为只想翻译的用户，我希望不配置任何密钥就能用上可用的翻译，以便零成本开始使用。

#### Acceptance Criteria

1. 系统 SHALL 提供 `APIProtocol.bilibiliTranslate`（持久化 rawValue `"bilibiliTranslate"`，一旦发布不得修改），展示名「B站翻译（免费）」。
2. 系统 SHALL 内置预设「哔哩哔哩翻译（免费）」：Base URL `https://index-translate.bilibili.com/v1`、推荐模型 `Index-Translate-35B-A3B`、`apiKeyOptional = true`。
3. 请求 SHALL 发往 `<baseURL>/chat/completions`，请求体包含：`model`、**单条 `role = user` 的消息**（不带 system 消息）、`temperature: 0`、`max_tokens: 1024`、`chat_template_kwargs: { enable_thinking: false }`、`stream` 布尔。
4. 用户消息 SHALL 为「（可选上下文块）+ 翻译指令 + 空行 + 原文」：
   - 翻译模板 + `outputLanguage == .auto`：指令说明「原文为中文则译为英语，否则译为简体中文」，并「只输出翻译结果」；
   - 翻译模板 + 显式语言：指令指定该目标语言；
   - 有自定义提示词：作为「额外要求」追加在指令后；
   - 上下文（受隐私开关裁剪后）SHALL 放在指令之前，并明确标注不要翻译。
5. 免费端点密钥为空时 SHALL NOT 发送 `Authorization` 头；有密钥时 SHALL 发送 `Bearer <清洗后的密钥>`。
6. 系统 SHALL 支持非流式整包与 SSE 流式两种响应；非 2xx、空正文、无法解析的响应分别归类为既有 `InterpretationError`。
7. 连接测试 SHALL 可用（按翻译请求格式发最小请求）；「拉取模型」SHALL 可用（`GET /v1/models`，空密钥不带鉴权头）。
8. 该协议 SHALL NOT 实现 `FollowUpAsking`；使用它完成的翻译查询，释义弹窗 SHALL NOT 展示「提问」入口（不能露出点了没反应的按钮）。

### Requirement 2：翻译模型与释义模型拆分

**User Story:** 作为成本敏感的用户，我希望释义和翻译各用各的模型，以便按用途选择性价比。

#### Acceptance Criteria

1. `AppConfig` 新增两个持久化键：`usesSeparateTranslationModel`（Bool，默认 `false`）、`translationProfileID`（UUID 字符串，可空）。两者写入后 SHALL 广播 `llmConfigChangedNotification`（改变翻译实际请求的端点，必须清缓存并收起旧结果）。
2. 当且仅当「本次模板为 `.translation` + 开关打开 + `translationProfileID` 命中现存配置」时，本次查询的端点 / 模型 / 协议 / 密钥 / 配置指纹 SHALL 取自翻译配置；其余情况 SHALL 回落生效配置（开关打开但未选、选中项被删、非翻译模板）。
3. 快照 SHALL 在查询入口一次定好「模板 + 配置」：`ProviderFactory.snapshot(for:)` 的 `style` 参数决定模板，并据此决定是否取翻译配置；SHALL NOT 先按释义配置建快照再覆写模板（那会把翻译请求发给释义模型）。
4. 缓存键与历史指纹 SHALL 继续由快照派生（含 profileID / apiProtocol / model / baseURL），翻译与释义、不同翻译模型之间天然不串；本特性 SHALL NOT 递增 `InterpretationCache.promptVersion` 或 `QueryFingerprint.version`（未改既有提示词语义、未加指纹维度）。
5. 删除配置时 SHALL 清理指向它的 `translationProfileID`；编辑配置导致端点主机变化（生成新 id）时 SHALL 把 `translationProfileID` 换成新 id，避免选中项悬空。
6. 翻译模型不可用（缺端点/模型/密钥，或开启「仅本地词典」）时，翻译动作 SHALL 维持既有「翻译守门」：不回落系统词典、不写缓存与历史，只给引导提示（文案需提示检查翻译模型）并提供「重新查询」。
7. 历史记录 SHALL 记录本次实际使用的模型名（翻译时即翻译模型），不谎报为释义模型。
8. 追问链路 SHALL 沿用本次查询的快照；翻译专用协议不支持下述入口（见 R1.8）；通用模型作为翻译模型时追问照常可用。

### Requirement 3：设置界面

**User Story:** 作为用户，我希望在一个地方看清「翻译用哪个模型、是否可用」，并能一键接入免费翻译。

#### Acceptance Criteria

1. 「大模型」页 SHALL 新增「翻译模型」分区：`翻译使用独立模型` 开关（默认关）。
2. 开关打开时 SHALL 展示「翻译模型」下拉：选项含「跟随释义模型」（空选择）与全部已配置 API（标题为「模型名 · 协议」）。
3. 分区 SHALL 提供「添加免费 B 站翻译模型」按钮：无同端点配置时创建一条（协议 `bilibiliTranslate`、预设端点与模型），已有则复用，并自动打开开关、选中该配置；操作后给出结果提示。
4. 分区 SHALL 展示当前实际生效的翻译模型与可用性（可用 / 缺密钥 / 配置不完整 / 尚未配置），只在渲染期使用设置页顶部已读出的快照数据。
5. 已配置 API 列表 SHALL 对翻译专用协议标注「仅翻译」，切换启用时提示其只擅长翻译。
6. API 编辑弹窗 SHALL 提供该协议的 Base URL / Model 占位符与协议说明；缺密钥预警 SHALL NOT 对免密钥预设（Ollama、B站翻译）误报。
7. 设置窗口仍为固定 700 高、可滚动，SHALL NOT 改动窗口尺寸契约。

### Requirement 4：验证与文档

1. `swift build` 与 `swift test` 全绿；新增用例覆盖：请求体 / URL / 鉴权头 / 流式与非流式解析 / 错误分类、翻译模型选择的全部回退分支、缓存键分键、配置持久化与广播、预设反查。
2. 不启动 GUI、不发真实网络请求；真实端点仅由人工 curl 冒烟确认。
3. `README.md`、`AGENTS.md`、`docs/optimization-backlog.md` 与 `.spec-workflow/specs/translation-model/` 同步更新。