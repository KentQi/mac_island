import Combine
import Foundation

enum DisplayStyle: String, CaseIterable, Identifiable {
    case auto
    case system
    case music

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动"
        case .system: return "系统监测"
        case .music: return "音乐显示"
        }
    }

    var menuTitle: String {
        switch self {
        case .auto: return "自动（歌曲优先）"
        case .system: return "锁定系统监测"
        case .music: return "锁定音乐显示"
        }
    }

    var detail: String {
        switch self {
        case .auto: return "播放音乐时显示歌曲与歌词，否则显示 CPU / 内存。"
        case .system: return "始终显示 CPU / 内存，不被音乐播放打断。"
        case .music: return "始终显示歌曲与歌词；没有播放时显示待机状态。"
        }
    }
}

enum RefreshInterval {
    static let options: [TimeInterval] = [0.5, 1.0, 2.0, 5.0]
    static let defaultValue: TimeInterval = 1.0

    static func normalized(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return defaultValue }
        return options.first { abs($0 - value) < 0.001 } ?? defaultValue
    }

    static func label(for value: TimeInterval) -> String {
        value == 0.5 ? "0.5 秒" : "\(Int(value)) 秒"
    }
}

@MainActor
final class AppSettings: ObservableObject {

    @Published var styleMode: DisplayStyle {
        didSet { defaults.set(styleMode.rawValue, forKey: Keys.styleMode) }
    }

    @Published var presentationStyle: PresentationStyle {
        didSet { defaults.set(presentationStyle.rawValue, forKey: Keys.presentationStyle) }
    }

    @Published var hoverExpandEnabled: Bool {
        didSet { defaults.set(hoverExpandEnabled, forKey: Keys.hoverExpand) }
    }

    @Published var bluetoothBannerEnabled: Bool {
        didSet { defaults.set(bluetoothBannerEnabled, forKey: Keys.bluetoothBanner) }
    }

    @Published var lyricsEnabled: Bool {
        didSet { defaults.set(lyricsEnabled, forKey: Keys.lyrics) }
    }

    @Published var refreshInterval: Double {
        didSet { defaults.set(refreshInterval, forKey: Keys.refreshInterval) }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let styleMode = "styleMode"
        static let presentationStyle = "presentationStyle"
        static let hoverExpand = "hoverExpandEnabled"
        static let bluetoothBanner = "bluetoothBannerEnabled"
        static let lyrics = "lyricsEnabled"
        static let refreshInterval = "refreshInterval"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        styleMode = DisplayStyle(rawValue: defaults.string(forKey: Keys.styleMode) ?? "") ?? .auto
        presentationStyle = PresentationStyle(
            rawValue: defaults.string(forKey: Keys.presentationStyle) ?? ""
        ) ?? .floating
        hoverExpandEnabled = defaults.object(forKey: Keys.hoverExpand) as? Bool ?? true
        bluetoothBannerEnabled = defaults.object(forKey: Keys.bluetoothBanner) as? Bool ?? true
        lyricsEnabled = defaults.object(forKey: Keys.lyrics) as? Bool ?? false
        refreshInterval = RefreshInterval.normalized(
            defaults.double(forKey: Keys.refreshInterval)
        )
    }
}
