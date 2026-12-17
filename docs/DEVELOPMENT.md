# 开发说明

本页覆盖本地环境、常用任务、签名要求、资源与本地化约定。发布流程见 [`RELEASE.md`](RELEASE.md)，全部 mise 任务见 [`MISE.md`](MISE.md)。

## 环境

| 项 | 要求 |
| --- | --- |
| macOS | 14.0+（`Package.swift` 与 Info.plist 的 `LSMinimumSystemVersion`） |
| Swift | 6.0 工具链，`swift-tools-version: 6.0`；语言模式 v6 |
| mise | 所有构建/测试/发布入口 |
| 签名证书 | 钥匙串中存在稳定代码签名身份，默认 `Nekutai` |

首次使用：

```bash
brew install mise
mise trust
mise tasks
```

无第三方运行时依赖；`Package.swift` 的 `dependencies` 必须保持为空。

## 常用任务

```bash
mise run build          # swift build -Xswiftc -DDISABLE_PREVIEWS
mise run test           # swift test -Xswiftc -DDISABLE_PREVIEWS
mise run build:release  # swift build -c release -Osize -DDISABLE_PREVIEWS
mise run check          # 统一验证入口
mise run deploy         # 编译 → 打包 → 签名 → 启动开发版
```

`mise run check` 依次执行：

1. `lint:scripts`：对全部 shell 脚本做 `bash -n`。
2. `lint:design`：拒绝 `SoftTheme.swift` 之外的 `Color(red:` / `Color(.sRGB` 颜色字面量。
3. `test:restore`：`Tests/Scripts/restore_behavior_test.sh`，在临时数据目录里验证恢复脚本的失败路径（无效数据库、运行中未退出、保护快照）。
4. `test:release-gate`：`Tests/Scripts/release_gate_test.sh`，用桩命令验证默认及自定义签名身份、拒绝 ad-hoc、签名失败不回退，以及 `mise run check` 失败时不会推送 tag 或创建 Release。
5. `test`：Swift Testing 单测。
6. `build:release`：release 编译必须通过。

CI（`.github/workflows/ci.yml`）在 `macos-15` 上对 `main` 与 PR 执行同一入口；`release-build-verification.yml` 可手动触发，仅做源码与 release 构建验证，不持有签名私钥。

## 签名要求

开发和正式构建都必须使用稳定代码签名，禁止回退 ad-hoc：

- `deploy.sh` 与 `release.sh` 默认身份 `Nekutai`，可用 `CODESIGN_IDENTITY` 覆盖；身份为 `-` 或证书不存在时脚本直接退出。
- 稳定身份是辅助功能（TCC）授权可长期保留的前提：`deploy.sh` 原地覆盖二进制、只更新 Info.plist 字段，保留 bundle 目录与 inode，避免每次部署都要重新授权。
- 辅助功能授权无法随数据迁移或备份恢复，只能在系统设置中重新勾选。

## 部署开发版

```bash
mise run deploy   # 等价于 ./deploy.sh
```

`deploy.sh` 的行为：

1. 校验签名身份不是 `-`。
2. `swift build`（debug）并用 `tail -3` 保留输出。
3. `pkill -f "TextFlash Dev.app"`，最多等 2 秒；只影响开发版。
4. 首次运行时创建 `~/Applications/TextFlash Dev.app` 结构。
5. 覆盖 `Contents/MacOS/TextFlash`，复制 `AppIcon.icns`、SwiftPM 资源包 `TextFlash_TextFlash.bundle`、`Tools/*.sh`（并赋可执行位）。
6. 版本号写入 `Info.plist`：`<最近 tag>-dev+<short hash>`，`CFBundleVersion` 为 `git rev-list --count HEAD`，bundle id 固定 `com.nekutai.textflash.dev`。
7. 删除旧 `_CodeSignature` 后 `codesign --force --deep --sign <身份>`；失败即退出，不回退 ad-hoc。
8. 后台启动开发版。点击菜单栏图标打开片段管理，右键选择「调试面板」可查看键盘监听状态、展开诊断和已加载的缩写。在目标应用输入测试缩写后打开面板，可查看最近 80 条诊断（最新在上），「复制诊断」按时间正序复制，关窗不停止记录，点击清空或退出开发版才丢弃记录。该诊断只在开发版显示固定原因码、白名单 AX 角色和数字状态，不写入日志或保存输入内容。`panelOpened` 和 `panelClosed` 标记面板开关。`receiverPanel` 表示按键发往浮窗，但系统焦点仍在前台或无值，须直接复核接收进程。`eventTargetUnknown` 表示按键接收进程未知，`panelTargetMismatch` 表示系统焦点指向接收进程与前台以外的进程，`deliveryCancelled` 表示注入期间收到用户按键，这三种情况停止写入。`noAXApplication` 表示系统未返回焦点应用，`noAXElement` 表示已找到应用但未返回焦点元素；两者的 `directAX` 是直接查询前台进程的状态。双路无值时应显示 `allowedNoAXFocus`，仅返回标准窗口时应显示 `allowedAXWindow · AXWindow`。`#` 后的计数只统计启动或清空后监听器收到的非安全、非自身注入按键。`selfApp` 表示焦点属于 TextFlash，`shortcut` 表示修饰键快捷键，`allowedPanel` 表示跨进程浮窗焦点已确认，`panelUnconfirmed` 表示浮窗焦点无法复核。`panelAXRequested` 表示接收进程接受了启用辅助功能树的请求，`panelAXEnabled` 表示已开启，`panelAXUnavailable` 或 `panelAXFailed` 表示接口不可用或请求失败。查找未命中时 `nodes/fields/web` 分别统计访问的节点、文本控件和 Web 区域，不读取内容。双路无值时，`panelWindowMissing` 表示没有可确认的窗口，`panelSearchLimit` 表示达到节点上限，`panelSearchTimeout` 表示达到时间上限，`panelBranchSkipped` 表示子项范围错误且无法继续枚举该分支，仍会检查其他候选，`panelSearchFailed` 表示查询失败，`panelFieldMissing` 表示未找到聚焦文本框，`panelFocusProxy` 表示原角色不支持写入，改在同一窗口查找明确聚焦的文本框，`panelFieldFound` 表示已找到候选控件，仍需通过安全检查。`menuCaretConfirmed` 表示菜单项代理焦点时，已核对唯一候选的末尾光标和非空前缀长度；`menuWindowMismatch`、`menuNotEditable`、`menuSelectionUnavailable`、`menuCaretMismatch` 分别表示窗口不符、选区不可写、缺少选区或长度、光标与前缀不符。`noMatch` 表示尚未匹配缩写，`noSingleCharacter` 表示按键未提供单个 UTF-16 码元，`unicodePosted` 表示已投递事件，`axSnapshotChanged` 表示写入后快照有变化。只有预期光标和可观测字符数吻合才记录 AX 变化。prefixMismatch、deletionUnconfirmed、axUnconfirmed 分别表示前缀不符、退格未确认、替换未确认。pastePosted、pasteUnavailable、pasteRestoreFailed 分别表示已发送粘贴、粘贴不可用、恢复失败。投递状态不能保证正文正确。手动确认缩写只展开一次，切换应用或开启安全输入后不展开。

## 资源与本地化

- `Sources/TextFlash/Resources/Assets/`：`AppIcon.icns`、`MenuBarIcon.svg`、`MenuBarIconDev.svg`。
- `Sources/TextFlash/Resources/zh-Hans.lproj`、`en.lproj`：全部用户可见文案；新增 key 必须同时补齐两种语言。
- `Sources/TextFlash/Resources/Tools/`：`textflash-backup.sh`、`textflash-restore.sh`，随应用分发，`release.sh` 会校验可执行位。
- `Resources/`（仓库根）：DMG 背景图；`scripts/layout_dmg.m` 在后台生成 Finder 视图布局，不打开卷窗口。

本地化读取走 `L10n.t` / `L10n.f`，直接读 `UserDefaults` 中的语言键，因此后台线程也可安全调用。资源包必须通过 `AppResourceBundle.main` 定位：打包后的 `.app` 里不得触发 `Bundle.module`，否则 SwiftPM 会去探测 `~/Documents/.../.build` 路径并弹出“文件与文件夹”授权窗口。

预览代码统一包在 `#if !DISABLE_PREVIEWS` 中，CI 与部署构建都传 `-DDISABLE_PREVIEWS`。

## 测试

- 框架：Swift Testing（`import Testing`），测试目标 `Tests/TextFlashTests`。
- 现有覆盖：Trie 匹配（前缀等待、最长后缀、共享前缀删除、Unicode 字素）、变量处理（日期/剪贴板/转义/诊断）、片段 JSON 校验与规范化、CLI 参数解析、数据库失败与迁移、AX 写入快照判定（识别静默失败）、更新安装脚本契约、更新诊断读取上限、资源包候选路径、版本号显示回退、签名配置（脚本不得出现 ad-hoc 回退）。
- 脚本测试：`Tests/Scripts/` 下的恢复行为与发布门禁用例，全部在临时目录运行，不触碰真实应用数据。
- 不为 UI 外观写单测或快照；涉及页面流程时可按需运行 `mise run e2e`。

新增测试按风险取舍：纯逻辑、稳定契约、安全边界与缺陷回归优先；静态配置与简单透传用构建或验收覆盖。

## 用户端回归验收

```bash
mise run e2e
mise run e2e -- --list
mise run e2e -- --desktop
mise run e2e -- --desktop fixture-web fixture-panel
mise run e2e -- --external --list
mise run e2e -- --artifacts --list
```

默认 `mise run e2e` 只跑后台用例，不开窗口、不改变前台应用、不重启 Dev。请在桌面空闲时用 `mise run e2e -- --desktop` 运行含桌面场景的整套用例。桌面套件使用仓库自带的 AppKit 与 WebView 测试应用，无需安装第三方应用或准备产品账号。合成输入通过正在运行的 TextFlash 监听处理，再检查输入框的实际内容。桌面测试包括普通输入框、密码框、搜索框、多行备注和本地网页。标准窗口、缺失焦点和菜单项代理焦点在 AppKit 或 WebView 中不能稳定重现时，直接向生产焦点判定规则传入合成状态，报告将此类案例标为「规则验证」。跨进程浮窗另外启动一个后台观察窗口，断言展开落在前方浮窗且后台内容保持原样。

脚本不等待交互，后台报告写入 `.local/e2e-report.md`，显式桌面套件写入 `.local/e2e-desktop-report.md`。可用 `TEXTFLASH_E2E_REPORT` 指定报告路径。退出码 0 表示所选案例全部通过，1 表示有失败，2 表示有阻塞。终端只显示结果摘要和报告路径，有失败或阻塞时同时列出对应案例与原因。完整报告只包含案例结果和原因，不保存测试输入或进程日志。

### 隔离桌面

`mise run e2e:isolated` 在另一台 Mac 或预先配置的 macOS 虚拟机运行 `--desktop` 的全部 18 项。测试机需有已登录的专用图形用户、Xcode 工具链、mise、按项目签名链路部署并授权的 TextFlash Dev，以及该用户可用的非交互 SSH 登录。需预先信任测试机的 SSH 主机密钥。可在虚拟化工具支持时无窗口运行虚拟机，桌面焦点仍在虚拟机内部。

配置 `TEXTFLASH_E2E_SSH_HOST` 为测试机的 SSH 主机别名或 `用户@主机`，配置 `TEXTFLASH_E2E_REMOTE_ROOT` 为测试机上的工作区绝对路径（无空格）。先用现有工作区同步方式使两边源码一致，包括需要测试的未提交改动。入口校验工作区文件内容和机器身份，通过测试机的图形会话启动任务。报告保存到本机 `.local/e2e-isolated-report.md`，并保留测试退出码。缺少测试机、会话、签名或权限时会停止或记录阻塞，整个入口不会在发起端启动桌面测试。

CLI 导入、导出及备份仅操作临时目录中的合成片段。调试构建通过 `TEXTFLASH_E2E_STORAGE` 将数据库与快照重定向到同一临时路径。桌面测试默认从 `~/Applications/TextFlash Dev.app` 复制临时副本，可通过 `TEXTFLASH_E2E_DEV_APP` 指定已签名的 Dev 应用。副本使用当前工作区构建，并在签名后验证它仍满足原 Dev 的 designated requirement。它使用隔离数据库和偏好域。驱动与监听器使用同一 Dev 签名身份，因此原生测试窗口自身无需辅助功能权限。

授权检查通过后，脚本会暂停原 Dev 进程以避免重复监听，结束时重启它。若正式版还在运行、系统拒绝授予 Dev 辅助功能或发送事件权限、窗口无法获得焦点，报告会记录阻塞。

制品测试从 `mise run e2e -- --artifacts` 单独运行。签名候选包通过 `TEXTFLASH_E2E_DMG` 和 `TEXTFLASH_E2E_VERSION` 提供。升级案例还需要 `TEXTFLASH_E2E_PREVIOUS_APP` 指向旧版签名 App。升级将旧 App 和 DMG 复制到临时目录，调用实际安装脚本，再核对新版本、签名和重启进程。

特定应用版本的兼容性复验可用 `mise run e2e -- --external`，在独立桌面测试账户中运行。将 `TEXTFLASH_E2E_TEST_ACCOUNT` 设为该账户的短用户名，并用 `TEXTFLASH_E2E_SCENARIOS` 指向场景目录。文件名为案例 ID 加 `.json`，例如 `onepassword-main.json`。配置指向已运行应用里的空白合成场景。驱动要求窗口标题和字段辅助功能标识符均精确匹配，且可确认该字段聚焦、可写、无原有内容。可选快捷键用于打开搜索界面。驱动只写固定合成缩写，核对结果后清除测试内容，不会保存条目或发送草稿。

```json
{
  "bundleID": "com.1password.1password",
  "windowTitle": "独立测试账户中的窗口标题",
  "fieldIdentifier": "测试机上搜索框的 AXIdentifier"
}
```

若目标场景需要快捷键，则增添 `"shortcut": {"keyCode": 49, "modifiers": ["command", "shift"]}`，并按测试机实际快捷键调整。缺少定位配置、窗口不匹配、系统没有授权或缺少签名制品时，脚本自动记录阻塞并继续。设置案例验证搜索无结果，片段管理案例验证合成片段可搜索。`mise run check` 验证清单和编译测试驱动。

## 常见陷阱

- 事件 tap 回调运行在键盘事件线程，禁止放入磁盘、网络或长字符串处理；需要延时的工作放到 `DispatchQueue.main.asyncAfter`。
- 注入事件必须带 `eventSourceUserData = "SNIP"` 并使用 `.privateState`，否则会被自身 tap 再次处理。
- 缩写只在 `keyDown` 匹配，鼠标按下仅清空状态；新增事件类型时同步 `eventMask`。
- 修改 AX 写入路径后要人工验收“AX 假成功”场景（Electron/WebView/终端），确认不会重复写入。另用合成片段确认同应用切换控件、快速输入、含 emoji 的光标位置和按应用启用粘贴。粘贴期间另行复制时新内容应保留。
- 片段/配置 JSON 的导出必须继续使用 `SnippetBackup.encode` 的 `prettyPrinted + sortedKeys`，保证 GUI 与 CLI 格式一致。
- 数据库初始化失败时界面必须报错，不允许以“空列表”伪装成功。

## 人工验收清单（涉及注入/权限时）

1. 在普通原生应用（如备忘录）展开含 `{cursor}`、`{datetime:}`、`{clipboard}` 的片段。
2. 在能识别为普通文本框的 Electron 或终端应用展开，确认 Unicode 写入只出现一次；双路无值或标准窗口时确认只定向写入一次，权限错误或查询超时时不展开。
3. 使用不含真实凭据的测试片段，确认密码框和系统 Secure Event Input 开启时不展开。确认展开期间切换焦点后，新焦点不收到旧任务的退格、正文或光标移动。
4. 撤销/重做、粘贴快捷键（⌘V/⌘Z）在 TextFlash 窗口内正常。
5. 关闭所有窗口后 Dock 图标消失，点击菜单栏图标可再次打开。
