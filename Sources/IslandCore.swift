import CoreGraphics
import Foundation

// MARK: - CPU

/// 相邻两次 `host_statistics(HOST_CPU_LOAD_INFO)` 采样的累计 tick。
struct CPUTicksSample: Equatable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64
}

enum CPUMath {
    /// 由相邻两次采样计算原始占用率；样本无进展时返回 nil。
    static func rawUsage(previous: CPUTicksSample, current: CPUTicksSample) -> Double? {
        let userDelta = current.user >= previous.user ? current.user - previous.user : 0
        let systemDelta = current.system >= previous.system ? current.system - previous.system : 0
        let niceDelta = current.nice >= previous.nice ? current.nice - previous.nice : 0
        // idle 计数回绕/重置时按 0 处理，避免无符号下溢。
        let idleDelta = current.idle >= previous.idle ? current.idle - previous.idle : 0
        let totalDelta = [userDelta, systemDelta, idleDelta, niceDelta]
            .reduce(0.0) { $0 + Double($1) }
        guard totalDelta > 0 else { return nil }
        return clamped(1.0 - (Double(idleDelta) / totalDelta))
    }

    /// 指数滑动平均；首次采样直接采用原始值。
    static func smoothed(_ previous: Double?, raw: Double, factor: Double) -> Double {
        guard let previous else { return raw }
        return previous * factor + raw * (1 - factor)
    }

    static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

// MARK: - Memory

/// 与内存公式相关的 `vm_statistics64` 页计数（来自 Mach 计数器）。
struct MemoryCounts {
    var internalPages: UInt64
    var purgeablePages: UInt64
    var wiredPages: UInt64
    var compressedPages: UInt64
}

enum MemoryMath {
    /// 与活动监视器口径一致：匿名内存 − 可回收缓存 + 联动内存 + 压缩内存，封顶物理内存。
    static func used(
        counts: MemoryCounts,
        pageSize: UInt64,
        total: UInt64
    ) -> (used: UInt64, usage: Double) {
        // 先按页数相减再乘页大小，避免 internal/purgeable 分别饱和后丢失差值。
        let appPages = counts.internalPages > counts.purgeablePages
            ? counts.internalPages - counts.purgeablePages
            : 0
        let (appBytes, appOverflow) = appPages.multipliedReportingOverflow(by: pageSize)

        let used: UInt64
        if appOverflow || appBytes >= total {
            used = total
        } else {
            var remaining = total - appBytes
            let (wiredBytes, wiredOverflow) = counts.wiredPages.multipliedReportingOverflow(by: pageSize)
            let (compressedBytes, compressedOverflow) = counts.compressedPages
                .multipliedReportingOverflow(by: pageSize)

            if wiredOverflow || compressedOverflow {
                used = total
            } else {
                let wiredPart = min(wiredBytes, remaining)
                remaining -= wiredPart
                let compressedPart = min(compressedBytes, remaining)
                used = appBytes + wiredPart + compressedPart
            }
        }

        let usage = total > 0 ? Double(used) / Double(total) : 0
        return (used, min(max(usage, 0), 1))
    }
}

// MARK: - Lyrics

struct LyricLine: Equatable {
    let time: TimeInterval
    let text: String
}

enum LyricsParser {
    static let maxLines = 2000

    private static let timeTag = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):([0-5]?\d)(?:[.:](\d{1,3}))?\]"#
    )

    private static let offsetTag = try! NSRegularExpression(
        pattern: #"\[offset:\s*([+-]?\d+)\s*\]"#
    )

    /// 解析 LRC 同步歌词：支持多时间标签、1–3 位小数、全局 offset，并按时间排序。
    static func parseSynced(_ raw: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let offset = offsetSeconds(in: raw)

        outer: for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let nsLine = line as NSString
            let matches = timeTag.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }

            // 文本 = 去掉所有时间标签与 offset 标签后的内容；行尾标签不再吞掉整行。
            let withoutTime = timeTag.stringByReplacingMatches(
                in: line,
                range: NSRange(location: 0, length: nsLine.length),
                withTemplate: ""
            )
            let withoutOffset = offsetTag.stringByReplacingMatches(
                in: withoutTime,
                range: NSRange(location: 0, length: (withoutTime as NSString).length),
                withTemplate: ""
            )
            let text = String(
                withoutOffset
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(1024)
            )
            guard !text.isEmpty else { continue }

            for match in matches {
                guard
                    let minuteRange = Range(match.range(at: 1), in: line),
                    let secondRange = Range(match.range(at: 2), in: line),
                    let minutes = Double(line[minuteRange]),
                    let seconds = Double(line[secondRange])
                else { continue }

                var fraction = 0.0
                if let fractionRange = Range(match.range(at: 3), in: line) {
                    fraction = (Double(line[fractionRange]) ?? 0) / pow(10, Double(line[fractionRange].count))
                }

                result.append(LyricLine(time: minutes * 60 + seconds + fraction + offset, text: text))
                if result.count >= maxLines { break outer }
            }
        }

        return result.sorted { $0.time < $1.time }
    }

    /// 解析 LRC 全局 [offset:±毫秒] 标记；只接受独占一行的标记，缺失或非法时为 0。
    static func offsetSeconds(in raw: String) -> TimeInterval {
        let maxOffsetMilliseconds = 600_000.0
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let nsLine = trimmed as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            guard
                let match = offsetTag.firstMatch(in: trimmed, range: range),
                match.range == range,
                let valueRange = Range(match.range(at: 1), in: trimmed),
                let milliseconds = Double(trimmed[valueRange]),
                milliseconds.isFinite,
                abs(milliseconds) <= maxOffsetMilliseconds
            else { continue }
            return milliseconds / 1000
        }
        return 0
    }
}

// MARK: - Presentation style

enum PresentationStyle: String, CaseIterable, Identifiable {
    case floating
    case statusItem

    var id: String { rawValue }

    var title: String {
        switch self {
        case .floating: return "悬浮胶囊"
        case .statusItem: return "嵌入状态栏"
        }
    }

    var detail: String {
        switch self {
        case .floating: return "保持现在的悬浮胶囊：鼠标悬停展开，位于菜单栏上层。"
        case .statusItem: return "使用系统状态栏项目（刘海右侧）：点击展开，不再覆盖其他菜单栏图标。"
        }
    }
}

enum PresentationPolicy {
    enum CompactHost: Equatable {
        case floatingIsland
        case statusItem
    }

    /// 哪个紧凑宿主可见；用户隐藏应用时两者都不显示。
    static func compactHost(style: PresentationStyle, userHidden: Bool) -> CompactHost? {
        guard !userHidden else { return nil }
        switch style {
        case .floating: return .floatingIsland
        case .statusItem: return .statusItem
        }
    }

    /// 主面板是否应显示：悬浮形态常驻；嵌入形态只在展开时显示。
    static func showsIslandPanel(
        style: PresentationStyle,
        userHidden: Bool,
        expanded: Bool
    ) -> Bool {
        guard !userHidden else { return false }
        switch style {
        case .floating: return true
        case .statusItem: return expanded
        }
    }
}

// MARK: - Island geometry

enum IslandFrameMath {
    struct Spec {
        var leftWidth: CGFloat
        var rightWidth: CGFloat
        var cameraGap: CGFloat
        var height: CGFloat
        var centerX: CGFloat
        var screenMinX: CGFloat
        var screenMaxX: CGFloat
        var screenMaxY: CGFloat
    }

    /// 计算贴顶面板矩形：相机缺口中心对齐 centerX，并在屏幕边界内夹取。
    static func frame(_ spec: Spec) -> CGRect {
        let width = spec.leftWidth + spec.cameraGap + spec.rightWidth
        let gapOffset = spec.leftWidth + spec.cameraGap / 2
        let minX = spec.screenMinX + 2
        let maxX = spec.screenMaxX - width - 2
        let preferredX = spec.centerX - gapOffset
        let x: CGFloat
        if maxX < minX {
            x = spec.screenMinX + ((spec.screenMaxX - spec.screenMinX) - width) / 2
        } else {
            x = min(max(preferredX, minX), maxX)
        }
        return CGRect(
            x: x,
            y: spec.screenMaxY - spec.height,
            width: width,
            height: spec.height
        )
    }

    static func floatingFrame(_ spec: Spec, detachment: CGFloat) -> CGRect {
        frame(spec).offsetBy(dx: 0, dy: -detachment)
    }

    static func hoverFrame(compact: CGRect, floating: CGRect) -> CGRect {
        compact.union(floating)
    }

    static func containerFrame(
        compact: CGRect,
        floating: CGRect,
        shadowPadding: CGFloat
    ) -> CGRect {
        let hover = hoverFrame(compact: compact, floating: floating)
        // 顶部不扩阴影边距，容器仍与屏幕顶边对齐。
        return CGRect(
            x: hover.minX - shadowPadding,
            y: hover.minY - shadowPadding,
            width: hover.width + shadowPadding * 2,
            height: hover.height + shadowPadding
        )
    }

    /// 圆角矩形命中判断：点必须在矩形内，且不在四个圆角切掉的区域。
    static func roundedContains(_ rect: CGRect, radius: CGFloat, point: CGPoint) -> Bool {
        guard rect.contains(point) else { return false }
        let r = min(max(radius, 0), min(rect.width, rect.height) / 2)
        guard r > 0 else { return true }
        let clampedX = min(max(point.x, rect.minX + r), rect.maxX - r)
        let clampedY = min(max(point.y, rect.minY + r), rect.maxY - r)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy <= r * r
    }
}

// MARK: - Safe seconds

/// 外部（now-playing）上报的时长可能极大或非有限，统一在这里收敛，避免 Int 转换陷阱。
enum SafeSeconds {
    static let maxSeconds = 86_400

    static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), Double(maxSeconds))
    }

    static func whole(_ value: Double) -> Int {
        Int(clamped(value).rounded())
    }
}

// MARK: - Scrubber

enum ScrubberMath {
    static func fraction(x: CGFloat, width: CGFloat) -> Double {
        guard x.isFinite, width.isFinite, width > 0 else { return 0 }
        return min(max(Double(x / width), 0), 1)
    }

    static func time(fraction: Double, duration: TimeInterval) -> TimeInterval {
        guard fraction.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(max(fraction, 0), 1) * duration
    }
}

// MARK: - Battery

enum BatteryLevelMath {
    /// 优先级：combined > single > max(left, right) > case；0 表示未知，>100 视为无效。
    static func resolve(
        single: UInt8?,
        combined: UInt8?,
        left: UInt8?,
        right: UInt8?,
        caseLevel: UInt8?
    ) -> Int? {
        func valid(_ value: UInt8?) -> Int? {
            guard let value else { return nil }
            let level = Int(value)
            guard level > 0, level <= 100 else { return nil }
            return level
        }

        if let combined = valid(combined) { return combined }
        if let single = valid(single) { return single }
        if let maximum = [valid(left), valid(right)].compactMap({ $0 }).max() { return maximum }
        if let caseLevel = valid(caseLevel) { return caseLevel }
        return nil
    }
}

// MARK: - Mode arbitration

enum IslandMode: Equatable {
    case system
    case music
    case bluetooth
    case power
    case network
}

enum StyleChoice: Equatable {
    case auto
    case system
    case music
}

enum ModeResolver {
    struct Input {
        var style: StyleChoice
        var bluetoothStartedAt: Date?
        var powerStartedAt: Date?
        var networkStartedAt: Date?
        var hasTrack: Bool
        var isPlaying: Bool
        var currentMode: IslandMode
        var isExpanded: Bool
    }

    /// 瞬时提示优先（最近开始者胜）；否则按样式回落，auto 在播放时保持音乐。
    static func resolve(_ input: Input) -> IslandMode {
        var transients: [(mode: IslandMode, startedAt: Date)] = []
        if let startedAt = input.bluetoothStartedAt { transients.append((.bluetooth, startedAt)) }
        if let startedAt = input.powerStartedAt { transients.append((.power, startedAt)) }
        if let startedAt = input.networkStartedAt { transients.append((.network, startedAt)) }

        if let latest = transients.max(by: { $0.startedAt < $1.startedAt }) {
            return latest.mode
        }

        switch input.style {
        case .system:
            return .system
        case .music:
            return .music
        case .auto:
            let keepsMusic = input.hasTrack
                && (input.isPlaying || (input.currentMode == .music && input.isExpanded))
            return keepsMusic ? .music : .system
        }
    }
}
