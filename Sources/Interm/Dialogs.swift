import AppKit
import Foundation
import IntermCore

/// 报警窗口。LSUIElement App 默认不激活，弹窗前必须主动抢焦点，否则窗口会躲在后面。
@MainActor
enum Dialogs {
    static func showError(title: String, message: String, settingsHint: Bool = false, onOpenSettings: (() -> Void)? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L10n.tr("好", "OK"))
        if settingsHint {
            alert.addButton(withTitle: L10n.tr("打开设置…", "Open Settings…"))
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                onOpenSettings?()
            }
        } else {
            alert.runModal()
        }
    }

    /// 展示所选文件/目录的绝对路径。路径已在宿主侧同步写入剪贴板，
    /// 这里给出可见结果与复制状态；多选时逐行列出全部路径。
    static func showAbsolutePaths(_ paths: [String], copied: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        if paths.count == 1 {
            alert.messageText = L10n.tr("文件绝对地址", "Absolute Path")
        } else {
            alert.messageText = L10n.tr("\(paths.count) 个项目的绝对地址", "Absolute Paths of \(paths.count) Items")
        }
        let status = copied
            ? L10n.tr("已复制到剪贴板。", "Copied to the clipboard.")
            : L10n.tr("无法写入系统剪贴板。", "Could not write to the system clipboard.")
        alert.informativeText = paths.joined(separator: "\n") + "\n\n" + status
        alert.addButton(withTitle: L10n.tr("好", "OK"))
        alert.runModal()
    }

    enum AutomationDeniedPurpose {
        case openTerminal
        case copyPath
    }

    static func showAutomationDenied(for purpose: AutomationDeniedPurpose = .openTerminal) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("需要「自动化」权限", "Automation permission required")
        switch purpose {
        case .openTerminal:
            alert.informativeText = L10n.tr(
                "Interm 需要读取访达当前窗口的目录，才能在这个目录打开终端。\n请到「系统设置 › 隐私与安全性 › 自动化」里允许 Interm 控制「访达」。\n\n本次会退回到桌面目录。",
                "Interm needs to read the front Finder window to know which folder to open.\nAllow Interm to control Finder in System Settings › Privacy & Security › Automation.\n\nFalling back to the Desktop this time."
            )
        case .copyPath:
            alert.informativeText = L10n.tr(
                "Interm 需要读取访达当前窗口的目录，才能复制这个地址。\n请到「系统设置 › 隐私与安全性 › 自动化」里允许 Interm 控制「访达」。\n\n本次不会复制任何内容。",
                "Interm needs to read the front Finder window to know which folder path to copy.\nAllow Interm to control Finder in System Settings › Privacy & Security › Automation.\n\nNothing was copied this time."
            )
        }
        alert.addButton(withTitle: L10n.tr("打开系统设置", "Open System Settings"))
        alert.addButton(withTitle: L10n.tr("好", "OK"))
        if alert.runModal() == .alertFirstButtonReturn, let url = FinderDirectoryProbe.automationSettingsURL {
            NSWorkspace.shared.open(url)
        }
    }
}
