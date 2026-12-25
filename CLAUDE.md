# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 常用命令

构建、测试、打包都走 `Makefile` / `Scripts/`，不依赖 `.xcodeproj`：

```bash
make build              # swift build -c release + 组装 dist/Interm.app（含 .appex）+ ad-hoc 签名
make test               # swift test（只测 IntermCore，无需 GUI）
swift test --filter IntermURLTests                                # 跑单个测试类
swift test --filter IntermURLTests/testRoundTripWithoutTerminal   # 跑单个测试方法
make smoke              # 构建后执行 --open-at /tmp --dry-run，验证路径与终端解析（不开窗口）
make selftest           # 构建后跑 Scripts/selftest.sh（结构 / plist / 签名 / entitlement / 运行时自检）
make install            # 安装到 ~/Applications 并用 pluginkit / lsregister 注册
make install-system     # 安装到 /Applications（可能触发「App 管理」授权）
make uninstall          # 先注销扩展和 LaunchServices 再删文件（顺序不能反，否则留幽灵扩展）
make dist VERSION=1.2.0 BUILD_NUMBER=42   # 产出 zip + sha256，并回读校验解压后的签名
```

- CI（macos-15，`.github/workflows/ci.yml`）依次执行：`make build` → `make test` → `./Scripts/selftest.sh`。
- 改了代码但行为没变，多半是旧进程还在跑：`pkill -x Interm && make install`，必要时 `killall pkd; killall Finder`。
- `make icons`（`swift Scripts/make-icons.swift`）会覆盖已提交的 `Bundle/Interm.icns` 和 `Bundle/Interm.iconset`，非改图标不要跑。
- `make selftest` 中扩展「未注册 / 未启用」只作提示、不算硬失败；`selftest.sh` 对 `Interm --selftest` 非零退出也只打印提示。产物结构、签名、entitlement 失败才会 `exit 1`。

## 进程与沙盒边界（核心架构）

SwiftPM 三个 target（`Package.swift`）职责严格分开，跨进程协作方式是理解本仓库的关键：

| Target | 沙盒 | 职责 |
| --- | --- | --- |
| `IntermCore` | 库 | 纯逻辑：URL 协议、路径归一、终端预设与启动器、Finder 探测、扩展菜单模型、偏好、日志。**不能依赖 App 或扩展 target**。 |
| `Interm`（宿主，`LSUIElement`） | 否 | 唯一能用 AppleScript 读 Finder 前台窗口目录（`FinderDirectoryProbe`，需「自动化」授权）、唯一真正启动终端的进程；持有 SwiftUI 设置、状态栏、`Preferences`。 |
| `IntermFinder`（`.appex`） | 是（pkd 强制） | 只做右键菜单和复制路径到剪贴板；「打开终端」拼 `interm://open?path=…` 通过 `NSWorkspace.shared.open(url)` 交给宿主。 |

为什么扩展不直接 `Process` 启动终端：沙盒内 fork 的子进程继承 seatbelt，会被系统静默拒绝。也不要让扩展改用 App Group / 共享文件读配置——扩展不读 `Preferences`，终端选择一律由宿主决定，避免配置漂移；扩展也不要引入 `KeyValueStoring` 读偏好。

宿主的统一执行管线（`Sources/Interm/LaunchRouter.swift`）：

```
入口（工具栏 reopen / interm:// URL / NSServices / CLI / 菜单栏）
  → 目录取决于入口：AppleScript 探测 / URL path 参数 / 选中项
  → PathNormalizer（文件→父目录、去尾斜杠、解析符号链接、校验存在）
  → TerminalLauncher.resolve（预设 .openFolderDocument / .arguments / .custom）
  → TerminalLauncher.perform（NSWorkspace 把文件夹当文档打开，或 Process 执行 Contents/MacOS 下二进制）
```

- Terminal / iTerm2 / Warp 走 `NSWorkspace.open([dir], withApplicationAt:)`（利用终端声明的 `public.directory` 文档类型），**不要**给终端发 AppleScript（会多要一份自动化权限）。kitty / WezTerm / Alacritty 走 CLI 参数，自定义模板必须含 `{dir}`。
- 失败兜底不对称：「打开终端」探测失败静默退回 `~/Desktop`（无桌面则 `$HOME`）；「复制当前目录地址」（`LaunchRouter.copyFinderFrontWindowPath`）失败必须弹窗报错，不能复制兜底桌面路径冒充成功。

## 实测踩坑换来的硬约束（改动前必读）

详细背景见 `docs/DESIGN.md`，排障见 `docs/TROUBLESHOOTING.md`。以下约束违反任意一条都会导致线上实测故障，且很多无法靠单测发现：

1. **扩展入口点必须是 `_NSExtensionMain`**：`Package.swift` 用 `.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])` 指定入口。`Sources/IntermFinder/` 下**绝不能**放带顶层代码的 `main.swift` 或 Swift `main()`——即使里面只是调用 `NSExtensionMain()`，也会在 `ExtensionFoundation.EXExtensionMain` 里 `brk #0x1` 秒崩。`Scripts/build.sh` 会反汇编 `_main` 检查是否有 `bl` 调用，有则直接让构建失败。
2. **扩展故意不提供 Finder 工具栏按钮**：不要给 `IntermFinderExtension` 加 `toolbarItemName` / `toolbarItemImage` / `toolbarItemToolTip`——一旦实现，系统加的是只能弹下拉菜单的 widget（SDK 没有工具栏单击回调），不是一键按钮。工具栏一键入口靠用户把 `Interm.app` 拖进工具栏，由宿主接 `applicationShouldHandleReopen`。
3. **`targetedURL()` 只在 `menuForMenuKind:` 和菜单动作回调里可靠**：扩展在 `init` 里设 `directoryURLs = ["/"]` 监视全盘。Finder 会序列化扩展返回的 `NSMenu`，动作回调里 `sender.representedObject` 实测会变成 `nil`。因此目录解析必须走 `ExtensionMenuModel.resolve` 的多级回退：`tag` 对应的进程内缓存 → `representedObject` → `targetedURL()` → 选中项 → 桌面。缓存值若等于兜底目录，要优先再问一次 `targetedURL()`（避免虚拟位置残留上次的兜底）。
4. **URL 唤起时 `application(_:open:)` 先于 `applicationDidFinishLaunching`**：用 `AppDelegate.didReceiveOpenEvent` 阻止 URL 启动后再被当成工具栏点击多开一个窗口；非 URL 冷启动靠 0.35s 延迟定时器等可能的 URL 事件；`LaunchRouter` 另有同目录 0.4s 去重。改启动时序时这三处要一起看。
5. **`interm:` 无 `//` 写法跨系统解析不一致**：`IntermURL.parse` 手工把 `interm:open?...` 归一成 `interm://open?...` 再解析（macOS 15 与 27 的 Foundation 对 opaque URL 处理不同），不要删掉这段归一化。
6. **签名与打包纪律**：
   - 签名由内向外（先签 `.appex` 内二进制与 `.appex` 本体并带 `Bundle/IntermFinder.entitlements`，再签宿主 `.app`），宿主不沙箱、扩展带 `app-sandbox`。ad-hoc 签名（`codesign -s -`）仅够本机 pkd 加载，对外分发需真实证书并去掉 `get-task-allow`。
   - 构建和安装脚本会清 `xattr`；打发布 zip 必须用 `Scripts/dist.sh` 里的 `ditto -c -k --keepParent --norsrc --noextattr --noqtn --noacl`——否则 zip 里的 AppleDouble `._` 文件会让用户解压后签名立刻失效。
   - 替换安装用 `ditto` 前先 `pkill -x Interm`，避免运行中的进程仍指向旧 inode。

## 代码约定与测试策略

- **可测逻辑下沉到 `IntermCore`**：单测只覆盖 `IntermCore`（`Tests/IntermCoreTests`，XCTest）。需要碰系统边界的依赖通过协议注入以便 mock：`FileSystemProbing`、`KeyValueStoring`、`WorkspaceOpening`、`CommandRunning`、`AppleScriptRunning`。
- `IntermCore` 不 `import FinderSync`：`ExtensionMenuModel` 用自定义 `FinderMenuKind: Int`（rawValue 对齐 `FIMenuKind`），由扩展层转换，保证菜单规则能单测。新增纯逻辑遵循同样做法。
- **标识符改动要同步多处**：`com.menmapro.Interm`（宿主）、`com.menmapro.Interm.Finder`（扩展）、`interm`（URL scheme）、`openInTerminalHere`（服务）集中在 `IntermCore/IntermIdentity.swift`，但同时硬编码在 `Bundle/Interm-Info.plist`、`Bundle/IntermFinder-Info.plist`、`Scripts/install.sh`、`Scripts/uninstall.sh`、`Scripts/selftest.sh`（后者还断言了 `PrincipalClass = IntermFinderExtension`，对应 `@objc(IntermFinderExtension)`）。改一处必须全查。
- **界面与报错文案双语**：用 `L10n.tr("中文", "English")` 内联传两种语言，不用 `.strings` 文件；测试可设 `L10n.forcedLanguage`。代码注释与 `docs/` 文档使用中文。
- **日志排查**：扩展是独立进程，`print` 看不到，统一用 `os.Logger`（`Log.app` / `Log.finder` / `Log.core`）：

  ```bash
  log stream --info --predicate 'subsystem == "com.menmapro.Interm"'
  dist/Interm.app/Contents/MacOS/Interm --open-at "/some/dir" --dry-run --json
  dist/Interm.app/Contents/MacOS/Interm --probe-finder   # 会触发自动化授权弹窗
  ```
