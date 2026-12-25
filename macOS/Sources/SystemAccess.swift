import AppKit
import ApplicationServices
import Carbon
import ServiceManagement

enum ClipboardPermission { case systemDefault, ask, allowed, denied, notRequired, unknown }

enum SystemAccess {
    static func clipboardStatus(for board: NSPasteboard = .general) -> ClipboardPermission {
        guard #available(macOS 15.4, *) else { return .notRequired }
        switch board.accessBehavior {
        case .default: return .systemDefault
        case .ask: return .ask
        case .alwaysAllow: return .allowed
        case .alwaysDeny: return .denied
        @unknown default: return .unknown
        }
    }

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
    static var loginStatus: SMAppService.Status { SMAppService.mainApp.status }
    static func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func setLoginEnabled(_ enabled: Bool) throws {
        guard enabled != (loginStatus == .enabled || loginStatus == .requiresApproval) else { return }
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }

    static func promptAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func requestAccessibility() throws { promptAccessibility(); try openPrivacy("Privacy_Accessibility") }

    static func openClipboardSettings() throws {
        if #available(macOS 15.4, *) { try openPrivacy("Privacy_Pasteboard") } else { try openPrivacy(nil) }
    }

    private static func openPrivacy(_ anchor: String?) throws {
        let base = "x-apple.systempreferences:com.apple.preference.security"
        if let anchor, let url = URL(string: base + "?" + anchor), NSWorkspace.shared.open(url) { return }
        guard let home = URL(string: base), NSWorkspace.shared.open(home) else { throw AppError(L("无法打开系统的隐私与安全性设置。")) }
    }

    static var isLoginLaunch: Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent, e.eventID == kAEOpenApplication else { return false }
        return e.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil ||
            e.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
