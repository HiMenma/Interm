import AppKit

/// 剪贴板写入的单一入口，宿主 App 与 FinderSync 扩展共用。
///
/// FinderSync 扩展虽然带 App Sandbox，但读写系统剪贴板不需要额外 entitlement；
/// 复制路径因此不需要绕回宿主 App，避免为了复制一次地址而拉起整个进程。
public enum Clipboard {
    /// 把一段纯文本写入系统剪贴板。返回 `false` 表示写入失败。
    @discardableResult
    public static func copy(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
