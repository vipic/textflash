<p align="center">
  <img src="docs/screenshots/icon.png" width="96" alt="TextFlash icon">
</p>

<h1 align="center">TextFlash</h1>

<p align="center">
  <strong>macOS 菜单栏文本展开工具</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.0%2B-blue" alt="macOS 13.0+">
  <img src="https://img.shields.io/badge/Swift-6.0-orange" alt="Swift 6.0">
  <a href="https://github.com/vipic/textflash/releases"><img src="https://img.shields.io/github/v/release/vipic/textflash" alt="GitHub Release"></a>
</p>

<p align="center">
  <a href="#功能特点">功能</a> ·
  <a href="#安装">安装</a> ·
  <a href="#开发">开发</a> ·
  <a href="#文档">文档</a> ·
  <a href="#关联项目">关联项目</a>
</p>

TextFlash 是一款 macOS 菜单栏文本展开工具，基于 SwiftUI 和 SQLite 构建。

## 功能特点

- **缩写展开**：输入缩写后自动替换为常用文本，支持剪贴板、日期等变量。触发位置可选「任意位置」或「仅词边界」：例如 `addr` 在 `myaddr` 中仅前者会展开，在 `寄到：addr` 中两者都会展开。
- **片段管理**：按分组维护片段，可通过 JSON 导入、导出和迁移。
- **应用适配**：可排除指定应用；能通过辅助功能确认是普通文本框、但不稳定支持辅助功能写入的应用可改用 Unicode 输入。密码框、系统安全键盘输入开启时，以及无法确认焦点的控件，不会触发展开。
- **完成提示音**：展开成功后播放内置提示音，可在设置中关闭。
- **本地存储**：片段保存在本机 SQLite 数据库，不依赖云端服务。
- **备份恢复**：提供应用内自动备份，以及可供外部自动化调用的命令行工具。

## 安装

从 [GitHub Releases](https://github.com/vipic/textflash/releases) 下载最新 DMG，打开后将 `TextFlash.app` 拖入 `/Applications`。

当前发布产物没有开发者账号签名和公证，首次打开时可能需要在系统设置中允许运行。文本展开需要 macOS 辅助功能权限；如果无法触发展开，请在设置中检查权限状态。

首次手动启动会打开片段管理。后续启动默认驻留菜单栏。打开片段管理后，TextFlash 出现在 Dock 和 ⌘Tab；即使切到其他应用或最小化主窗口也能切回来。关闭片段管理后恢复菜单栏模式，后台文本展开照常工作。仅打开设置、关于或更新窗口不会加入 ⌘Tab。

设置窗口的侧栏可搜索、收起或展开，滚动正文时当前页标题保持固定。「通用 → 应用 → 外观」可选择自动（跟随 macOS）、浅色或深色，设置、片段管理和正文编辑面板共享该选择。片段管理器始终显示分组、列表和正文预览三栏；鼠标悬停在整条搜索栏时显示 I 形指针，悬停本身不会开始输入；按 ⌘F 可直接搜索片段。点击窗口内搜索框以外的位置会退出输入，保留搜索词和筛选结果。片段编辑器的分组选择器与设置页使用相同的下拉控件，菜单宽度随最长的分组名称调整。变量按钮按可用宽度自动换行；点击后会在展开文本末尾追加变量，光标停在变量之后，可直接继续输入。

菜单栏中，**左键**打开片段管理，**右键**打开菜单（检查更新、设置、关于等）。

## 开发

运行测试：

```bash
mise run test
```

本地构建：

```bash
mise run build
```

部署开发版到 `~/Applications/TextFlash Dev.app` 并在后台启动：

```bash
mise run deploy
```

也可以查看所有项目任务：

```bash
mise tasks
```

完整 mise 命令速查见 [docs/MISE.md](docs/MISE.md)。常用入口：

```bash
mise run check
mise run deploy
mise run release-auto
```

CI（GitHub Actions）与本地一致，执行 `mise run check`（脚本语法检查 + 设计 token 检查 + 恢复/发布门禁脚本测试 + `swift test` + release 构建）。源码按 `Core / Persistence / UI / Settings / Utils` 分层，模块边界、数据流与关键不变量见 [`docs/architecture/README.md`](docs/architecture/README.md)。

## 片段管理

片段以 SQLite 格式存储在 Application Support 目录下。管理窗口支持 JSON 导入导出。导入兼容 TextFlash 备份 JSON、原始分组数组或单个分组对象。导入前会校验备份数据，覆盖现有数据前自动生成备份。

自动导入备份路径：

```text
~/Library/Application Support/TextFlash/Backups
```

应用最多保留 20 份自动备份。

片段管理工具栏的文件夹按钮可在 Finder 中定位快照。要恢复片段，使用“导入片段”选择相应的 JSON；确认前会显示即将覆盖的数据规模。

- `⌘F` 搜索，按 `↓` 从搜索框进入结果，`↑` / `↓` 切换选中的片段；`⌘N` 新建，双击或 `⌘E` 编辑。列表和详情用「剪贴板」「↵ 回车」等标签表示变量，并保留正文换行和缩进；日期时间标签显示自定义格式（如「日期时间：HH:mm」），实际展开时按该格式输出当前时间。进入编辑时才显示 `{clipboard}`、`{enter}` 等模板语法。
- 右键或 `⌘⌫` 可删除单条片段，工具栏的「撤销删除」可恢复最近一次单条删除。按住 `⌘` 多选后可批量删除；批量删除和删除分组仍需确认。
- 片段描述为选填；详情标题优先显示描述，未填写时显示缩写触发词。
- 点击分组栏的「+」，输入名称后按回车创建分组，或按 Esc 取消。
- 拖动分组或同一分组内的片段调整顺序，也可以使用右键菜单上移、下移。
- 新建、编辑和 JSON 导入均要求缩写至少两个字符，不含空白、触发符 `) ] } >`、被输入引擎归一化的中文标点 `，。？、` 或需要多个 UTF-16 单元的字符。已有数据不自动改写；含旧式缩写的备份需要先修正再导入。
- 正式版在启动时后台检查更新，距上次成功检查不足 24 小时会跳过；发现新版本只在菜单栏图标旁显示圆点，不弹窗、不抢焦点。右键菜单栏图标可查看更新，也可手动检查，不受时间间隔限制。开发版不检查更新。

## 应用排除与兼容性

在「设置 → 权限与排除」中，可以排除不需要文本展开的应用，也可以在「应用兼容性」中管理直接使用 Unicode 写入的应用，包括移除自动加入的条目。「高级选项」可调节退格等待时间（0～200 毫秒/字符，默认 20），它对所有应用生效。设置侧栏支持按「声音」「权限」「Unicode」等关键词找到对应页面。

## 命令行备份与恢复

安装后的 app 内置了备份和恢复脚本，方便外部自动化调用：

```bash
"/Applications/TextFlash.app/Contents/Resources/Tools/textflash-backup.sh"
"/Applications/TextFlash.app/Contents/Resources/Tools/textflash-restore.sh" --launch "$HOME/Backups/TextFlash/20260620-120000.A1b2C3"
```

备份命令会输出本次创建的目录，恢复时传入该路径。备份内容包含片段数据库和当前版本对应的偏好设置。新建的备份目录仅当前用户可读写和访问（`0700`），备份文件为 `0600`；数据仍是明文，分享或迁移时请注意保管。登录项由 macOS 管理，恢复后需要在设置里重新确认。
恢复前会校验 SQLite 完整性与 TextFlash 表结构，并确认 TextFlash 已退出；任一步失败都会中止数据库替换。替换前会创建包含已提交 WAL 数据的唯一保护快照 `textflash.db.before-restore.<时间>`。偏好设置导入失败时会明确报告为部分恢复。

## 命令行片段与配置导入导出

直接调用 app 可执行文件即可导出/导入片段和配置（JSON 格式），无需启动 GUI：

```bash
# 导出全部片段（与 GUI 导出格式一致，默认输出到 stdout）
"/Applications/TextFlash.app/Contents/MacOS/TextFlash" export snippets --output ~/Desktop/snippets.json

# 导入片段（校验通过后替换全部片段，覆盖前自动备份到 Backups 目录）
"/Applications/TextFlash.app/Contents/MacOS/TextFlash" import snippets ~/Desktop/snippets.json

# 导出/导入用户配置
"/Applications/TextFlash.app/Contents/MacOS/TextFlash" export config -o ~/Desktop/config.json
"/Applications/TextFlash.app/Contents/MacOS/TextFlash" import config ~/Desktop/config.json

# 帮助
"/Applications/TextFlash.app/Contents/MacOS/TextFlash" --help
```

配置字段见[命令行配置说明](docs/architecture/README.md#命令行导入导出)。`unicodeInputBundleIDs` 和 `deletionSettleDelayPerCharacter` 对应图形界面中的应用兼容性设置。导入时，退格等待时间超出 0～200 毫秒/字符会拒绝整份配置。辅助功能授权由 macOS 按机器管理（TCC），无法迁移，不包含在配置中。开发版可替换为 `~/Applications/TextFlash Dev.app/Contents/MacOS/TextFlash`。

## 文档

- [开发说明](docs/DEVELOPMENT.md)：本地环境、构建、测试、签名与人工验收。
- [架构与模块](docs/architecture/README.md)：运行时数据流、模块边界、持久化与关键不变量。
- [发布流程](docs/RELEASE.md)：版本号、DMG 构建与验收、GitHub Releases、应用内更新与诊断。
- [mise 命令速查](docs/MISE.md)：全部项目任务入口。
- [定制化逻辑清单](docs/customization-inventory.md)：按应用/场景写死的逻辑与已知限制。
- [应用备注](docs/app-notes.md)：设计资产、图标 Prompt 与 DMG 布局。
- [Agent 工作约束](AGENTS.md)：给代码代理使用的最小工作规则。

## 关联项目

- [Pastry](https://github.com/vipic/pastry)：记录、搜索和回看临时剪贴板历史；TextFlash 更适合长期、高频文本，两者互补。
- [mac-as-code](https://github.com/vipic/mac-as-code)：可安装 TextFlash，并备份、恢复片段和应用配置的 macOS 配置脚本。

## 发布

完整发布流程见 [docs/RELEASE.md](docs/RELEASE.md)。本地签名要求见 [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)。

构建 DMG：

```bash
mise run release -- 1.2.3
```

按 git message 自动计算下一个版本并构建 DMG：

```bash
mise run release-auto
```

发布产物会写入 `dist/`。默认使用稳定代码签名证书 `Nekutai`（可通过 `CODESIGN_IDENTITY` 覆盖）；不支持 ad-hoc 回退。
发布始终强制执行 `mise run check`；本地脏工作区验收需显式传入 `--allow-dirty`，该参数不能用于正式发布。

发布到 GitHub Releases：

```bash
mise run publish -- 1.2.3
```

发布任务需要在 `main` 分支、Git 工作区干净，脚本会推送 tag 并创建 GitHub Release。
