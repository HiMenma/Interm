# 排错手册

先看日志，大部分问题一眼就能定位：

```bash
log show --last 5m --info --predicate 'subsystem == "com.menmapro.Interm"' --style compact
```

## 1. 手动拖入工具栏的 Interm 图标点了没反应

1. 确认 App 在跑：`pgrep -fl "Interm.app/Contents/MacOS/Interm"`；没有就 `open ~/Applications/Interm.app` 看设置窗口是否正常。
2. 看日志里有没有 `opened … source=toolbarClick`：
   - 有 → 终端启动逻辑执行了，问题在终端那边（见第 4 节）。
   - 没有 `automation denied`、也没有 `finder probe failed` → 可能 App 没收到点击（`reopen` 事件）。
     手动验证探测逻辑：`~/Applications/Interm.app/Contents/MacOS/Interm --probe-finder`。
3. 第一次点击会弹「Interm 想要控制访达」。若误点了拒绝：
   系统设置 › 隐私与安全性 › 自动化 › Interm → 勾上「访达」；
   或先退出 App 再 `tccutil reset AppleEvents com.menmapro.Interm` 触发重新询问。

## 2. 右键菜单不出现

```bash
pluginkit -m -A -v -p com.apple.FinderSync | grep -i menmapro
```

- **没有任何输出** → 扩展没注册：
  ```bash
  pluginkit -a ~/Applications/Interm.app/Contents/PlugIns/IntermFinder.appex
  pluginkit -e use -i com.menmapro.Interm.Finder
  killall pkd; killall Finder
  ```
- **前面是 `-`** → 已注册但被关掉：系统设置 › 通用 › 登录项与扩展 › 扩展 › 访达扩展，勾选 Interm。
- **前面是 `+` 但菜单仍不出现** → Finder 没重新加载，`killall Finder` 后再开一个窗口。
  还是不行就看扩展进程是否在跑：`pgrep -fl IntermFinder`。

## 3. 扩展进程反复崩溃（spawn 循环）

特征：`pgrep` 能看到进程但马上消失，`~/Library/Logs/DiagnosticReports/IntermFinder-*.ips` 里堆了一串。

```bash
ls -t ~/Library/Logs/DiagnosticReports | grep IntermFinder | head
```

打开 `.ips`，如果调用栈是：

```
ExtensionFoundation  EXExtensionMain(_:_:) + 3900
Foundation           NSExtensionMain + 200
IntermFinder         main + …
```

说明扩展是**用 Swift `main()` 调 `NSExtensionMain()`** 的旧构建（会在 `brk` 处崩溃）。
正确构建的二进制里 `_main` 只是一句 `return 0`，入口点是 `_NSExtensionMain`：

```bash
otool -tvV ~/Applications/Interm.app/Contents/PlugIns/IntermFinder.appex/Contents/MacOS/IntermFinder | sed -n '/^_main:/,+2p'
# 期望：
# _main:
#   mov  w0, #0x0
#   ret
```

修复：重新 `make build && make install`（`Scripts/build.sh` 有守卫，这种二进制现在根本构建不出来）。

## 3.5 右键菜单「点了没反应」

先看扩展日志：

```bash
log stream --info --predicate 'subsystem == "com.menmapro.Interm" and category == "finder"'
```

正常一次右键菜单应该有 2 项（打开终端 / 复制当前目录地址）。点「在终端中打开」后看到：

```
menu kind=1 entries=2
handing off /Users/you/project via cache opened=true
```

点「复制当前目录地址」后看到：

```
menu kind=1 entries=2
copied /Users/you/project via cache ok=true
```

| 现象 | 含义 | 处理 |
| --- | --- | --- |
| 只有 `menu kind=…`，没有 `handing off …` | 菜单动作没被调用（旧版本 bug：靠 `representedObject` 传目录，Finder 序列化后丢掉了） | 升级到这个版本：`make build && make install`，再 `killall pkd; killall Finder` |
| `handing off … opened=false` | 沙盒里 `NSWorkspace.open` 失败 | 确认 `interm://` 已注册：`lsregister -dump \| grep interm`；重装一次 |
| `handing off … via fallback` | Finder 没给出 `targetedURL`，退到了桌面 | 换个普通文件夹窗口再试；「最近使用」「iCloud 共享」这类虚拟位置没有真实路径 |
| 点一次却开了两个窗口 | 旧版本 bug（URL 唤起后又当成工具栏点击） | 同上，升级即可 |
| `copied … ok=false` | 剪贴板写入失败 | 重启 Finder 后再试；仍失败查看扩展日志里的 `copied` 记录 |

## 4. 终端打开了，但不在目标目录

- 看 `--dry-run` 输出，确认解析出来的目录与启动方式：
  ```bash
  ~/Applications/Interm.app/Contents/MacOS/Interm --open-at "/要/检查/的目录" --dry-run
  ```
- Terminal / iTerm2 / Warp 走的是「文件夹当文档」：它们在 `Info.plist` 里必须声明 `public.directory`。
  终端自身版本太老可能不支持，换 Terminal 试一次即可区分。
- kitty / WezTerm / Alacritty 走命令行参数，检查 App 内可执行文件存在：
  ```bash
  ls /Applications/kitty.app/Contents/MacOS/kitty
  ```
- 自定义模板必须包含 `{dir}`，否则会直接报错而不是打开错误目录。

## 5. 服务菜单里没有「在终端中打开」

```bash
/System/Library/CoreServices/pbs -flush
killall Finder
```

仍不显示：系统设置 › 键盘 › 键盘快捷键 › 服务，找到「在终端中打开」勾选。
服务列表是登录时缓存的，必要时注销重登。

## 6. 完全卸载 / 清理幽灵扩展

```bash
make uninstall
# 或手动
pluginkit -e ignore -i com.menmapro.Interm.Finder
pluginkit -r ~/Applications/Interm.app/Contents/PlugIns/IntermFinder.appex
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u ~/Applications/Interm.app
rm -rf ~/Applications/Interm.app
killall pkd
```

如果系统设置里还残留旧条目（例如你在多个目录构建过同一个 App）：

```bash
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -dump \
  | grep -B2 -A2 -i interm | grep "path:" | sort -u
# 对每个不再存在的路径：
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u <那个路径>
killall pkd; killall Finder
```

## 6.5 升级后 Finder 工具栏还残留旧的 Interm 下拉按钮

新版本不再向系统提供扩展工具栏项。升级后如果旧图标还在：

```bash
# 先重启 Finder，让系统重新读取扩展声明的工具栏项
killall Finder

# 仍不消失就打开自定义工具栏，把 Interm 拖出：
# Finder 菜单栏 › 显示 › 自定义工具栏…（或右键工具栏空白处）
```

旧版本会把 `com.menmapro.Interm.Finder` 记录在 Finder 的工具栏配置里；它不会再重新出现，但不会自动从已定制的工具栏中移除。

## 7. 从源码重新构建失败

| 现象 | 处理 |
| --- | --- |
| `Source files for target … should be located under …` | 不要在 `Package.swift` 里给 target 乱加 `path`，保持默认目录结构 |
| `error: IntermFinder 的 Swift main() 里出现了函数调用` | 有人把顶层代码加回了 `Sources/IntermFinder`；入口点必须交给 `-e _NSExtensionMain` |
| `codesign` 报 `resource fork, Finder information, or similar detritus not allowed` | `xattr -cr dist/Interm.app` 后重跑构建脚本（脚本里已自动处理） |
| 改了代码但行为没变 | 旧 App 还在跑：`pkill -x Interm`，然后 `make install` 会用 `ditto` 覆盖 |

## 8. 有用的诊断命令

```bash
# 版本 / 自检
~/Applications/Interm.app/Contents/MacOS/Interm --version
~/Applications/Interm.app/Contents/MacOS/Interm --selftest

# 直接问 Finder 当前目录（会触发自动化授权）
~/Applications/Interm.app/Contents/MacOS/Interm --probe-finder

# 扩展注册与状态
pluginkit -m -A -v -p com.apple.FinderSync

# 当前 Finder 工具栏是否残留旧版扩展项
defaults read com.apple.finder "NSToolbar Configuration Browser" 2>/dev/null | grep -i interm || true

# 统一日志
log stream --info --predicate 'subsystem == "com.menmapro.Interm"'
```
