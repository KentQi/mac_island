import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let settings = AppSettings()
    private var controller: IslandController?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var statusHosting: StatusItemPassthroughHostingView<StatusItemSummaryView>?
    private var settingsWindow: SettingsWindowController?
    private var cancellables = Set<AnyCancellable>()
    private var modeCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let settingsWindow = SettingsWindowController(settings: settings)
        self.settingsWindow = settingsWindow

        ensureController()
        setupStatusItem()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    /// 按需创建 Mac Island 控制器；暂时没有屏幕时保持 nil，等屏幕恢复后再补建。
    private func ensureController() {
        guard controller == nil else { return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        let controller = IslandController(settings: settings, screen: screen)
        self.controller = controller
        controller.onOpenSettings = { [weak self] in
            self?.settingsWindow?.show()
        }
        controller.show()
        applyPresentation()
        observeControllerMode()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        if controller == nil {
            ensureController()
        } else {
            controller?.refreshScreens()
        }
    }

    // MARK: - Status item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Mac Island · CPU / 内存 / 音乐"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusMenu = menu
        statusItem = item

        observePresentation()
        applyPresentation()
    }

    private func observePresentation() {
        settings.$presentationStyle
            .sink { [weak self] style in
                self?.applyPresentation(style)
            }
            .store(in: &cancellables)

        observeControllerMode()
    }

    private func observeControllerMode() {
        guard let controller else { return }
        modeCancellable = controller.viewModel.$mode
            .sink { [weak self] mode in
                self?.resizeStatusItem(for: mode)
                self?.updateStatusButtonAccessibility()
            }

        controller.monitor.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateStatusButtonAccessibility() }
            }
            .store(in: &cancellables)

        controller.nowPlaying.$state
            .sink { [weak self] _ in
                self?.updateStatusButtonAccessibility()
            }
            .store(in: &cancellables)
    }

    /// 按当前形态决定状态项的外观与点击行为：悬浮保留胶囊图标和菜单；
    /// 嵌入换成实时摘要，左键交给控制器展开弹窗，右键仍弹出原菜单。
    private func applyPresentation(_ style: PresentationStyle? = nil) {
        guard let item = statusItem, let button = item.button else { return }

        // @Published 在 willSet 阶段发通知，回调里读属性仍是旧值；必须用传入的新值。
        let target = style ?? settings.presentationStyle

        statusHosting?.removeFromSuperview()
        statusHosting = nil
        button.image = nil
        button.title = ""

        switch target {
        case .floating:
            item.menu = statusMenu
            item.length = NSStatusItem.squareLength
            let image = NSImage(
                systemSymbolName: "capsule.fill",
                accessibilityDescription: "Mac Island"
            ) ?? NSImage(systemSymbolName: "cpu", accessibilityDescription: "Mac Island")
            image?.isTemplate = true
            button.image = image

        case .statusItem:
            item.menu = nil
            guard let controller else { return }
            let width = StatusItemMetrics.width(for: controller.viewModel.mode)
            // 先让状态项占好宽度，再挂内容；否则按钮仍是旧尺寸，内容可能被裁掉。
            item.length = width
            let hosting = StatusItemPassthroughHostingView(
                rootView: StatusItemSummaryView(
                    model: controller.viewModel,
                    monitor: controller.monitor,
                    nowPlaying: controller.nowPlaying
                )
            )
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: NSStatusBar.system.thickness)
            button.addSubview(hosting)
            statusHosting = hosting
        }

        // 状态栏不会自动为自定义子视图重排，强制一次布局与重绘，避免切换后短暂空白/旧图标。
        button.needsLayout = true
        button.needsDisplay = true
        button.window?.layoutIfNeeded()
        button.displayIfNeeded()
        updateStatusButtonAccessibility()
    }

    private func resizeStatusItem(for mode: IslandMode) {
        guard settings.presentationStyle == .statusItem, let item = statusItem else { return }
        let width = StatusItemMetrics.width(for: mode)
        item.length = width
        statusHosting?.frame = NSRect(
            x: 0,
            y: 0,
            width: width,
            height: NSStatusBar.system.thickness
        )
        updateStatusButtonAccessibility()
    }

    private func updateStatusButtonAccessibility() {
        guard let button = statusItem?.button, let controller else { return }
        let state = controller.nowPlaying.state
        let value = StatusSummaryFormatter.text(
            mode: controller.viewModel.mode,
            cpuUsage: controller.monitor.cpuUsage,
            memoryUsage: controller.monitor.memoryUsage,
            trackTitle: state.title,
            isPlaying: state.isPlaying,
            bluetoothName: controller.viewModel.bluetoothBanner?.name,
            networkTitle: controller.viewModel.networkBanner?.title
        )
        button.setAccessibilityElement(true)
        button.setAccessibilityLabel("Mac Island")
        button.setAccessibilityValue(value)
        button.setAccessibilityHelp(
            settings.presentationStyle == .statusItem
                ? "按下展开或收起 Mac Island 面板"
                : "打开 Mac Island 菜单"
        )
    }

    @objc private func statusItemClicked() {
        let isRightClick = NSApp.currentEvent?.type == .rightMouseUp
        if settings.presentationStyle == .statusItem, !isRightClick {
            let button = statusItem?.button
            let anchor = button.flatMap { button in
                button.window.map { window in
                    window.convertToScreen(button.convert(button.bounds, to: nil))
                }
            }
            controller?.statusItemClicked(on: button?.window?.screen, anchor: anchor)
            return
        }
        showStatusMenu()
    }

    private func showStatusMenu() {
        guard let menu = statusMenu, let button = statusItem?.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let controller else { return }
        let monitor = controller.monitor

        menu.removeAllItems()

        let header = NSMenuItem(title: "Mac Island", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let stats = NSMenuItem(
            title: String(
                format: "CPU %.0f%%    ·    内存 %.0f%%",
                monitor.cpuUsage * 100,
                monitor.memoryUsage * 100
            ),
            action: nil,
            keyEquivalent: ""
        )
        stats.isEnabled = false
        menu.addItem(stats)
        menu.addItem(.separator())

        if settings.presentationStyle == .floating {
            let visibility = NSMenuItem(
                title: controller.isVisible ? "隐藏 Mac Island" : "显示 Mac Island",
                action: #selector(toggleVisibility),
                keyEquivalent: ""
            )
            visibility.target = self
            menu.addItem(visibility)
        }

        let styleItem = NSMenuItem(title: "锁定样式", action: nil, keyEquivalent: "")
        styleItem.submenu = makeStyleMenu()
        menu.addItem(styleItem)

        let presentationItem = NSMenuItem(title: "显示形态", action: nil, keyEquivalent: "")
        presentationItem.submenu = makePresentationMenu()
        menu.addItem(presentationItem)

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let refresh = NSMenuItem(title: "刷新频率", action: nil, keyEquivalent: "")
        refresh.submenu = makeRefreshMenu(current: monitor.updateInterval)
        menu.addItem(refresh)

        let move = NSMenuItem(
            title: "移动到鼠标所在屏幕",
            action: #selector(moveToMouseScreen),
            keyEquivalent: ""
        )
        move.target = self
        move.isEnabled = settings.presentationStyle == .floating
        menu.addItem(move)

        appendDiagnostics(to: menu)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 Mac Island", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func appendDiagnostics(to menu: NSMenu) {
        let issues = DiagnosticCenter.shared.issues
        guard !issues.isEmpty else { return }
        menu.addItem(.separator())
        let header = NSMenuItem(title: "运行诊断", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for issue in issues {
            let item = NSMenuItem(
                title: "\(issue.source.title)：\(issue.message)",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            item.toolTip = "\(issue.severity.prefix)：\(issue.recovery)"
            menu.addItem(item)
        }
    }

    private func makeStyleMenu() -> NSMenu {
        let menu = NSMenu()
        guard let settings = controller?.settings else { return menu }

        for style in DisplayStyle.allCases {
            let item = NSMenuItem(
                title: style.menuTitle,
                action: #selector(changeStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.styleMode == style ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func makePresentationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for style in PresentationStyle.allCases {
            let item = NSMenuItem(
                title: style.title,
                action: #selector(changePresentation(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.presentationStyle == style ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let hoverItem = NSMenuItem(
            title: "鼠标悬停时展开",
            action: #selector(toggleHoverExpand),
            keyEquivalent: ""
        )
        hoverItem.target = self
        hoverItem.state = settings.hoverExpandEnabled ? .on : .off
        hoverItem.isEnabled = settings.presentationStyle == .floating
        menu.addItem(hoverItem)
        return menu
    }

    private func makeRefreshMenu(current: TimeInterval) -> NSMenu {
        let menu = NSMenu()
        for interval in RefreshInterval.options {
            let item = NSMenuItem(
                title: RefreshInterval.label(for: interval),
                action: #selector(changeRefreshInterval(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = NSNumber(value: interval)
            item.state = abs(current - interval) < 0.001 ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    // MARK: - Actions

    @objc private func toggleVisibility() {
        controller?.toggleVisibility()
    }

    @objc private func changeStyle(_ sender: NSMenuItem) {
        guard
            let raw = sender.representedObject as? String,
            let style = DisplayStyle(rawValue: raw)
        else { return }
        controller?.settings.styleMode = style
    }

    @objc private func changePresentation(_ sender: NSMenuItem) {
        guard
            let raw = sender.representedObject as? String,
            let style = PresentationStyle(rawValue: raw)
        else { return }
        // 菜单还在跟踪事件，等它关闭后再切换，避免状态项与弹窗更新被菜单阻塞。
        DispatchQueue.main.async { [weak self] in
            self?.settings.presentationStyle = style
        }
    }

    @objc private func toggleHoverExpand() {
        guard settings.presentationStyle == .floating else { return }
        DispatchQueue.main.async { [weak self] in
            self?.settings.hoverExpandEnabled.toggle()
        }
    }

    @objc private func changeRefreshInterval(_ sender: NSMenuItem) {
        guard let interval = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        controller?.settings.refreshInterval = interval
    }

    @objc private func openSettings() {
        settingsWindow?.show()
    }

    @objc private func moveToMouseScreen() {
        controller?.moveToScreenUnderMouse()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
