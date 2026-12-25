import Foundation

/// 一次「在某目录打开终端」的请求。
public struct IntermOpenRequest: Equatable, Sendable {
    /// 目标目录（绝对路径）。
    public let directory: URL
    /// 指定终端预设 id；nil 表示使用用户在设置里的选择。
    public let terminalID: String?

    public init(directory: URL, terminalID: String? = nil) {
        self.directory = directory
        self.terminalID = terminalID
    }
}

/// 一次「显示文件绝对地址」的请求。
///
/// FinderSync 扩展在沙盒里没法可靠弹窗，因此把选中项的绝对路径通过 URL 交给宿主 App：
/// 由宿主弹窗展示并写入剪贴板。
public struct IntermShowPathRequest: Equatable, Sendable {
    /// 要展示的绝对路径（所选文件/目录本身，按选择顺序）。
    public let paths: [URL]

    public init(paths: [URL]) {
        self.paths = paths
    }
}

/// `interm://` 链接的生成与解析。
///
/// 支持两个动作：
/// * `open?path=...&terminal=...`：在目录打开终端（扩展 / 脚本调用）；
/// * `show-path?path=...&path=...`：展示并复制所选文件/目录的绝对路径（扩展调用）。
///
/// 这个 URL 有两个用途：
/// 1. FinderSync 扩展（沙盒）把它交给宿主 App，这是沙箱内唯一需要的跨进程通道；
/// 2. 允许用户/脚本从命令行直接调用：`open "interm://open?path=/tmp"`。
public enum IntermURL {
    public enum ParseFailure: Error, Equatable, CustomStringConvertible {
        case notIntermScheme(String)
        case unsupportedAction(String)
        case missingPath
        case invalidPath(String)

        public var description: String {
            switch self {
            case .notIntermScheme(let scheme):
                return L10n.tr("不是 interm:// 链接（scheme 为 \(scheme)）",
                               "Not an interm:// URL (scheme is \(scheme))")
            case .unsupportedAction(let host):
                return L10n.tr("不支持的 interm:// 动作：\(host)",
                               "Unsupported interm:// action: \(host)")
            case .missingPath:
                return L10n.tr("链接里缺少 path 参数", "The URL has no path parameter")
            case .invalidPath(let value):
                return L10n.tr("链接里的路径无效：\(value)", "Invalid path in URL: \(value)")
            }
        }
    }

    /// 打开终端动作（`interm://open?path=...`）。
    public static let action = "open"
    /// 展示文件绝对地址动作（`interm://show-path?path=...`）。
    public static let showPathAction = "show-path"

    public static func make(from request: IntermOpenRequest) -> URL? {
        var components = URLComponents()
        components.scheme = IntermIdentity.urlScheme
        components.host = action

        var items = [URLQueryItem(name: "path", value: request.directory.path)]
        if let terminalID = request.terminalID, !terminalID.isEmpty {
            items.append(URLQueryItem(name: "terminal", value: terminalID))
        }
        components.queryItems = items
        return components.url
    }

    public static func makeShowPath(from request: IntermShowPathRequest) -> URL? {
        guard !request.paths.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = IntermIdentity.urlScheme
        components.host = showPathAction
        components.queryItems = request.paths.map { URLQueryItem(name: "path", value: $0.path) }
        return components.url
    }

    /// 提取链接里的动作名（`open` / `show-path`），非 `interm` scheme 或空动作返回 nil。
    public static func actionName(of url: URL) -> String? {
        guard let scheme = url.scheme, scheme.caseInsensitiveCompare(IntermIdentity.urlScheme) == .orderedSame else {
            return nil
        }
        let working = normalizedForParsing(url)
        let actionPart = rawActionPart(of: working)
        return actionPart.isEmpty ? nil : actionPart
    }

    public static func parse(_ url: URL) throws -> IntermOpenRequest {
        guard let scheme = url.scheme, scheme.caseInsensitiveCompare(IntermIdentity.urlScheme) == .orderedSame else {
            throw ParseFailure.notIntermScheme(url.scheme ?? "")
        }

        let working = normalizedForParsing(url)
        // `interm://open` 是标准形态；`interm:open`（无 host）也接受，避免脚本手写时踩坑。
        let actionPart = rawActionPart(of: working)
        guard actionPart.caseInsensitiveCompare(action) == .orderedSame else {
            throw ParseFailure.unsupportedAction(actionPart)
        }

        let components = URLComponents(url: working, resolvingAgainstBaseURL: false)
        let rawPath = components?.queryItems?.first(where: { $0.name == "path" })?.value
        guard let rawPath, !rawPath.isEmpty else {
            throw ParseFailure.missingPath
        }
        let directory = try parsePathValue(rawPath, isDirectory: true)

        let terminal = components?.queryItems?.first(where: { $0.name == "terminal" })?.value
        return IntermOpenRequest(
            directory: directory,
            terminalID: (terminal?.isEmpty ?? true) ? nil : terminal
        )
    }

    public static func parseShowPath(_ url: URL) throws -> IntermShowPathRequest {
        guard let scheme = url.scheme, scheme.caseInsensitiveCompare(IntermIdentity.urlScheme) == .orderedSame else {
            throw ParseFailure.notIntermScheme(url.scheme ?? "")
        }

        let working = normalizedForParsing(url)
        let actionPart = rawActionPart(of: working)
        guard actionPart.caseInsensitiveCompare(showPathAction) == .orderedSame else {
            throw ParseFailure.unsupportedAction(actionPart)
        }

        let components = URLComponents(url: working, resolvingAgainstBaseURL: false)
        let rawPaths = (components?.queryItems ?? [])
            .filter { $0.name == "path" }
            .compactMap(\.value)
            .filter { !$0.isEmpty }
        guard !rawPaths.isEmpty else {
            throw ParseFailure.missingPath
        }
        let paths = try rawPaths.map { try parsePathValue($0, isDirectory: false) }
        return IntermShowPathRequest(paths: paths)
    }

    // MARK: - Helpers

    /// `interm:open?path=…` 这种省略 `//` 的写法，不同 Foundation 版本解析结果不一致：
    /// macOS 27 把它放进 path，macOS 15 则当成 opaque 部分（host 和 path 都为空）。
    /// 统一补成标准形态再解析，行为与系统版本无关。
    private static func normalizedForParsing(_ url: URL) -> URL {
        let absolute = url.absoluteString
        if (url.host ?? "").isEmpty, absolute.lowercased().hasPrefix("interm:") {
            var rest = String(absolute.dropFirst("interm:".count))
            while rest.hasPrefix("/") {
                rest.removeFirst()
            }
            if !rest.isEmpty, let normalized = URL(string: "interm://\(rest)") {
                return normalized
            }
        }
        return url
    }

    private static func rawActionPart(of working: URL) -> String {
        let host = (working.host ?? "").lowercased()
        return host.isEmpty ? working.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : host
    }

    private static func parsePathValue(_ rawPath: String, isDirectory: Bool) throws -> URL {
        guard !rawPath.contains("\0") else {
            throw ParseFailure.invalidPath(rawPath)
        }
        if rawPath.hasPrefix("file://") {
            guard let fileURL = URL(string: rawPath), fileURL.isFileURL else {
                throw ParseFailure.invalidPath(rawPath)
            }
            return fileURL
        } else if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath, isDirectory: isDirectory)
        } else {
            throw ParseFailure.invalidPath(rawPath)
        }
    }
}
