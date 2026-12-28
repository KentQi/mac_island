import AppKit
import Combine
import SwiftUI

@MainActor
final class IslandController {

    let settings: AppSettings
    let monitor: StatsMonitor
    let nowPlaying: NowPlayingService
    let bluetooth: BluetoothMonitor
    let power: PowerMonitor
    let network: NetworkMonitor
    let viewModel: IslandViewModel

    /// 由 AppDelegate 注入，用于打开设置窗口。
    var onOpenSettings: (() -> Void)?

    private let ui = WingUIState()
    private let panel: IslandPanel

    private var currentScreen: NSScreen
    private var currentScreenID: CGDirectDisplayID?
    private var geometry: IslandGeometry
    private var rightClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var keyDownMonitor: Any?
    /// 状态栏按钮的屏幕矩形：展开期间点击这里交给按钮动作，其他位置点击即收起。
    private var statusItemAnchor: NSRect?
    private var hoverTimer: Timer?
    private var pendingMouseUpTimer: Timer?
    private var contextMenuDepth = 0
    private var pendingRecompute = false
    private var isApplyingMode = false
    private var expansionGeneration: UInt64 = 0
    private var hoverHysteresis = HoverHysteresis()
    private var appliedPresentationStyle: PresentationStyle?
    /// 用户是否主动隐藏了应用；与 panel 是否可见解耦（嵌入形态下 panel 平时就是隐藏的）。
    private(set) var isUserHidden = false
    private var cancellables = Set<AnyCancellable>()

    private var collapseWorkItem: DispatchWorkItem?

    /// 屏幕由 AppDelegate 在确认存在后传入，避免无屏启动时崩溃。
    init(settings: AppSettings, screen: NSScreen) {
        currentScreen = screen
        currentScreenID = ScreenGeometry.screenID(screen)
        self.settings = settings
        appliedPresentationStyle = settings.presentationStyle
        geometry = IslandGeometry.current(for: screen)

        let monitor = StatsMonitor()
        self.monitor = monitor
        nowPlaying = NowPlayingService()
        bluetooth = BluetoothMonitor()
        power = PowerMonitor()
        network = NetworkMonitor()
        viewModel = IslandViewModel()
        viewModel.cameraGap = geometry.cameraGap
        viewModel.barHeight = geometry.barHeight
        viewModel.screenWidth = screen.frame.width
        viewModel.hasCameraHousing = ScreenGeometry.hasCameraHousing(screen)

        let initial = IslandLayout.dimensions(
            mode: .system,
            expanded: false,
            cameraGap: geometry.cameraGap,
            barHeight: geometry.barHeight,
            maxWidth: geometry.maximumIslandWidth
        )
        let panel = IslandPanel(size: CGSize(width: initial.width, height: initial.height))
        self.panel = panel

        let hosting = IslandHostingView(
            rootView: UnifiedIslandView(
                model: viewModel,
                monitor: monitor,
                nowPlaying: nowPlaying
            )
        )
        hosting.frame = NSRect(origin: .zero, size: CGSize(width: initial.width, height: initial.height))
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        panel.contentView = hosting
        hosting.hitTestPredicate = { [weak self] point in
            guard let self else { return false }
            return self.interactionContains(point)
        }

        ui.onExpansionChanged = { [weak self] expanded in
            guard let self, !self.isApplyingMode else { return }
            if expanded {
                self.beginExpansion()
            } else {
                self.beginCollapse()
            }
        }

        bindServices()
        applySettings()
        observeSettings()

        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            // 菜单本身也会产生右键事件，避免嵌套弹出。
            guard self.contextMenuDepth == 0 else { return nil }

            // 只有点在当前可见的岛身范围内才弹菜单，窗口的透明边距不响应。
            guard self.interactionContains(NSEvent.mouseLocation) else { return event }

            self.presentContextMenu()
            return nil
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53,
                  self.settings.presentationStyle == .statusItem,
                  self.ui.isExpanded else { return event }
            self.ui.collapseForUser()
            return nil
        }

        layout()
    }

    // MARK: - Bindings

    private func bindServices() {
        nowPlaying.$state
            .sink { [weak self] state in
                guard let self else { return }
                self.viewModel.nowPlaying = state
                self.recomputeMode()
            }
            .store(in: &cancellables)

        nowPlaying.$lyricText
            .sink { [weak self] text in
                self?.viewModel.lyricText = text
            }
            .store(in: &cancellables)

        bluetooth.$banner
            .sink { [weak self] banner in
                guard let self else { return }
                self.viewModel.bluetoothBanner = self.settings.bluetoothBannerEnabled ? banner : nil
                self.recomputeMode()
            }
            .store(in: &cancellables)

        power.$banner
            .sink { [weak self] banner in
                guard let self else { return }
                self.viewModel.powerBanner = banner
                self.recomputeMode()
            }
            .store(in: &cancellables)

        network.$banner
            .sink { [weak self] banner in
                guard let self else { return }
                self.viewModel.networkBanner = banner
                self.recomputeMode()
            }
            .store(in: &cancellables)
    }

    private func applySettings() {
        monitor.setUpdateInterval(settings.refreshInterval)
        nowPlaying.isLyricsEnabled = settings.lyricsEnabled
        // 蓝牙开关同时控制本地监测：关闭时不再枚举已配对设备（加固报告 M2）。
        if settings.bluetoothBannerEnabled {
            bluetooth.start()
            viewModel.bluetoothBanner = bluetooth.banner
        } else {
            bluetooth.stop()
            viewModel.bluetoothBanner = nil
        }
    }

    private func observeSettings() {
        settings.$styleMode
            .sink { [weak self] style in
                self?.recomputeMode(styleMode: style)
            }
            .store(in: &cancellables)

        settings.$presentationStyle
            .sink { [weak self] style in
                self?.applyPresentationStyle(style)
            }
            .store(in: &cancellables)

        settings.$hoverExpandEnabled
            .sink { [weak self] enabled in
                guard let self, self.settings.presentationStyle == .floating, !enabled else { return }
                self.hoverHysteresis.reset()
                self.ui.setHovering(false)
            }
            .store(in: &cancellables)

        settings.$bluetoothBannerEnabled
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    self.bluetooth.start()
                    self.viewModel.bluetoothBanner = self.bluetooth.banner
                } else {
                    self.bluetooth.stop()
                    self.viewModel.bluetoothBanner = nil
                }
                self.recomputeMode()
            }
            .store(in: &cancellables)

        settings.$lyricsEnabled
            .sink { [weak self] enabled in
                guard let self else { return }
                self.nowPlaying.isLyricsEnabled = enabled
            }
            .store(in: &cancellables)

        settings.$refreshInterval
            .sink { [weak self] interval in
                self?.monitor.setUpdateInterval(interval)
            }
            .store(in: &cancellables)
    }

    // MARK: - Mode

    private func recomputeMode(styleMode: DisplayStyle? = nil) {
        guard !isApplyingMode else { return }

        // 右键菜单是模态的，期间只记下待重算，菜单关闭后再统一处理。
        if contextMenuDepth > 0 {
            pendingRecompute = true
            return
        }
        // 拖动进度条或按住控制时不要切换模式，等鼠标释放后再处理。
        if NSEvent.pressedMouseButtons != 0 {
            pendingRecompute = true
            startPendingMouseUpPolling()
            return
        }

        let style: StyleChoice
        switch styleMode ?? settings.styleMode {
        case .auto: style = .auto
        case .system: style = .system
        case .music: style = .music
        }

        let next = ModeResolver.resolve(
            ModeResolver.Input(
                style: style,
                bluetoothStartedAt: settings.bluetoothBannerEnabled ? viewModel.bluetoothBanner?.startedAt : nil,
                powerStartedAt: viewModel.powerBanner?.startedAt,
                networkStartedAt: viewModel.networkBanner?.startedAt,
                hasTrack: viewModel.nowPlaying.hasTrack,
                isPlaying: viewModel.nowPlaying.isPlaying,
                currentMode: viewModel.mode,
                isExpanded: ui.isExpanded
            )
        )

        guard next != viewModel.mode else { return }

        isApplyingMode = true
        ui.resetInteraction()
        viewModel.mode = next
        isApplyingMode = false

        layout()
        applySettledPresentation()
    }

    // MARK: - Visibility

    func show() {
        isUserHidden = false
        switch settings.presentationStyle {
        case .floating:
            layout()
            presentPanel()
            startHoverTracking()
        case .statusItem:
            stopHoverTracking()
            stopOutsideClickMonitor()
            panel.ignoresMouseEvents = false
            panel.orderOut(nil)
        }
    }

    func hide() {
        isUserHidden = true
        stopHoverTracking()
        stopPendingMouseUpPolling()
        stopOutsideClickMonitor()
        cancelScheduledCollapse()
        hoverHysteresis.reset()
        expansionGeneration &+= 1
        isApplyingMode = true
        ui.resetInteraction()
        isApplyingMode = false
        viewModel.showDetails = false
        viewModel.zoomProgress = 0
        viewModel.isExpansionSettled = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = false
        panel.orderOut(nil)
    }

    func toggleVisibility() {
        if isVisible { hide() } else { show() }
    }

    var isVisible: Bool { !isUserHidden }

    /// 形态切换：先安全收起，再只显示当前形态对应的宿主；监测与播放服务不重启。
    func applyPresentationStyle(_ style: PresentationStyle? = nil) {
        // 用户显式切换形态时恢复显示，避免隐藏状态下切换看起来“没有变化”。
        isUserHidden = false
        panel.ignoresMouseEvents = false
        cancelScheduledCollapse()
        stopOutsideClickMonitor()
        expansionGeneration &+= 1
        hoverHysteresis.reset()
        isApplyingMode = true
        ui.resetInteraction()
        isApplyingMode = false
        viewModel.showDetails = false
        viewModel.zoomProgress = 0
        viewModel.isExpansionSettled = false
        panel.backgroundColor = .clear

        // @Published 在 willSet 阶段发通知，回调里读属性仍是旧值；必须用传入的新值。
        let target = style ?? settings.presentationStyle
        let changed = appliedPresentationStyle != target
        appliedPresentationStyle = target
        if changed {
            // 形态切换时跟随鼠标所在屏幕，避免岛出现在另一块显示器上。
            alignToScreenUnderMouse()
        }

        switch target {
        case .floating:
            guard !isUserHidden else {
                panel.orderOut(nil)
                return
            }
            layout()
            presentPanel()
            startHoverTracking()
        case .statusItem:
            stopHoverTracking()
            panel.orderOut(nil)
        }
    }

    /// 切换形态时以鼠标所在屏幕为准；没有鼠标屏幕时回退到主屏。
    private func alignToScreenUnderMouse() {
        guard let screen = ScreenGeometry.screenUnderMouse() ?? NSScreen.screens.first else { return }
        guard ScreenGeometry.screenID(screen) != currentScreenID else { return }
        currentScreen = screen
        currentScreenID = ScreenGeometry.screenID(screen)
        applyGeometry(for: screen)
    }

    /// 嵌入形态点击状态栏内容：展开/收起同一个弹窗。
    func statusItemClicked(on screen: NSScreen?, anchor: NSRect? = nil) {
        guard settings.presentationStyle == .statusItem else { return }
        if pendingRecompute, NSEvent.pressedMouseButtons == 0 {
            pendingRecompute = false
            recomputeMode()
        }
        if isUserHidden {
            isUserHidden = false
        }
        if ui.isExpanded {
            statusItemAnchor = nil
            ui.collapseForUser()
            return
        }
        guard viewModel.mode == .system || viewModel.mode == .music else { return }

        let targetScreen = ScreenGeometry.screenUnderMouse() ?? screen
        if let targetScreen, ScreenGeometry.screenID(targetScreen) != currentScreenID {
            currentScreen = targetScreen
            currentScreenID = ScreenGeometry.screenID(targetScreen)
            applyGeometry(for: targetScreen)
        }
        cancelScheduledCollapse()
        if !panel.isVisible {
            layout()
            presentPanel()
        }
        if viewModel.showDetails {
            cancelScheduledCollapse()
        }
        if !nowPlaying.state.hasTrack {
            nowPlaying.refreshNow()
        }
        statusItemAnchor = anchor
        startOutsideClickMonitor()
        ui.expandForUser()
        startHoverTracking()
        panel.makeKeyAndOrderFront(nil)
    }

    private func startOutsideClickMonitor() {
        guard globalClickMonitor == nil, localClickMonitor == nil else { return }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor in
                self?.handleOutsideClick(at: point)
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleLocalClick(event)
            }
            return event
        }
    }

    private func stopOutsideClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        globalClickMonitor = nil
        localClickMonitor = nil
        statusItemAnchor = nil
    }

    private func handleOutsideClick(at point: NSPoint) {
        guard settings.presentationStyle == .statusItem, ui.isExpanded else { return }
        if let anchor = statusItemAnchor, anchor.contains(point) { return }
        let target = geometry.interactionFrame(mode: viewModel.mode, expanded: true)
        let radius = geometry.interactionRadius(mode: viewModel.mode, expanded: true)
        if IslandFrameMath.roundedContains(target, radius: radius, point: point) { return }
        ui.collapseForUser()
    }

    private func handleLocalClick(_ event: NSEvent) {
        guard settings.presentationStyle == .statusItem, ui.isExpanded else { return }
        if event.window === panel {
            if !interactionContains(NSEvent.mouseLocation) {
                ui.collapseForUser()
            }
            return
        }
        // 状态栏按钮本身的点击交给按钮动作，避免同一次点击先收起再展开；
        // 点击其他菜单栏图标则正常收起。
        if let window = event.window, window.level.rawValue >= NSWindow.Level.statusBar.rawValue,
           let anchor = statusItemAnchor, anchor.contains(NSEvent.mouseLocation) {
            return
        }
        ui.collapseForUser()
    }

    func refreshNow() {
        monitor.refreshNow()
    }

    func setUpdateInterval(_ interval: TimeInterval) {
        monitor.setUpdateInterval(interval)
    }

    // MARK: - Screen handling

    func moveToScreenUnderMouse() {
        guard settings.presentationStyle == .floating else { return }
        guard let screen = ScreenGeometry.screenUnderMouse() else { return }
        cancelScheduledCollapse()
        currentScreen = screen
        currentScreenID = ScreenGeometry.screenID(screen)
        applyGeometry(for: screen)
        isApplyingMode = true
        ui.resetInteraction()
        isApplyingMode = false
        viewModel.showDetails = false
        viewModel.zoomProgress = 0
        recomputeMode()
        layout()
        show()
    }

    func refreshScreens() {
        cancelScheduledCollapse()
        isApplyingMode = true
        ui.resetInteraction()
        isApplyingMode = false
        viewModel.showDetails = false
        viewModel.zoomProgress = 0

        if let screen = ScreenGeometry.screen(withID: currentScreenID) {
            currentScreen = screen
        } else if let fallback = NSScreen.main ?? NSScreen.screens.first {
            currentScreen = fallback
            currentScreenID = ScreenGeometry.screenID(fallback)
        }
        applyGeometry(for: currentScreen)
        layout()
        applySettledPresentation()
    }

    private func applyGeometry(for screen: NSScreen) {
        let next = IslandGeometry.current(for: screen)
        geometry = next
        viewModel.cameraGap = next.cameraGap
        viewModel.barHeight = next.barHeight
        viewModel.screenWidth = screen.frame.width
        viewModel.hasCameraHousing = ScreenGeometry.hasCameraHousing(screen)
    }

    // MARK: - Hover tracking

    private func startPendingMouseUpPolling() {
        guard pendingMouseUpTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard NSEvent.pressedMouseButtons == 0 else { return }
                self.stopPendingMouseUpPolling()
                guard self.pendingRecompute else { return }
                self.pendingRecompute = false
                self.recomputeMode()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingMouseUpTimer = timer
    }

    private func stopPendingMouseUpPolling() {
        pendingMouseUpTimer?.invalidate()
        pendingMouseUpTimer = nil
    }

    private func startHoverTracking() {
        guard hoverTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            // 定时器注册在 RunLoop.main 上，闭包在非隔离上下文，这里明确回到主 actor。
            MainActor.assumeIsolated {
                self?.pollHover()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
        pollHover()
    }

    private func stopHoverTracking() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    /// 命中与悬停都以「屏幕上实际可见的形态」为准：收起动画进行中仍按胶囊计算，
    /// 避免指针在可见胶囊上却因 isExpanded 已翻转而丢失点击/悬停。
    private var isVisuallyExpanded: Bool {
        ui.isExpanded || viewModel.showDetails
    }

    private func interactionContains(_ point: NSPoint) -> Bool {
        let expanded = isVisuallyExpanded
        let frame = geometry.interactionFrame(
            mode: viewModel.mode,
            expanded: expanded
        )
        let radius = geometry.interactionRadius(
            mode: viewModel.mode,
            expanded: expanded
        )
        return IslandFrameMath.roundedContains(frame, radius: radius, point: point)
    }

    private func pollHover() {
        guard contextMenuDepth == 0 else { return }

        let mouse = NSEvent.mouseLocation
        let buttonsDown = NSEvent.pressedMouseButtons != 0

        // 临时提示分支也要在松开鼠标后补做被推迟的模式切换，否则提示消失后会留下空壳。
        defer {
            if !buttonsDown, pendingRecompute {
                pendingRecompute = false
                recomputeMode()
            }
        }

        // 拖动进度条/按住控制时不要切换窗口的鼠标穿透状态，否则会丢失 mouse-up。
        if !buttonsDown {
            panel.ignoresMouseEvents = !interactionContains(mouse)
        }

        if settings.presentationStyle == .statusItem {
            // 嵌入形态只同步鼠标穿透，不用悬停触发自动展开。
            return
        }

        guard PresentationPolicy.allowsHoverExpansion(
            style: settings.presentationStyle,
            hoverEnabled: settings.hoverExpandEnabled
        ) else {
            hoverHysteresis.reset()
            ui.setHovering(false)
            return
        }

        switch viewModel.mode {
        case .bluetooth, .power, .network:
            ui.setHovering(false)
            return
        case .system, .music:
            break
        }

        // 拖动进度条或按住控制按钮时不要因为指针短暂离开而收起。
        if ui.isExpanded, buttonsDown {
            return
        }

        let compact = geometry.interactionFrame(mode: viewModel.mode, expanded: false)
        let compactRadius = geometry.interactionRadius(mode: viewModel.mode, expanded: false)
        let expanded = geometry.interactionFrame(mode: viewModel.mode, expanded: true)
        let expandedRadius = geometry.interactionRadius(mode: viewModel.mode, expanded: true)
        let shouldHover = hoverHysteresis.shouldHover(
            isExpanded: ui.isExpanded,
            pointerInCompact: IslandFrameMath.roundedContains(
                compact,
                radius: compactRadius,
                point: mouse
            ),
            pointerInExpanded: IslandFrameMath.roundedContains(
                expanded,
                radius: expandedRadius,
                point: mouse
            ),
            now: ProcessInfo.processInfo.systemUptime
        )
        ui.setHovering(shouldHover)
    }

    // MARK: - Context menu

    private func presentContextMenu() {
        let menu = NSMenu()

        let styleItem = NSMenuItem(title: "锁定样式", action: nil, keyEquivalent: "")
        styleItem.submenu = makeStyleMenu()
        menu.addItem(styleItem)

        let presentationItem = NSMenuItem(title: "显示形态", action: nil, keyEquivalent: "")
        presentationItem.submenu = makePresentationMenu()
        menu.addItem(presentationItem)

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(contextOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let refresh = NSMenuItem(
            title: "立即刷新",
            action: #selector(contextRefresh),
            keyEquivalent: ""
        )
        refresh.target = self
        menu.addItem(refresh)

        if settings.presentationStyle == .floating {
            let hideItem = NSMenuItem(
                title: "隐藏 Mac Island",
                action: #selector(contextHide),
                keyEquivalent: ""
            )
            hideItem.target = self
            menu.addItem(hideItem)
        }

        let issues = DiagnosticCenter.shared.issues
        if !issues.isEmpty {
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

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "退出 Mac Island",
            action: #selector(contextQuit),
            keyEquivalent: ""
        )
        quit.target = self
        menu.addItem(quit)

        guard let contentView = panel.contentView else { return }
        let mouse = NSEvent.mouseLocation
        let desired = NSPoint(x: mouse.x + 6, y: mouse.y - 62)
        let windowPoint = panel.convertPoint(fromScreen: desired)
        let anchor = contentView.convert(windowPoint, from: nil)

        contextMenuDepth += 1
        menu.popUp(positioning: nil, at: anchor, in: contentView)
        contextMenuDepth -= 1

        if pendingRecompute {
            pendingRecompute = false
            recomputeMode()
        } else {
            // 菜单关闭后不要强制复位展开状态：指针可能仍停在胶囊上，交给悬停轮询判定。
            recomputeMode()
        }
    }

    private func makeStyleMenu() -> NSMenu {
        let menu = NSMenu()
        for style in DisplayStyle.allCases {
            let item = NSMenuItem(
                title: style.menuTitle,
                action: #selector(selectStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.styleMode == style ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard
            let raw = sender.representedObject as? String,
            let style = DisplayStyle(rawValue: raw)
        else { return }
        settings.styleMode = style
    }

    private func makePresentationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for style in PresentationStyle.allCases {
            let item = NSMenuItem(
                title: style.title,
                action: #selector(selectPresentation(_:)),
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

    @objc private func selectPresentation(_ sender: NSMenuItem) {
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

    @objc private func contextOpenSettings() {
        DispatchQueue.main.async { [weak self] in
            self?.onOpenSettings?()
        }
    }

    @objc private func contextRefresh() {
        monitor.refreshNow()
    }

    @objc private func contextHide() {
        hide()
    }

    @objc private func contextQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Layout

    private func presentPanel() {
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
    }

    private func applySettledPresentation() {
        let shouldShow = PresentationPolicy.showsIslandPanel(
            style: settings.presentationStyle,
            userHidden: isUserHidden,
            expanded: false
        )
        if shouldShow {
            presentPanel()
        } else {
            if settings.presentationStyle == .statusItem {
                stopHoverTracking()
                stopOutsideClickMonitor()
            }
            panel.ignoresMouseEvents = false
            panel.orderOut(nil)
        }
    }

    private func layout() {
        cancelScheduledCollapse()
        hoverHysteresis.reset()
        expansionGeneration &+= 1
        viewModel.showDetails = false
        viewModel.zoomProgress = 0
        viewModel.isExpansionSettled = false
        panel.backgroundColor = .clear

        let target = geometry.frame(
            mode: viewModel.mode,
            expanded: false
        )
        panel.setFrame(target, display: true)
    }

    // MARK: - Zoom animation

    private func beginExpansion() {
        guard panel.isVisible else { return }
        guard viewModel.mode == .system || viewModel.mode == .music else { return }

        cancelScheduledCollapse()
        expansionGeneration &+= 1
        let generation = expansionGeneration
        if !nowPlaying.state.hasTrack {
            nowPlaying.refreshNow()
        }
        panel.ignoresMouseEvents = false
        viewModel.isExpansionSettled = false

        let target = geometry.containerFrame(mode: viewModel.mode)

        // 窗口先覆盖悬浮间隙与阴影，可见岛体再由 zoomProgress 在窗内形变。
        panel.backgroundColor = .clear
        panel.setFrame(target, display: true)
        viewModel.showDetails = true

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            viewModel.zoomProgress = 1
            viewModel.isExpansionSettled = true
        } else {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                viewModel.zoomProgress = 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self,
                      self.expansionGeneration == generation,
                      self.ui.isExpanded else { return }
                self.viewModel.isExpansionSettled = true
            }
        }
    }

    private func beginCollapse() {
        guard panel.isVisible else { return }
        guard viewModel.mode == .system || viewModel.mode == .music else { return }

        cancelScheduledCollapse()
        expansionGeneration &+= 1
        panel.backgroundColor = .clear

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            viewModel.zoomProgress = 0
        } else {
            withAnimation(.easeOut(duration: 0.28)) {
                viewModel.zoomProgress = 0
            }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.ui.isExpanded else { return }

            self.viewModel.zoomProgress = 0
            self.viewModel.showDetails = false
            self.viewModel.isExpansionSettled = false

            if self.settings.presentationStyle == .statusItem {
                self.panel.ignoresMouseEvents = false
                self.stopHoverTracking()
                self.panel.orderOut(nil)
                self.stopOutsideClickMonitor()
            } else {
                let target = self.geometry.frame(
                    mode: self.viewModel.mode,
                    expanded: false
                )
                self.panel.setFrame(target, display: true)
            }
            self.recomputeMode()
        }

        collapseWorkItem = work
        let cleanupDelay = reduceMotion ? 0 : 0.30
        DispatchQueue.main.asyncAfter(deadline: .now() + cleanupDelay, execute: work)
    }

    private func cancelScheduledCollapse() {
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
    }

    // MARK: - Teardown

    /// 退出前的清理：停止悬停轮询、移除右键监听，并取消挂起的塌缩与菜单状态。
    func stop() {
        stopHoverTracking()
        stopPendingMouseUpPolling()
        stopOutsideClickMonitor()
        if let monitor = rightClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        rightClickMonitor = nil
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
        }
        keyDownMonitor = nil
        cancelScheduledCollapse()
        contextMenuDepth = 0
        pendingRecompute = false
        monitor.stop()
        nowPlaying.stop()
        bluetooth.stop()
        power.stop()
        network.stop()
    }
}
