import AppKit

/// 打开「活动监视器」并切到对应标签页。
///
/// 活动监视器没有 URL scheme，但会把当前标签页保存在自己的
/// `SelectedTab` 偏好里；写入后再启动即可，无需辅助功能权限。
@MainActor
enum ActivityMonitorLauncher {

    enum Tab: Sendable {
        case cpu
        case memory

        /// 活动监视器的标签顺序：CPU = 0，内存 = 1。
        var selectedTabIndex: Int {
            switch self {
            case .cpu: return 0
            case .memory: return 1
            }
        }
    }

    private static let bundleIdentifier = "com.apple.ActivityMonitor"
    private static let appURL = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")

    static func open(_ tab: Tab) {
        Task { @MainActor in
            await terminateIfRunning()
            setSelectedTab(tab.selectedTabIndex)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        }
    }

    /// 活动监视器只在启动时读取 SelectedTab；先退出旧实例，再写偏好并重新启动。
    private static func terminateIfRunning() async {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        guard !apps.isEmpty else { return }

        apps.forEach { $0.terminate() }
        for _ in 0..<30 {
            if apps.allSatisfy({ $0.isTerminated }) { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        apps.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        for _ in 0..<10 {
            if apps.allSatisfy({ $0.isTerminated }) { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static func setSelectedTab(_ index: Int) {
        let domain = bundleIdentifier as CFString
        CFPreferencesSetAppValue("SelectedTab" as CFString, index as CFNumber, domain)
        CFPreferencesAppSynchronize(domain)
    }
}
