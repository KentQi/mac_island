import Combine
import Foundation
import IOKit.ps

struct PowerBanner: Identifiable, Equatable {
    let id = UUID()
    let battery: Int?
    let startedAt = Date()
}

@MainActor
final class PowerMonitor: ObservableObject {

    @Published private(set) var banner: PowerBanner?

    private var notificationSource: CFRunLoopSource?
    private var fallbackTimer: Timer?
    private var wasOnAC: Bool?
    private var clearWorkItem: DispatchWorkItem?

    init() {
        wasOnAC = Self.isOnACPower()
        startNotification()
    }

    func stop() {
        if let source = notificationSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            notificationSource = nil
        }
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        clearWorkItem?.cancel()
        clearWorkItem = nil
        banner = nil
        wasOnAC = nil
    }

    private func startNotification() {
        // 用 IOKit 的 limited-power 通知替代 1.4 秒轮询；回调注册在主 runloop 上。
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ rawContext in
            guard let rawContext else { return }
            MainActor.assumeIsolated {
                Unmanaged<PowerMonitor>.fromOpaque(rawContext).takeUnretainedValue().poll()
            }
        }, context)?.takeRetainedValue() else {
            startFallbackPolling()
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        notificationSource = source
    }

    private func startFallbackPolling() {
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func poll() {
        // 读取失败时保持上一次状态，避免把一次 IOKit 抖动当成「拔电/接电」。
        guard let onAC = Self.isOnACPower() else { return }
        if let previous = wasOnAC, onAC, !previous {
            showBanner()
        }
        wasOnAC = onAC
    }

    private func showBanner() {
        clearWorkItem?.cancel()

        let banner = PowerBanner(battery: Self.batteryPercent())
        self.banner = banner

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.banner?.id == banner.id else { return }
            self.banner = nil
        }
        clearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    private static func isOnACPower() -> Bool? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return nil
        }
        guard
            let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        else {
            return nil
        }
        return type == (kIOPSACPowerValue as String)
    }

    private static func batteryPercent() -> Int? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return nil
        }
        guard
            let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else {
            return nil
        }

        for source in sources {
            guard
                let description = IOPSGetPowerSourceDescription(snapshot, source)?
                    .takeUnretainedValue() as? [String: Any]
            else { continue }

            guard
                let current = description[kIOPSCurrentCapacityKey as String] as? Int,
                let maximum = description[kIOPSMaxCapacityKey as String] as? Int,
                maximum > 0
            else { continue }

            let rawPercent = Double(current) / Double(maximum) * 100
            return Int(min(max(rawPercent, 0), 100).rounded())
        }
        return nil
    }
}
