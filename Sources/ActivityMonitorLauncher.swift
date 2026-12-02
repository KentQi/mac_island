import AppKit
import ApplicationServices

/// 打开「活动监视器」并切到对应标签页。
///
/// 活动监视器既没有 URL scheme，也不会把当前标签页写进偏好，
/// 因此切页只能用辅助功能按标题去按它工具栏上的标签按钮。
/// 未授权辅助功能时仍然把活动监视器打开，只是标签页由用户自己选。
@MainActor
enum ActivityMonitorLauncher {

    enum Tab: Sendable {
        case cpu
        case memory

        /// 工具栏标签的标题，跟随系统语言。
        var buttonTitles: [String] {
            switch self {
            case .cpu: return ["CPU"]
            case .memory: return ["内存", "Memory"]
            }
        }
    }

    private static let bundleIdentifier = "com.apple.ActivityMonitor"
    private static let appURL = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
    private static let promptShownKey = "activityMonitorAccessibilityPromptShown"

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// 打开系统设置的辅助功能页，方便手动授权。
    static func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    /// - Parameter tab: 要打开的标签页。
    static func open(_ tab: Tab) {
        requestAccessibilityIfNeeded()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, _ in
            guard let app else { return }
            Task { @MainActor in
                await selectTab(in: app.processIdentifier, tab: tab)
            }
        }
    }

    /// 活动监视器启动需要一点时间，轮询等它的窗口与工具栏就绪。
    private static func selectTab(in pid: pid_t, tab: Tab) async {
        for _ in 0..<24 {
            if pressTab(in: pid, tab: tab) { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private static func pressTab(in pid: pid_t, tab: Tab) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let app = AXUIElementCreateApplication(pid)
        guard let windows = children(of: app, attribute: kAXWindowsAttribute) else { return false }

        for window in windows {
            guard let button = findButton(titled: tab.buttonTitles, in: window) else { continue }
            return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        }
        return false
    }

    /// 工具栏标签是分段控件，角色是单选按钮；英文界面里内存页叫 Memory。
    private static func findButton(titled titles: [String], in root: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var inspected = 0

        while !queue.isEmpty, inspected < 500 {
            let element = queue.removeFirst()
            inspected += 1

            if let role = stringAttribute(kAXRoleAttribute, of: element),
               role == kAXRadioButtonRole as String || role == kAXButtonRole as String {
                let title = stringAttribute(kAXTitleAttribute, of: element)
                    ?? stringAttribute(kAXDescriptionAttribute, of: element)
                if let title, titles.contains(title) { return element }
            }

            if let children = children(of: element, attribute: kAXChildrenAttribute) {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func children(of element: AXUIElement, attribute: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? [AXUIElement]
    }

    /// 只提示一次并持久化；反复点击不再重复弹系统授权框。
    /// 未授权时仍会打开活动监视器，标签页由用户自己选。
    private static func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: promptShownKey) else { return }
        defaults.set(true, forKey: promptShownKey)

        // 键名用字面量：kAXTrustedCheckOptionPrompt 是全局 var，Swift 6 下不是并发安全的。
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
