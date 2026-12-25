import AppKit
import Foundation
import IntermCore

/// 把「入口事件」统一翻译成「在某个目录打开终端」。
///
/// 打开终端的三条入口最终都走 `open(directory:source:terminalID:)`：
/// * Finder 工具栏图标点击 / 再次激活 → 问访达要目录
/// * FinderSync 扩展 / `interm://` 链接 → 直接给目录
/// * 服务菜单 / 把文件夹拖到 App 图标 → 给选中的路径
///
/// 另外提供：
/// * `copyFinderFrontWindowPath()`：菜单栏入口问访达要当前目录后写入剪贴板；
/// * `showAbsolutePaths(_:)`：扩展「获取文件绝对地址」把选中项的绝对路径交给宿主展示并复制。
@MainActor
final class LaunchRouter {
    enum Source: String {
        case toolbarClick
        case urlScheme
        case service
        case dragAndDrop
        case statusItem
    }

    private let preferences: Preferences
    private let normalizer: PathNormalizer
    private let launcher: TerminalLauncher
    private let opener: WorkspaceOpening
    private let probe: FinderDirectoryProbe

    /// 弹出错误框时，如果需要「打开设置」，由 AppDelegate 注入回调。
    var onOpenSettings: (() -> Void)?

    /// 300ms 内的相同请求只执行一次：工具栏连点、reopen 与 URL 双触发都能被吃掉。
    private var lastRequest: (path: String, date: Date)?
    /// 是否已经走完 `applicationDidFinishLaunching`。URL 唤起时 `application(_:open:)`
    /// 可能早于启动完成，此时直接弹 NSAlert 会立即返回或抢不到焦点，所以先排队。
    private var isReadyForDialogs = false
    private var pendingAbsolutePaths: [[URL]] = []

    init(
        preferences: Preferences,
        normalizer: PathNormalizer = PathNormalizer(),
        launcher: TerminalLauncher = TerminalLauncher(),
        opener: WorkspaceOpening = NSWorkspaceOpener(),
        probe: FinderDirectoryProbe = FinderDirectoryProbe()
    ) {
        self.preferences = preferences
        self.normalizer = normalizer
        self.launcher = launcher
        self.opener = opener
        self.probe = probe
    }

    // MARK: - Entries

    /// 由 AppDelegate 在 `applicationDidFinishLaunching` 里调用，
    /// 冲掉启动完成前积压的弹窗请求。
    func applicationDidFinishLaunching() {
        isReadyForDialogs = true
        let pending = pendingAbsolutePaths
        pendingAbsolutePaths = []
        for paths in pending {
            presentAbsolutePaths(paths)
        }
    }

    func handle(urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                open(directory: url, source: .dragAndDrop, terminalID: nil)
                continue
            }
            guard url.scheme?.caseInsensitiveCompare(IntermIdentity.urlScheme) == .orderedSame else {
                Log.app.error("ignored URL \(url.absoluteString, privacy: .public)")
                continue
            }
            if IntermURL.actionName(of: url) == IntermURL.showPathAction {
                do {
                    let request = try IntermURL.parseShowPath(url)
                    showAbsolutePaths(request.paths)
                } catch {
                    Dialogs.showError(
                        title: L10n.tr("无法识别的链接", "Unrecognized link"),
                        message: "\(error)"
                    )
                }
                continue
            }
            do {
                let request = try IntermURL.parse(url)
                open(directory: request.directory, source: .urlScheme, terminalID: request.terminalID)
            } catch {
                Dialogs.showError(
                    title: L10n.tr("无法识别的链接", "Unrecognized link"),
                    message: "\(error)"
                )
            }
        }
    }

    func openFinderFrontWindow() {
        switch probe.frontWindowDirectory() {
        case .success(let directory):
            open(directory: directory, source: .toolbarClick, terminalID: nil)

        case .failure(.automationDenied):
            Log.app.error("automation denied; falling back")
            Dialogs.showAutomationDenied()
            open(directory: FinderDirectoryProbe.fallbackDirectory(), source: .toolbarClick, terminalID: nil)

        case .failure(let error):
            // 没有窗口（例如只开着「最近使用」）不算错误，静默退到桌面。
            Log.app.notice("finder probe failed: \(error.description, privacy: .public)")
            open(directory: FinderDirectoryProbe.fallbackDirectory(), source: .toolbarClick, terminalID: nil)
        }
    }

    /// 菜单栏「复制当前目录地址」：读取前台 Finder 窗口目录后写入剪贴板。
    ///
    /// 与打开终端不同，这里探测失败时不能复制 Desktop 兜底路径，否则用户会拿到
    /// 一个看起来成功、实际不是眼前目录的地址；失败时直接给出错误提示。
    func copyFinderFrontWindowPath() {
        switch probe.frontWindowDirectory() {
        case .success(let directory):
            guard Clipboard.copy(directory.path) else {
                Dialogs.showError(
                    title: L10n.tr("复制失败", "Copy failed"),
                    message: L10n.tr("无法写入系统剪贴板。", "Could not write to the system clipboard.")
                )
                return
            }
            Log.app.notice("copied \(directory.path, privacy: .public)")

        case .failure(.automationDenied):
            Dialogs.showAutomationDenied(for: .copyPath)

        case .failure(let error):
            Dialogs.showError(
                title: L10n.tr("无法复制当前目录地址", "Cannot copy the current folder path"),
                message: error.description
            )
        }
    }

    /// 扩展「获取文件绝对地址」：把选中项（文件或目录本身）的绝对路径展示给用户，
    /// 并同时写入剪贴板；多选时逐行列出全部路径。
    func showAbsolutePaths(_ paths: [URL]) {
        guard isReadyForDialogs else {
            pendingAbsolutePaths.append(paths)
            return
        }
        presentAbsolutePaths(paths)
    }

    private func presentAbsolutePaths(_ paths: [URL]) {
        let values = paths.map(\.path).filter { !$0.isEmpty }
        guard !values.isEmpty else {
            Dialogs.showError(
                title: L10n.tr("没有可显示的路径", "No path to show"),
                message: L10n.tr("没有收到有效的绝对路径。", "No valid absolute path was provided.")
            )
            return
        }
        let copied = Clipboard.copy(values.joined(separator: "\n"))
        Log.app.notice("showing \(values.count) absolute path(s), copied=\(copied, privacy: .public)")

        // 推到下一轮主循环再弹窗，确保 applicationDidFinishLaunching 已经返回。
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                Dialogs.showAbsolutePaths(values, copied: copied)
                if let self, !self.preferences.keepRunning {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func open(selection: [URL]) {
        guard let directory = normalizer.directory(forSelection: selection) else {
            Dialogs.showError(
                title: L10n.tr("没有可用的目录", "No usable directory"),
                message: L10n.tr("选中的项目里没有能打开的文件夹。", "None of the selected items is a folder.")
            )
            return
        }
        open(directory: directory, source: .service, terminalID: nil)
    }

    // MARK: - Core

    private func open(directory rawURL: URL, source: Source, terminalID: String?) {
        let directory: URL
        do {
            directory = try normalizer.directory(for: rawURL)
        } catch {
            Dialogs.showError(
                title: L10n.tr("无法打开这个位置", "Cannot open this location"),
                message: (error as? CustomStringConvertible)?.description ?? "\(error)"
            )
            return
        }

        if let lastRequest, lastRequest.path == directory.path, Date().timeIntervalSince(lastRequest.date) < 0.4 {
            Log.app.notice("deduplicated request for \(directory.path, privacy: .public)")
            return
        }
        lastRequest = (directory.path, Date())

        let preset = terminalID.flatMap(TerminalCatalog.preset(withID:)) ?? preferences.preset
        let launch: ResolvedLaunch
        do {
            launch = try launcher.resolve(
                preset: preset,
                customApplicationPath: preferences.customApplicationPath,
                customArguments: preferences.customArguments,
                directory: directory
            )
        } catch {
            Dialogs.showError(
                title: L10n.tr("终端配置不可用", "Terminal configuration problem"),
                message: (error as? CustomStringConvertible)?.description ?? "\(error)",
                settingsHint: true,
                onOpenSettings: onOpenSettings
            )
            return
        }

        do {
            try launcher.perform(launch, directory: directory, using: opener)
            preferences.lastUsedDirectory = directory.path
            Log.app.notice(
                "opened \(directory.path, privacy: .public) with \(preset.id, privacy: .public) source=\(source.rawValue, privacy: .public)"
            )
            if !preferences.keepRunning {
                NSApp.terminate(nil)
            }
        } catch {
            Dialogs.showError(
                title: L10n.tr("启动终端失败", "Failed to launch the terminal"),
                message: (error as? CustomStringConvertible)?.description ?? "\(error)",
                settingsHint: true,
                onOpenSettings: onOpenSettings
            )
        }
    }
}
