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
    private static var launchTask: Task<Void, Never>?
    private static var requestedTab: Tab?

    static func open(_ tab: Tab) {
        requestedTab = tab
        guard launchTask == nil else { return }

        launchTask = Task { @MainActor in
            while let target = requestedTab {
                requestedTab = nil
                let terminated = await terminateIfRunning()
                // 退出旧实例期间又收到新目标时直接采用最新请求，避免打开过期标签页。
                if requestedTab != nil { continue }
                guard terminated else {
                    DiagnosticCenter.shared.report(
                        DiagnosticIssue(
                            source: .activityMonitor,
                            severity: .warning,
                            message: "无法退出正在运行的活动监视器",
                            recovery: "请手动退出活动监视器后重试。"
                        )
                    )
                    continue
                }

                setSelectedTab(target.selectedTabIndex)
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                do {
                    _ = try await NSWorkspace.shared.openApplication(
                        at: appURL,
                        configuration: configuration
                    )
                    DiagnosticCenter.shared.clear(.activityMonitor)
                } catch {
                    let reason = BoundedText.prefixUTF8(
                        error.localizedDescription,
                        maxBytes: 240
                    )
                    DiagnosticCenter.shared.report(
                        DiagnosticIssue(
                            source: .activityMonitor,
                            severity: .warning,
                            message: "无法启动活动监视器：\(reason)",
                            recovery: "确认系统自带的活动监视器仍位于系统工具文件夹，或手动打开后重试。"
                        )
                    )
                }
            }
            launchTask = nil
        }
    }

    /// 活动监视器只在启动时读取 SelectedTab；先退出旧实例，再写偏好并重新启动。
    private static func terminateIfRunning() async -> Bool {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        guard !apps.isEmpty else { return true }

        apps.forEach { $0.terminate() }
        for _ in 0..<30 {
            if apps.allSatisfy({ $0.isTerminated }) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        apps.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        for _ in 0..<10 {
            if apps.allSatisfy({ $0.isTerminated }) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return apps.allSatisfy({ $0.isTerminated })
    }

    private static func setSelectedTab(_ index: Int) {
        let domain = bundleIdentifier as CFString
        CFPreferencesSetAppValue("SelectedTab" as CFString, index as CFNumber, domain)
        CFPreferencesAppSynchronize(domain)
    }
}
