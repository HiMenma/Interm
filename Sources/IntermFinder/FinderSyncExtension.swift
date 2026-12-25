import AppKit
import FinderSync
import Foundation
import IntermCore

/// FinderSync 扩展的 principal class。
///
/// 它跑在沙箱里，因此只做三件事：
/// 1. 把 Finder 的上下文（窗口目录 / 选中项）折算成菜单项；
/// 2. 打开终端时拼一个 `interm://open?path=...` 交给宿主 App；
///    获取文件绝对地址时拼 `interm://show-path?path=...` 交给宿主 App 展示并复制；
/// 3. 复制目录地址时直接写系统剪贴板（沙箱允许，不需要拉起宿主）。
///
/// 扩展不提供 Finder 工具栏按钮：`FIFinderSync` 的 `toolbarItemName` /
/// `toolbarItemImage` / `toolbarItemToolTip` 一旦实现，系统就会把扩展按钮自动
/// 加进 Finder 工具栏；产品上只保留右键菜单，所以这三个属性故意不实现。
@objc(IntermFinderExtension)
public final class IntermFinderExtension: FIFinderSync {
    /// 本次菜单里每个 tag 对应的目录。Finder 回调动作时可能丢失 representedObject，
    /// 这份缓存是首选线索，tag 是 NSMenuItem 自带的整型属性，能跨过菜单序列化。
    private var menuDirectoryCache: [Int: URL] = [:]
    /// 本次菜单里「获取文件绝对地址」项对应的选中项路径（可能多选）。
    private var menuPathCache: [Int: [URL]] = [:]

    public override init() {
        super.init()

        // 监视整个文件系统：这样任何本地目录下的窗口都能拿到右键菜单。
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/", isDirectory: true)]
        Log.finder.notice("extension ready, directoryURLs=/")
    }

    // MARK: - Menus

    public override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let controller = FIFinderSyncController.default()
        let kind = FinderMenuKind(rawValue: Int(menuKind.rawValue)) ?? .contextualForContainer
        let entries = ExtensionMenuModel.entries(
            kind: kind,
            targetedURL: controller.targetedURL(),
            selectedURLs: controller.selectedItemURLs() ?? [],
            isDirectory: Self.isDirectory,
            fallbackDirectory: FinderDirectoryProbe.fallbackDirectory()
        )

        menuDirectoryCache = Dictionary(uniqueKeysWithValues: entries.map { ($0.tag, $0.directory) })
        menuPathCache = Dictionary(uniqueKeysWithValues: entries.filter { !$0.paths.isEmpty }.map { ($0.tag, $0.paths) })
        Log.finder.notice("menu kind=\(menuKind.rawValue) entries=\(entries.count)")

        let menu = NSMenu(title: IntermIdentity.displayName)
        for entry in entries {
            let item = NSMenuItem(
                title: entry.title,
                action: Self.selector(for: entry.action),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = entry.tag
            // 双重保险：万一 cache 对不上，字符串形式的路径还有机会活下来。
            if entry.action == .showAbsolutePath, let encoded = ExtensionMenuModel.encodePaths(entry.paths) {
                item.representedObject = encoded
            } else {
                item.representedObject = entry.directory.path
            }
            menu.addItem(item)
        }
        return menu
    }

    private static func selector(for action: ExtensionMenuAction) -> Selector {
        switch action {
        case .openTerminal:
            return #selector(openInTerminal(_:))
        case .copyPath:
            return #selector(copyDirectoryPath(_:))
        case .showAbsolutePath:
            return #selector(showAbsolutePath(_:))
        }
    }

    @objc private func openInTerminal(_ sender: Any?) {
        let resolution = resolveDirectory(sender)
        guard let url = IntermURL.make(from: IntermOpenRequest(directory: resolution.directory)) else {
            Log.finder.error("cannot build interm:// URL")
            return
        }
        let opened = NSWorkspace.shared.open(url)
        Log.finder.notice(
            "handing off \(resolution.directory.path, privacy: .public) via \(resolution.source, privacy: .public) opened=\(opened, privacy: .public)"
        )
    }

    @objc private func copyDirectoryPath(_ sender: Any?) {
        let resolution = resolveDirectory(sender)
        let copied = Clipboard.copy(resolution.directory.path)
        Log.finder.notice(
            "copied \(resolution.directory.path, privacy: .public) via \(resolution.source, privacy: .public) ok=\(copied, privacy: .public)"
        )
    }

    @objc private func showAbsolutePath(_ sender: Any?) {
        let resolution = resolvePaths(sender)
        guard let url = IntermURL.makeShowPath(from: IntermShowPathRequest(paths: resolution.paths)) else {
            Log.finder.error("cannot build interm://show-path URL")
            return
        }
        let opened = NSWorkspace.shared.open(url)
        Log.finder.notice(
            "handing off \(resolution.paths.count) absolute path(s) via \(resolution.source, privacy: .public) opened=\(opened, privacy: .public)"
        )
    }

    private func resolveDirectory(_ sender: Any?) -> ExtensionMenuResolution {
        let controller = FIFinderSyncController.default()
        let item = sender as? NSMenuItem
        return ExtensionMenuModel.resolve(
            tag: item?.tag ?? -1,
            cache: menuDirectoryCache,
            representedObject: item?.representedObject,
            targetedURL: controller.targetedURL(),
            selectedURLs: controller.selectedItemURLs() ?? [],
            isDirectory: Self.isDirectory,
            fallbackDirectory: FinderDirectoryProbe.fallbackDirectory()
        )
    }

    private func resolvePaths(_ sender: Any?) -> ExtensionPathResolution {
        let controller = FIFinderSyncController.default()
        let item = sender as? NSMenuItem
        return ExtensionMenuModel.resolvePaths(
            tag: item?.tag ?? -1,
            cache: menuPathCache,
            representedObject: item?.representedObject,
            targetedURL: controller.targetedURL(),
            selectedURLs: controller.selectedItemURLs() ?? [],
            fallbackDirectory: FinderDirectoryProbe.fallbackDirectory()
        )
    }

    // MARK: - Helpers

    /// 沙箱里判断目录要小心：`fileExists` 可能因为权限返回 false，
    /// 此时退回 `URLResourceValues`，最后才看 URL 是否自带目录尾斜杠。
    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue
        }
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey]), let value = values.isDirectory {
            return value
        }
        return url.hasDirectoryPath
    }
}
