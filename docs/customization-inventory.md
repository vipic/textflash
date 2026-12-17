# 定制化逻辑清单

记录当前代码里按应用、场景或个人路径写死的逻辑，作为现状与已知限制的备忘。新增此类逻辑时同步更新本表，并优先提供可配置入口。

## 按应用定制

| 位置 | 当前做法 | 已知限制 |
| --- | --- | --- |
| `Core/EventController.swift` | 列表 `TextFlashUnicodeBundleIDs` 中的应用默认走 Unicode，显式启用粘贴优先 | 可通过 CLI 配置字段 `unicodeInputBundleIDs` 指定应用 |
| `Core/CompatibilityStore.swift` | 按应用构建版本、角色、子角色及网页环境暂时避开 AX | 仅内存保留 30 分钟，最多 128 项；同类控件共享结果 |
| `Core/EventController.swift` | `lastNonTextFlashApplication` 记录最近一个非 TextFlash 前台应用；TextFlash 自身窗口内完全放行事件 | 这是菜单栏应用的通用处理，但它确实是按 bundle id 前缀 `com.nekutai.textflash` 写死的特例 |
| `UI/MenuBarManager.swift`、`Utils/UpdateChecker.swift` | 开发版判定：版本号包含 `-dev` 或 bundle id 以 `.dev` 结尾 | 改名或改版本格式时需要同步 |
| `UI/MenuBarManager.swift` | 状态栏图标资源名 `MenuBarIcon` / `MenuBarIconDev`，缺失时退化为绘制字母 “T” | 新增图标需同时更新这两个名字或保持回退可用 |
| `Utils/AppResourceBundle.swift` | 资源包名写死 `TextFlash_TextFlash.bundle`，按 `Contents/Resources`、`.app` 根目录顺序查找 | SwiftPM 产物改名会破坏打包后的资源定位 |
| `Utils/UpdateChecker.swift` | 更新源写死 GitHub 仓库 `vipic/textflash`，只取第一个 `.dmg` 资产 | 换仓库或改用其他分发方式需改代码 |
| `Utils/UpdateInstallScriptBuilder.swift` | 安装脚本写死 bundle id `com.nekutai.textflash`，并要求当前与候选 App 的 designated requirement 一致 | 证书轮换造成 requirement 变化时不能自动更新，需从正式发布页手动下载核验 |
| `Utils/AppVersionInfo.swift` | 生成值 `0.0.0-dev` 视为占位，显示回退到 bundle 版本，再回退 `0.1.0` | 占位字符串变更会影响 `MenuBarManager`、`UpdateChecker` 的开发版判定 |
| `release.sh`、`scripts/verify_release.sh` | 产物契约写死：bundle id、`LSMinimumSystemVersion=14.0`、`LSUIElement=true`、`AppIcon.icns`、`Tools/textflash-backup.sh`、`Tools/textflash-restore.sh`、`ExpansionSuccess.wav` | 调整资源或最低系统版本要同步脚本与验收 |

## 按场景定制

| 位置 | 当前做法 | 已知限制 |
| --- | --- | --- |
| `Core/EventController.swift`、`Core/InsertionStrategy.swift` | 把中文标点 `，。？、` 归一为 `, . ? \`，用于按键匹配及等长前缀复核 | 属于输入法场景定制，规则固定不可配置 |
| `Core/TextInjector.swift` | 退格后等待 `min(10 秒, 退格数 × 每字符延迟)`，默认每字符 5ms，允许设为 0 | 仅模拟退格生效；可通过 CLI 配置字段 `deletionSettleDelayPerCharacter` 调整 |
| `Core/EventController.swift` | 按 [Electron 辅助功能接口](https://www.electronjs.org/docs/latest/tutorial/accessibility) 请求浮窗接收进程提供控件树 | 只检查支持 `AXManualAccessibility` 的进程，连续输入时同一接收进程五秒内只检查一次。应用可能异步提供控件，仍需复核焦点和安全状态 |
| `Core/FocusResolver.swift` | 非激活浮窗按系统焦点与实际进程复核，仅向确认的普通文本框或聚焦且选区可写的搜索控件展开。主窗口和浮窗中的菜单项只允许在同一窗口复核一次，跳过菜单分支，网页优先查询最多 4 个文本控件。菜单项代理焦点时只允许同窗唯一的可编辑候选，退格前复核非空前缀长度和末尾光标，退格后复核同一控件身份 | 双路无值时只在接收进程的焦点窗口或唯一窗口内查找聚焦文本框（最多 20 个节点，15 毫秒预算，子项范围错误时按实际数量重试），窗口本身不授权写入 |
| `Core/TextInjector.swift` | 非网页控件核对缩写后优先直接替换，WebView（最多向上 10 层）默认 Unicode | 60ms 后仍不能确认时不补写；控件信息不足时无法核对前缀 |
| `Core/PasteboardBackup.swift` | 已指定应用的可确认文本控件允许 ⌘V，备份上限 8 MiB，300ms 后核对剪贴板代次再恢复 | 默认关闭。慢速应用可能错过粘贴，历史工具可能保存正文 |
| `Core/InjectionGuard.swift` | 通过 `AXIsSecureTextField` 与 `subrole == AXSecureTextField` 双重检测后禁止展开 | 无法识别的自绘密码框可能漏判 |
| `Core/TextInjector.swift`、`Core/InsertionStrategy.swift` | Rex + 鼠须管简体的组字提交，配对发送左 Shift | 依赖 `Shift_L: commit_code`；只处理已核实的标点和小写字母前缀，提交后必须重新验证原位置 |
| `Core/TextInjector.swift` | 清除输入法组合（`discardMarkedText`）后固定等待 5ms 再尝试替换；键盘写入后固定等待 20ms 再移动光标 | 固定延时，极端慢速输入法可能仍错位 |
| `Core/EventController.swift` | 无触发字符的即时匹配只删除 `缩写长度 - 1`，由拦截的按键补全语义 | 与触发字符路径的删除数量不同，改动时需同时验证两条路径 |
| `Core/EventController.swift` | `isInjecting` 期间用户按键放行并取消剩余步骤，避免注入被自身吞掉 | 已删除的前缀不会自动恢复 |
| `Core/EventController.swift` | Cmd/Ctrl 组合键直接清空缓冲，不参与匹配 | 不做应用级快捷键例外 |
| `Persistence/SnippetManager.swift` | 首次打开空库自动创建本地化默认分组 | 已创建的分组视为用户数据，切换语言不改名 |
| `Persistence/SnippetBackupArchiver.swift` | 备份文件名前缀 `textflash-snippets-`，最多保留 20 份 | 数量上限与命名写死 |
| `CLI/CLIController.swift` | 导入文件上限 2 MB；配置字段全部缺失视为无效文件 | 上限不可配置 |
| `AppDelegate` | 有窗口时切 `.regular`，无窗口时切回 `.accessory` 并隐藏 Dock 图标 | 依赖手动维护的窗口列表，新增窗口需同步登记 |
| `AppDelegate` | 自己安装 ⌘C/⌘V/⌘X/⌘A/⌘Z/⇧⌘Z 本地快捷键转发（应用菜单由 AppKit 管理） | 只覆盖这几组快捷键，其他编辑动作依赖默认行为 |

## 个人路径约束（防回归）

- 禁止依赖个人本机路径（如 `~/Documents/...`）做自动迁移或自动导入；JSON 数据一律走管理窗口或 CLI 手动导入/导出。
- 数据库目录固定 `~/Library/Application Support/TextFlash`；恢复脚本支持 `TEXTFLASH_DATA_DIR` 覆盖，仅用于隔离测试。
- 备份脚本默认输出 `~/Backups/TextFlash/<时间戳>.<随机后缀>/`，可通过第一个参数覆盖；内容为 `textflash.db`、`preferences.plist`、`manifest.txt`。
- 开发版固定部署到 `~/Applications/TextFlash Dev.app`，与正式版并存。
- 发布与更新诊断只写应用专属数据目录（`~/Library/Application Support/TextFlash`）或系统临时目录下的短生命周期文件，不使用固定的世界可写路径。
