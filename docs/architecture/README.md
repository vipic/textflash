# 架构与模块

本页描述 TextFlash 当前代码如何协作。开发命令见 [`DEVELOPMENT.md`](../DEVELOPMENT.md)，发布流程见 [`RELEASE.md`](../RELEASE.md)，按应用/场景写死的逻辑见 [`customization-inventory.md`](../customization-inventory.md)。

## 运行时形态

- SwiftPM executable（`swift-tools-version: 6.0`，`swiftLanguageModes: [.v6]`），macOS 14+，零第三方依赖。
- 菜单栏应用：`LSUIElement=true`，启动时 `NSApp.setActivationPolicy(.accessory)`；只有片段管理窗口的生命周期决定 Dock 与 ⌘Tab 身份：创建时切为 `.regular`，失焦、编辑片段和最小化不改变策略；关闭后下一轮主队列确认未重开；若没有其他可见托管窗口，先让系统切换前台应用，等 TextFlash 失活且其他应用已成为前台时才降为 `.accessory`，不按固定延时猜测菜单栏交接时机。后台关窗不主动切换焦点；有辅助窗口可见时保留该窗口，不隐藏整个应用。`presentWindow` 只管理窗口焦点，设置、关于及更新窗口不参与策略切换。
- 单例：`EventController.shared`（键盘监听与注入）、`AppSettings.shared`（设置读写）、`DatabaseManager.shared`（SQLite）、`MenuBarManager.shared`（状态栏）、`UpdateChecker.shared`（更新）。

### 启动顺序

1. `TextFlashApp.main`：`CommandLine.arguments` 非空时交给 `CLIController.handleIfNeeded`，处理完直接 `exit`，不启动 GUI 与事件监听。
2. `AppDelegate.applicationDidFinishLaunching`：设 accessory、构建应用菜单、安装编辑快捷键本地监听、`MenuBarManager.setup()`、把数据库片段载入 `EventController`、`EventController.start()`、首次前台启动打开片段管理、展示上次更新失败报告。主面板首次展示后记录 `TextFlashHasPresentedSnippetWindow`；登录项和显式后台启动不弹出主面板。设置仅通过菜单或 ⌘, 打开。
3. 订阅 `.textFlashSnippetsDidChange`（重载匹配表）与 `.textFlashLanguageDidChange`（重建菜单与窗口标题）。
4. `applicationWillTerminate`：移除快捷键监听、`EventController.stop()`。

## 文本展开数据流

```text
CGEvent tap（cgAnnotatedSessionEventTap，订阅 keyDown 和鼠标按下，后者只清空输入状态）
  → 过滤自身注入事件（eventSourceUserData == "SNIP"）
  → 以 eventTargetUnixProcessID 为候选目标，首字符在回调外采样控件，匹配时实时复核焦点
  → 过滤 TextFlash 自身窗口、排除列表、Cmd/Ctrl 修饰键
  → EventController 维护输入缓冲，中文标点归一为英文触发符
  → SnippetMatcher（Trie）匹配最长后缀；裁剪缓冲时保留潜在缩写前的一个字符，供“仅词边界”检查
  → 检查 Secure Event Input 和 AX 文本框角色，记录原前台进程及焦点元素
  → 主队列展开变量，得到文本与 {cursor} 偏移
  → discardMarkedText()（清输入法组合）+ 5ms 等待
  → 用与匹配器相同的中文标点规则核对可读取的等长缩写前缀，选择直接替换或模拟退格
  → 直接替换使用 AX 选区，模拟退格后使用 Unicode 或用户指定的粘贴
  → 按设置播放内置提示音（打包音效，默认开启）
  → 直接替换优先用 UTF-16 选区定位 {cursor}，键盘路径延迟 20ms 发送左箭头
```

不变量：tap 回调只做内存与轻量 AX 查询，不做磁盘/网络/大字符串处理；注入事件使用 `.privateState` 事件源并携带标记，不得被自身再次处理；已识别的安全输入框不展开，焦点缺失仅允许下述兼容例外。清除输入法组合、退格、AX/Unicode 写入、延迟复核和光标移动前重新确认安全状态、前台 PID 和 AX 焦点身份；不符则取消，不向新焦点重放。

## 注入策略

所有应用采用同一套规则。跨进程浮窗的全局焦点无值时，在事件回调外检查接收进程的 `AXManualAccessibility`。仅在属性明确关闭且可写时请求开启，不改系统权限，不重放输入，不将请求成功视为写入授权。浮窗和前台应用分属不同进程时，仅在能确认普通文本框或可编辑搜索控件拥有焦点时展开，无法确认时不向背后的应用发送文本。若浮窗报告的是结果项，会在同一窗口复核实际输入框。若两次查询都没有返回焦点元素，TextFlash 还会在接收进程的焦点窗口或唯一窗口内查找明确聚焦的文本框。同一进程内，系统和前台进程的焦点查询都返回无值（-25212），或应用只返回标准窗口时，TextFlash 会向原进程定向发送 Unicode。能识别窗口时，切换窗口会取消展开。系统安全输入开启、识别到密码框或前台进程变化时仍会停止。焦点缺失或只能识别窗口时，无法区分窗口内的控件，若应用自绘密码框未启用系统安全输入，建议将该应用加入排除列表。兼容路径与普通路径之间切换时取消本次注入。

`FocusResolver` 解析控件，`InjectionGuard` 复核身份和安全状态，`InsertionStrategy` 选择方式，`TextInjector` 执行。鼠标点击、导航键、应用切换会清除缓冲。注入期间收到用户按键会放行并停止余下步骤。已拦截的末键不向新焦点重放。

| 条件 | 行为 |
| --- | --- |
| 仅有窗口或焦点双路无值 | 仅使用进程定向 Unicode |
| 非网页控件有选区、光标越界或可读取前缀与缩写不符 | 有选区时停止；无选区且非空前缀不匹配时，尚未写入前允许等待 35 ms 复核一次。必须仍是原焦点且完整前缀验证通过，否则停止，不盲退格 |
| Rex 主窗口文本区 + 鼠须管简体，复核仍不匹配 | 仅当光标前能核实起始标点、其余前缀是小写 ASCII 字母且未按住修饰键时，向原进程定向发送左 Shift 提交编码，60 ms 后复核输入源、焦点及安全状态并配对切回。完整前缀必须在预期范围内读回，否则停止；不发送回车，不再重试 |
| 已确认文本控件，用户指定粘贴 | `PasteboardBackup` 完整复制所有项目和类型，最多 8 MiB。投递带标记的 ⌘V，300ms 后按 changeCount 恢复。无法备份或粘贴前有新复制时使用 Unicode |
| 旧 Unicode 列表、临时降级、网页或缺少选区读写能力 | 模拟退格后等待字符数 × 每字符延迟（默认 5ms，最多 10 秒），原生选区可观测时核对退格结果 |
| 其余可验证控件 | 只通过 AXStringForRange 读取缩写范围，核对后设置 AXSelectedTextRange 再写入 AXSelectedText |

AX 写入后校验预期 UTF-16 光标及原本可读的字符数，必要时延迟 60ms 复核。明确不支持写入且选区仍在时可用 Unicode 覆盖；无法确认时不补写，原选区仍在则尝试恢复光标。`CompatibilityStore` 按 bundle ID、构建版本、角色、子角色及网页环境在内存中避开 AX 30 分钟，最多 128 项，不改写旧列表。

Unicode 注入实现为一次 `CGEvent.keyboardSetUnicodeString` keyDown + keyUp，经 `postToPid` 发送到原进程；退格和光标移动也定向投递。这样可避免键盘事件被全局投递到另一应用；系统不提供同一进程内把键盘事件与 AX 焦点原子绑定的接口。

## 模块边界

| 模块 | 职责 |
| --- | --- |
| `Core/` | 数据模型、事件监听与注入、Trie 匹配、变量处理 |
| `CLI/` | GUI 启动前的片段/配置导入导出 |
| `Persistence/` | SQLite、UserDefaults、导入前备份、设置模型与本地化入口 |
| `Settings/` | 设置窗口、应用排除与退格等待时间 |
| `UI/` | 菜单栏、片段管理/编辑、主题、语法高亮、调试面板、更新与关于窗口 |
| `Utils/` | 资源包定位、版本显示、登录项、更新检查与安装脚本生成 |
| `Resources/` | 本地化字符串、图标、随应用分发的备份/恢复脚本 |
| `Generated/` | 由 `release.sh` 注入的版本常量 |
| `TextFlashReleaseSmoke` | 发布验收辅助进程，检查 DMG 安装后的应用启动状态 |

根目录 `Sources/TextFlash/TextFlashApp.swift` 是应用入口与窗口管理；`Generated/Version.generated.swift` 不是手工事实来源。

## 持久化

### 片段（SQLite）

- 路径：`~/Library/Application Support/TextFlash/textflash.db`。
- `PRAGMA journal_mode=WAL`、`synchronous=FULL`、`foreign_keys=ON`。
- 应用数据目录为 `0700`；打开数据库前收紧主库和现有 WAL/SHM/journal 到 `0600`。自动备份目录为 `0700`，新快照以 `0600` 暂存后发布，访问备份目录时收紧旧快照权限。数据库和备份不加密。
- 表：`groups(id, name, sort_order)`、`snippets(id, group_id, abbreviation, expanded_text, description, sort_order, created_at, updated_at)`，`group_id` 外键级联删除。
- 唯一索引 `idx_snippets_abbr_unique` 保证缩写全局唯一；`PRAGMA user_version=2` 迁移会把历史重复缩写重命名为 `__textflash_migration_duplicate_<rowid>_<缩写>[_n]`。
- 初始化或迁移失败会记录 `initializationError` 并阻止后续写入；读取返回空结果时由调用方检查 `lastReadError` 并报错，不会伪装成“没有片段”。
- 导入：`SnippetBackupValidator` 兼容 `{"groups":[...]}`、分组数组、单个分组三种 JSON；校验空分组名、空缩写、空展开文本、重复缩写；文件上限 2 MB。
- 覆盖前自动备份到 `~/Library/Application Support/TextFlash/Backups/textflash-snippets-<时间>.json`（与导入格式兼容），只保留最近 20 份。

### 设置（UserDefaults）

| Key | 含义 |
| --- | --- |
| `TextFlashPreferencesTheme` | 设置、片段管理及编辑窗口共用的外观：启动和切换时应用到 `NSApp.appearance`，`automatic`（默认）清除覆盖并实时跟随系统，`light` / `dark` 固定外观 |
| `TextFlashAppLanguage` | `system` / `zhHans` / `en` |
| `TextFlashDeletionSettleDelayPerCharacter` | 退格后每字符等待毫秒数，默认 5 |
| `TextFlashTriggerMatchingMode` | `anywhere` / `boundary` |
| `TextFlashPlayExpansionSound` | 展开成功后是否播放内置提示音，默认开启 |
| `TextFlashExcludedBundleIDs` | 排除应用 bundle id 列表 |
| `TextFlashUnicodeBundleIDs` | 保留旧 Unicode 列表（含历史学习结果） |
| `TextFlashPasteBundleIDs` | 用户指定粘贴的应用，默认空，不通过 CLI 配置导入导出 |
| `TextFlashLastUpdateCheck` | 上次检查更新时间（24 小时间隔） |
| `TextFlashAvailableUpdateTag` | 最近发现的新版本；当前正式版更旧时显示菜单栏标记 |
| `TextFlashLastReleaseNotes` | 最近一次 Release 说明缓存 |

Bundle id 列表在写入前排序；应用排除列表变更时，界面根据通知刷新计数与列表。

### 命令行导入导出

`CLIController` 复用同一套数据库与设置：

- `export snippets` / `import snippets`：与 GUI 共用 `SnippetBackup.encode`，输出 `prettyPrinted + sortedKeys`；导入前同样创建备份。
- `export config` / `import config`：字段全部可选（`language`、`deletionSettleDelayPerCharacter`、`triggerMatchingMode`、`launchAtLogin`、`unicodeInputBundleIDs`、`excludedBundleIDs`）；全部字段缺失视为无效文件；无效枚举值跳过并在 stderr 输出警告。

辅助功能授权由 macOS TCC 按代码身份管理，不属于可迁移数据。

## 窗口与界面

| 窗口 | 默认尺寸 | 说明 |
| --- | --- | --- |
| 片段管理 | 1040×640（最小 960×560） | 固定分组侧栏 + 片段列表 + 正文预览；窗口顶部保留搜索和导入导出操作 |
| 设置 | 默认 820×560，最小 720×420 | 可搜索、折叠的侧栏与固定分类标题；通用、权限与排除、版本与更新，分组内容独立滚动 |
| 关于 | 320×300 | 版本、构建号、说明 |
| 更新 | 420 宽自适应 | 检查/下载/安装/错误状态 |
| 调试面板（仅 DEBUG） | 560×520 | tap 状态、最近 80 条内存诊断（关窗保留，清空或退出后移除）、已加载缩写 |

菜单栏左键打开片段管理，右键弹出菜单（打开片段管理、检查更新、设置 ⌘,、关于、DEBUG 下调试面板、退出 ⌘Q）。开发版（版本号含 `-dev` 或 bundle id 以 `.dev` 结尾）会禁用检查更新并使用 `MenuBarIconDev`。

设置窗口与片段窗口都使用 `isReleasedWhenClosed = false` + `willCloseNotification` 清理引用，避免悬垂窗口指针。

## 视觉与本地化

- 颜色字面量统一收敛到 `UI/SoftTheme.swift`；`mise run lint:design` 会拒绝其他文件里的 `Color(red:` / `Color(.sRGB`。
- 中英文案在 `Resources/zh-Hans.lproj` 与 `Resources/en.lproj`，通过 `L10n.t` / `L10n.f` 读取；语言切换不需要重启应用窗口。
- 展开提示音为自制 WAV（`Resources/Sounds/ExpansionSuccess.wav`），经 `AppResourceBundle` 加载；SwiftPM `.process` 会把它平铺到资源包的 `Contents/Resources` 根目录。
- `AppResourceBundle` 自行定位 `TextFlash_TextFlash.bundle`，打包后的 `.app` 中禁止触发 `Bundle.module`（其回退路径指向开发者 `~/Documents`，会触发 TCC 弹窗）。

## 版本与更新

- `release.sh` 注入 `Version.generated.swift`（`current`/`build`）；开发构建保留 `0.0.0-dev`/`0`。
- `AppVersion.displayCurrent` 优先取 Info.plist 的 `CFBundleShortVersionString`，占位版本回退 `0.1.0`；`displayBuild` 在生成值为 `0` 时回退 bundle 版本。
- 更新检查：GitHub `releases/latest`，正式版启动时后台检查，距上次成功检查不足 24 小时则跳过。发现新版本只刷新菜单栏标记，不激活应用；手动检查打开窗口且不受间隔限制，开发版跳过。仅接受 HTTPS、下载上限 300 MB、校验 HTTP 状态与字节数；只取第一个 `.dmg` 资产。
- 更新弹窗的说明正文固定为 140 pt，超出时在标题下方滚动。下载和安装准备期间复用同一滚动区。说明与按钮之间预留 32 pt，下载进度条居中叠放，百分比与操作按钮同行。
- 安装：下载和安装脚本使用本次更新专属的私有临时目录，由 `nohup` 拉起；当前进程退出后才挂载 DMG，超时停止 → 校验 bundle id、版本、`codesign --verify --deep --strict`、拒绝 ad-hoc、要求双方 designated requirement 可读且一致，并用当前 App 的 requirement 验证候选包 → 再次检查旧进程 → 备份旧 App → 复制 → 复核版本 → 失败恢复 → 重新打开。
- 诊断：安装日志 `~/Library/Application Support/TextFlash/update.log`，错误写入 `update_error.txt`，下次启动读取并截断到 2 KB 后展示，然后删除错误报告。仅在安装失败窗口且日志可读取时提供 Finder 定位入口。

## 必须保持的不变量

- 开发和正式构建都使用稳定代码签名（默认 `Nekutai`），禁止 ad-hoc 回退；TCC 授权依赖稳定代码身份。
- Event tap source 与相关 Timer 使用 common run-loop mode，避免菜单跟踪、拖拽期间漏事件。
- 注入事件使用 private event source 并带 `SNIP` 标记，避免自触发。
- 默认只在能确认焦点是普通 `AXTextField` / `AXTextArea`、AX 安全检查未报错且系统 Secure Event Input 未开启时展开。系统 AX 查询未返回焦点时，只对仍在前台的同一进程直接查询，返回元素后仍须验证 PID、角色和安全状态，双路无值与标准窗口按上文兼容策略处理；跨进程浮窗须由系统焦点元素与目标进程直接查询指向同一元素，或在系统焦点仍指向前台或无值时，由按键接收进程直接返回明确标记为聚焦的普通文本框。不得向背后应用回退，第三方进程冲突时停止。主窗口和浮窗报告 AXMenuItem 时，只在对应窗口查找一次并重新验证目标；遇到网页区域优先按文本框类型查询，跳过结果菜单；组合框和搜索控件还需明确聚焦且选区可写。每次复核保持前台 PID、目标 PID 和元素身份一致。Unicode 兼容列表不绕过这条规则；TextFlash 自身窗口完全放行。
- 权限不足时给用户可见引导，不在启动时反复弹系统授权框。
- 更新安装前校验 bundle id、版本与 designated requirement；替换失败必须恢复旧 App。
- 新增按应用写死的兼容逻辑时同步更新定制化清单，并优先提供可配置入口。
- 运行日志与诊断输出不得包含正文、剪贴板内容或凭据；仅记录 bundle id、版本与状态。

## 验证

- 统一入口：`mise run check`（脚本语法、设计 token、恢复/发布门禁脚本测试、`swift test`、release 编译）。
- 改动职责、数据流或上述不变量时同步更新本页。
- 涉及真实文本注入、TCC 权限或更新安装时补做人工验收（见 [`RELEASE.md`](../RELEASE.md)）。
