import Foundation

/// Finder 要求的菜单类型，取值与 `FIMenuKind` 一致。
///
/// 这里刻意不 `import FinderSync`，好让菜单规则能在单元测试里跑。
public enum FinderMenuKind: Int, Sendable {
    case contextualForItems = 0
    case contextualForContainer = 1
    case contextualForSidebar = 2
    case toolbar = 3
}

/// 菜单项要执行的动作。
///
/// * `openTerminal` / `showAbsolutePath` 需要拉起宿主 App（沙盒里不能可靠弹窗，也不能启动终端）；
/// * `copyPath` 直接在扩展进程里写剪贴板，不需要拉起宿主 App。
public enum ExtensionMenuAction: Equatable, Sendable {
    case openTerminal
    case copyPath
    case showAbsolutePath
}

public struct ExtensionMenuEntry: Equatable, Sendable {
    /// 菜单项在本次菜单里的序号，写进 `NSMenuItem.tag`。
    ///
    /// Finder 会把扩展返回的菜单序列化后再回调动作，`representedObject` 可能在
    /// 这一趟里丢掉（实测：动作被调用时 `representedObject` 为 nil），
    /// 而 `tag` 是 NSMenuItem 自己的整型属性，能活下来。
    public let tag: Int
    public let title: String
    public let directory: URL
    public let action: ExtensionMenuAction
    /// 仅 `.showAbsolutePath` 使用：所选文件/目录本身的绝对路径，按选择顺序排列。
    public let paths: [URL]

    public init(
        tag: Int,
        title: String,
        directory: URL,
        action: ExtensionMenuAction = .openTerminal,
        paths: [URL] = []
    ) {
        self.tag = tag
        self.title = title
        self.directory = directory
        self.action = action
        self.paths = paths
    }
}

/// 菜单动作最终解析出来的目录，以及它是从哪条线索拿到的（用于日志排查）。
public struct ExtensionMenuResolution: Equatable, Sendable {
    public let directory: URL
    public let source: String

    public init(directory: URL, source: String) {
        self.directory = directory
        self.source = source
    }
}

/// 「获取文件绝对地址」动作最终解析出来的路径列表，以及来源（用于日志排查）。
public struct ExtensionPathResolution: Equatable, Sendable {
    public let paths: [URL]
    public let source: String

    public init(paths: [URL], source: String) {
        self.paths = paths
        self.source = source
    }
}

/// FinderSync 菜单的纯逻辑部分。
///
/// 扩展进程（沙箱）里能拿到的只有 `targetedURL()` 和 `selectedItemURLs()`，
/// 且这两个值在虚拟位置或菜单边界情况下可能是 `nil`；这里的规则把它们折算成确定的菜单项，
/// 剩下的部分（创建 NSMenu）留给扩展。
public enum ExtensionMenuModel {
    public static func entries(
        kind: FinderMenuKind,
        targetedURL: URL?,
        selectedURLs: [URL],
        isDirectory: (URL) -> Bool,
        fallbackDirectory: URL
    ) -> [ExtensionMenuEntry] {
        switch kind {
        case .contextualForSidebar:
            return []

        case .contextualForContainer, .toolbar:
            let directory = targetedURL ?? fallbackDirectory
            let copyDirectory = isDirectory(directory) ? directory : directory.deletingLastPathComponent()
            return [
                ExtensionMenuEntry(tag: 0, title: currentFolderTitle, directory: directory, action: .openTerminal),
                ExtensionMenuEntry(tag: 1, title: copyCurrentDirectoryTitle, directory: copyDirectory, action: .copyPath),
                ExtensionMenuEntry(
                    tag: 2,
                    title: absolutePathTitle,
                    directory: directory,
                    action: .showAbsolutePath,
                    paths: [copyDirectory]
                )
            ]

        case .contextualForItems:
            let directory: URL
            if selectedURLs.count == 1, let selected = selectedURLs.first {
                directory = isDirectory(selected) ? selected : selected.deletingLastPathComponent()
            } else {
                directory = targetedURL ?? fallbackDirectory
            }
            let copyDirectory = isDirectory(directory) ? directory : directory.deletingLastPathComponent()
            // 绝对地址要的是选中项本身（文件不换成父目录），多选时全部保留。
            let absolutePaths = selectedURLs.isEmpty ? [copyDirectory] : selectedURLs
            return [
                ExtensionMenuEntry(tag: 0, title: selectedItemTitle, directory: directory, action: .openTerminal),
                ExtensionMenuEntry(tag: 1, title: copyCurrentDirectoryTitle, directory: copyDirectory, action: .copyPath),
                ExtensionMenuEntry(
                    tag: 2,
                    title: absolutePathTitle,
                    directory: directory,
                    action: .showAbsolutePath,
                    paths: absolutePaths
                )
            ]
        }
    }

    /// 菜单项被点击时，按可靠性从高到低找目录。
    ///
    /// 顺序：本次菜单的缓存 → `representedObject` → `targetedURL()` → 选中项 → 桌面。
    /// `targetedURL()` 在「菜单动作」里是官方支持的用法，作为兜底足够可靠。
    public static func resolve(
        tag: Int,
        cache: [Int: URL],
        representedObject: Any?,
        targetedURL: URL?,
        selectedURLs: [URL],
        isDirectory: (URL) -> Bool,
        fallbackDirectory: URL
    ) -> ExtensionMenuResolution {
        // 若构建菜单时就没拿到 targetedURL（虚拟位置偶尔如此），缓存里存的是兜底目录；
        // 这种情况宁可再问一次 targetedURL()，它比「上次的兜底」更可能指向用户眼前的文件夹。
        if let cached = cache[tag], cached != fallbackDirectory {
            return ExtensionMenuResolution(directory: cached, source: "cache")
        }
        if let path = representedObject as? String, !path.isEmpty {
            return ExtensionMenuResolution(directory: URL(fileURLWithPath: path, isDirectory: true), source: "representedObject")
        }
        if let url = representedObject as? URL {
            return ExtensionMenuResolution(directory: url, source: "representedObject")
        }
        if let targetedURL {
            return ExtensionMenuResolution(directory: targetedURL, source: "targeted")
        }
        if let first = selectedURLs.first {
            let directory = isDirectory(first) ? first : first.deletingLastPathComponent()
            return ExtensionMenuResolution(directory: directory, source: "selection")
        }
        return ExtensionMenuResolution(directory: fallbackDirectory, source: "fallback")
    }

    /// 「获取文件绝对地址」被点击时，解析要展示的选中项路径。
    ///
    /// 顺序：本次菜单的缓存 → `representedObject`（JSON 数组或单个路径字符串）→
    /// 当前选中项 → `targetedURL()` → 缓存里的兜底目录 → 桌面。
    /// 选中项优先于 `targetedURL()`：这个动作要的是文件本身，而 `targetedURL()` 是所在目录。
    public static func resolvePaths(
        tag: Int,
        cache: [Int: [URL]],
        representedObject: Any?,
        targetedURL: URL?,
        selectedURLs: [URL],
        fallbackDirectory: URL
    ) -> ExtensionPathResolution {
        if let cached = cache[tag], !cached.isEmpty, cached != [fallbackDirectory] {
            return ExtensionPathResolution(paths: cached, source: "cache")
        }
        if let decoded = decodePaths(representedObject), !decoded.isEmpty {
            return ExtensionPathResolution(paths: decoded, source: "representedObject")
        }
        if !selectedURLs.isEmpty {
            return ExtensionPathResolution(paths: selectedURLs, source: "selection")
        }
        if let targetedURL {
            return ExtensionPathResolution(paths: [targetedURL], source: "targeted")
        }
        if let cached = cache[tag], !cached.isEmpty {
            return ExtensionPathResolution(paths: cached, source: "cache")
        }
        return ExtensionPathResolution(paths: [fallbackDirectory], source: "fallback")
    }

    /// 把路径列表编码成 `representedObject` 可携带的字符串（JSON 数组）。
    public static func encodePaths(_ paths: [URL]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: paths.map(\.path), options: []),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    /// 解析 `representedObject`：兼容 JSON 路径数组、单个路径字符串、URL 或字符串数组。
    public static func decodePaths(_ object: Any?) -> [URL]? {
        guard let object else { return nil }

        if let text = object as? String {
            if let data = text.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data),
               let values = parsed as? [String],
               !values.isEmpty {
                return values.map { URL(fileURLWithPath: $0) }
            }
            guard !text.isEmpty else { return nil }
            return [URL(fileURLWithPath: text)]
        }
        if let url = object as? URL {
            return [url]
        }
        if let urls = object as? [URL], !urls.isEmpty {
            return urls
        }
        if let values = object as? [String], !values.isEmpty {
            return values.map { URL(fileURLWithPath: $0) }
        }
        if let array = object as? NSArray {
            let values = array.compactMap { item -> String? in
                if let text = item as? String { return text }
                if let url = item as? URL { return url.path }
                return nil
            }
            if !values.isEmpty {
                return values.map { URL(fileURLWithPath: $0) }
            }
        }
        return nil
    }

    public static var currentFolderTitle: String {
        L10n.tr("在终端中打开当前文件夹", "Open Current Folder in Terminal")
    }

    public static var selectedItemTitle: String {
        L10n.tr("在终端中打开", "Open in Terminal")
    }

    public static var copyCurrentDirectoryTitle: String {
        L10n.tr("复制当前目录地址", "Copy Current Folder Path")
    }

    public static var absolutePathTitle: String {
        L10n.tr("获取文件绝对地址", "Get Absolute Path")
    }
}
