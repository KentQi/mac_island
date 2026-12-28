import CoreGraphics
import Foundation

// MARK: - Shared identity and bounded text

struct TrackIdentity: Hashable, Sendable {
    let stableID: String?
    let title: String
    let artist: String
    let album: String

    static let empty = TrackIdentity(stableID: nil, title: "", artist: "", album: "")
}

struct LyricsCacheKey: Hashable, Sendable {
    let identity: TrackIdentity
    let title: String
    let artist: String
    let album: String
    let roundedDuration: Int
}

// MARK: - Diagnostics and status summaries

enum DiagnosticSource: String, CaseIterable, Hashable, Sendable {
    case media
    case lyrics
    case activityMonitor
    case system

    var title: String {
        switch self {
        case .media: return "媒体信息"
        case .lyrics: return "在线歌词"
        case .activityMonitor: return "活动监视器"
        case .system: return "系统监测"
        }
    }
}

enum DiagnosticSeverity: Int, Comparable, Sendable {
    case info = 0
    case warning = 1
    case error = 2

    static func < (lhs: DiagnosticSeverity, rhs: DiagnosticSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var prefix: String {
        switch self {
        case .info: return "提示"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }
}

struct DiagnosticIssue: Identifiable, Equatable, Sendable {
    let source: DiagnosticSource
    let severity: DiagnosticSeverity
    let message: String
    let recovery: String

    var id: String { source.rawValue }
}

enum StatusSummaryFormatter {
    static func percentage(_ value: Double) -> String {
        let clamped = CPUMath.clamped(value)
        return "\(Int((clamped * 100).rounded()))%"
    }

    static func text(
        mode: IslandMode,
        cpuUsage: Double,
        memoryUsage: Double,
        trackTitle: String,
        isPlaying: Bool,
        bluetoothName: String?,
        networkTitle: String?
    ) -> String {
        switch mode {
        case .system:
            return "CPU \(percentage(cpuUsage))，内存 \(percentage(memoryUsage))"
        case .music:
            guard !trackTitle.isEmpty else { return "Mac Island" }
            return isPlaying ? "正在播放 \(trackTitle)" : "已暂停 \(trackTitle)"
        case .bluetooth:
            return "蓝牙 \(bluetoothName ?? "已连接")"
        case .power:
            return "电源已连接"
        case .network:
            return networkTitle ?? "网络状态"
        }
    }
}

enum PollingBackoff {
    /// 连续失败：1s、2s、4s、8s、16s，最高 30s。
    static func failureDelay(consecutiveFailures: Int) -> TimeInterval {
        let exponent = min(max(consecutiveFailures - 1, 0), 5)
        return min(30, pow(2, Double(exponent)))
    }

    /// 空闲轮询：前 3 次保持即时确认，之后按 2s、4s、8s 退避。
    static func idleDelay(emptyPolls: Int) -> TimeInterval {
        switch emptyPolls {
        case ..<4: return 0
        case 4: return 2
        case 5: return 4
        default: return 8
        }
    }
}

enum PlaybackSeek {
    /// 播放器可能拒绝 seek，下一帧上报位置才可作为确认依据。
    static func confirmed(
        target: TimeInterval,
        reportedElapsed: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double
    ) -> Bool {
        guard target.isFinite, reportedElapsed.isFinite, duration.isFinite else { return false }
        let clampedTarget = max(0, target)
        let tolerance = 2.0
        let rate = playbackRate.isFinite ? min(max(playbackRate, 0), 16) : 1
        let upper = clampedTarget + max(tolerance, rate * 2)
        let durationUpper = duration > 0 ? max(duration, clampedTarget) + tolerance : upper
        return reportedElapsed >= clampedTarget - tolerance
            && reportedElapsed <= min(upper, durationUpper)
    }
}

struct HoverHysteresis: Equatable, Sendable {
    let grace: TimeInterval
    private(set) var requiresExit = false
    private(set) var compactOnlyDeadline: TimeInterval?

    init(grace: TimeInterval = 0.45) {
        self.grace = max(0, grace)
    }

    mutating func reset() {
        requiresExit = false
        compactOnlyDeadline = nil
    }

    /// 展开后只给 compact-only 区域一个有限宽限；超时后必须离开整个 compact 区才允许再次展开。
    mutating func shouldHover(
        isExpanded: Bool,
        pointerInCompact: Bool,
        pointerInExpanded: Bool,
        now: TimeInterval
    ) -> Bool {
        if isExpanded {
            if pointerInExpanded {
                requiresExit = false
                compactOnlyDeadline = nil
                return true
            }
            guard pointerInCompact else {
                compactOnlyDeadline = nil
                return false
            }
            if compactOnlyDeadline == nil {
                compactOnlyDeadline = now + grace
            }
            if let deadline = compactOnlyDeadline, now < deadline {
                return true
            }
            compactOnlyDeadline = nil
            requiresExit = true
            return false
        }

        if requiresExit {
            if !pointerInCompact {
                requiresExit = false
            }
            return false
        }
        compactOnlyDeadline = nil
        return pointerInCompact
    }
}

enum GlassEffectContract {
    static let requiredSelectors = ["setStyle:", "setCornerRadius:"]
    static let optionalSelectors = ["setTintColor:", "setEffectIsInteractive:"]
}

enum BoundedText {
    /// Limits by UTF-8 bytes, not grapheme clusters, so pathological combining sequences stay bounded.
    static func prefixUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard value.utf8.count > maxBytes else { return value }

        var result = String.UnicodeScalarView()
        var bytes = 0
        for scalar in value.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            guard bytes + scalarBytes <= maxBytes else { break }
            result.append(scalar)
            bytes += scalarBytes
        }
        return String(result)
    }

    /// Splits lines without materializing an unbounded array for hostile newline-heavy input.
    static func lines(
        _ value: String,
        maxLines: Int,
        maxLineBytes: Int,
        maxTotalBytes: Int
    ) -> [String] {
        guard maxLines > 0, maxLineBytes > 0, maxTotalBytes > 0 else { return [] }

        var output: [String] = []
        var current = String.UnicodeScalarView()
        var currentBytes = 0
        var totalBytes = 0

        func flush() {
            output.append(
                String(current).trimmingCharacters(in: .whitespacesAndNewlines)
            )
            current = String.UnicodeScalarView()
            currentBytes = 0
        }

        for scalar in value.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            guard totalBytes + scalarBytes <= maxTotalBytes else { break }
            totalBytes += scalarBytes

            if CharacterSet.newlines.contains(scalar) {
                flush()
                if output.count >= maxLines { break }
            } else if currentBytes + scalarBytes <= maxLineBytes {
                current.append(scalar)
                currentBytes += scalarBytes
            }
        }

        if output.count < maxLines, !current.isEmpty {
            flush()
        }
        return output
    }
}

enum BoundedJSON {
    /// Splits the leading elements of a JSON array without decoding the full array.
    static func arrayElements(_ data: Data, maxItems: Int) -> [Data]? {
        guard maxItems > 0 else { return [] }
        let bytes = [UInt8](data)

        func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        var index = 0
        while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
        guard index < bytes.count, bytes[index] == 0x5B else { return nil }
        index += 1
        while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
        if index < bytes.count, bytes[index] == 0x5D { return [] }

        var output: [Data] = []
        while output.count < maxItems {
            let start = index
            var depth = 0
            var inString = false
            var escaped = false
            var completedByComma = false

            while index < bytes.count {
                let byte = bytes[index]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == 0x5C {
                        escaped = true
                    } else if byte == 0x22 {
                        inString = false
                    }
                    index += 1
                    continue
                }

                if byte == 0x22 {
                    inString = true
                    index += 1
                    continue
                }
                if byte == 0x7B || byte == 0x5B {
                    depth += 1
                    index += 1
                    continue
                }
                if byte == 0x7D || byte == 0x5D {
                    if depth > 0 {
                        depth -= 1
                        index += 1
                        continue
                    }
                    guard byte == 0x5D else { return nil }
                    guard index > start else { return nil }
                    output.append(Data(bytes[start..<index]))
                    return output
                }
                if byte == 0x2C, depth == 0 {
                    guard index > start else { return nil }
                    output.append(Data(bytes[start..<index]))
                    index += 1
                    while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
                    completedByComma = true
                    break
                }
                index += 1
            }

            guard completedByComma else { return nil }
        }
        return output
    }
}

// MARK: - CPU

/// 相邻两次 `host_statistics(HOST_CPU_LOAD_INFO)` 采样的累计 tick。
struct CPUTicksSample: Equatable {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32
}

enum CPUMath {
    /// 由相邻两次采样计算原始占用率；样本无进展时返回 nil。
    static func rawUsage(previous: CPUTicksSample, current: CPUTicksSample) -> Double? {
        // host_cpu_load_info 的计数器是 32 位 natural_t；越过 UInt32.max 后按模回绕。
        let userDelta = UInt64(current.user &- previous.user)
        let systemDelta = UInt64(current.system &- previous.system)
        let niceDelta = UInt64(current.nice &- previous.nice)
        let idleDelta = UInt64(current.idle &- previous.idle)
        let totalDelta = [userDelta, systemDelta, idleDelta, niceDelta]
            .reduce(0.0) { $0 + Double($1) }
        guard totalDelta > 0 else { return nil }
        return clamped(1.0 - (Double(idleDelta) / totalDelta))
    }

    /// 按真实采样间隔换算指数衰减权重；固定权重会让 0.5s 和 5s 刷新拥有不同时间常数。
    static func smoothingFactor(elapsed: TimeInterval, timeConstant: TimeInterval) -> Double {
        guard elapsed.isFinite, timeConstant.isFinite, elapsed > 0, timeConstant > 0 else {
            return 0
        }
        return exp(-elapsed / timeConstant)
    }

    /// 指数滑动平均；首次采样直接采用原始值。
    static func smoothed(
        _ previous: Double?,
        raw: Double,
        elapsed: TimeInterval,
        timeConstant: TimeInterval = 0.8
    ) -> Double {
        guard let previous else { return raw }
        let factor = smoothingFactor(elapsed: elapsed, timeConstant: timeConstant)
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

struct CanonicalLyricsTitle: Equatable, Sendable {
    let base: String
    let versions: Set<String>
}

enum LyricsMatcher {
    private static let versionAliases: [String: String] = [
        "live": "live",
        "live版": "live",
        "现场": "live",
        "现场版": "live",
        "acoustic": "acoustic",
        "acoustic版": "acoustic",
        "不插电": "acoustic",
        "remix": "remix",
        "remix版": "remix",
        "混音": "remix",
        "cover": "cover",
        "cover版": "cover",
        "翻唱": "cover",
        "翻唱版": "cover",
        "karaoke": "karaoke",
        "伴奏": "karaoke",
        "伴奏版": "karaoke",
        "instrumental": "instrumental",
        "纯音乐": "instrumental",
        "demo": "demo",
        "demo版": "demo",
        "remaster": "remaster",
        "remastered": "remaster",
        "重制": "remaster",
        "重制版": "remaster"
    ]

    private static let aliasesByLength = versionAliases.keys.sorted { $0.count > $1.count }
    private static let featuredMarkers: Set<String> = [
        "feat", "ft", "featuring", "with", "x", "and"
    ]
    private static let qualifierRegex = try! NSRegularExpression(
        pattern: #"[\(\（\[\【]([^\)\）\]\】]*)[\)\）\]\】]"#
    )

    static func canonicalTitle(_ raw: String) -> CanonicalLyricsTitle {
        var working = fold(raw)
        var versions: Set<String> = []

        working = stripBracketQualifiers(from: working, versions: &versions)

        if let separator = working.range(of: " - ", options: .backwards) {
            let suffix = String(working[separator.upperBound...])
            let suffixTags = tags(in: suffix)
            if !suffixTags.isEmpty || startsWithFeaturedMarker(suffix) {
                versions.formUnion(suffixTags)
                working = String(working[..<separator.lowerBound])
            }
        }

        var baseTokens = tokens(working)
        while let last = baseTokens.last {
            if let alias = versionAliases[last] {
                versions.insert(alias)
                baseTokens.removeLast()
                continue
            }
            var stripped = false
            for alias in aliasesByLength where last.hasSuffix(alias) && last.count > alias.count {
                if let mapped = versionAliases[alias] {
                    versions.insert(mapped)
                    let shortened = String(last.dropLast(alias.count))
                    if shortened.isEmpty {
                        baseTokens.removeLast()
                    } else {
                        baseTokens[baseTokens.count - 1] = shortened
                    }
                    stripped = true
                    break
                }
            }
            if !stripped { break }
        }

        return CanonicalLyricsTitle(
            base: baseTokens.joined(separator: " "),
            versions: versions
        )
    }

    static func artistMatches(expected: String, candidate: String) -> Bool {
        var expectedParts = tokens(expected.replacingOccurrences(of: "&", with: " feat "))
        var candidateParts = tokens(candidate.replacingOccurrences(of: "&", with: " feat "))
        if expectedParts.first == "the" { expectedParts.removeFirst() }
        if candidateParts.first == "the" { candidateParts.removeFirst() }

        if expectedParts.isEmpty || candidateParts.isEmpty { return true }
        if expectedParts == candidateParts { return true }

        let shorter = expectedParts.count <= candidateParts.count ? expectedParts : candidateParts
        let longer = expectedParts.count <= candidateParts.count ? candidateParts : expectedParts
        guard longer.count > shorter.count,
              Array(longer.prefix(shorter.count)) == shorter else {
            return false
        }
        return featuredMarkers.contains(longer[shorter.count])
    }

    private static func fold(_ value: String) -> String {
        value
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokens(_ value: String) -> [String] {
        let folded = fold(value)
        var output: [String] = []
        var current = String.UnicodeScalarView()
        var currentIsCJK: Bool?

        func flush() {
            guard !current.isEmpty else { return }
            output.append(String(current))
            current = String.UnicodeScalarView()
            currentIsCJK = nil
        }

        for scalar in folded.unicodeScalars {
            guard CharacterSet.alphanumerics.contains(scalar) else {
                flush()
                continue
            }
            let isCJK = isCJKLetter(scalar)
            if let currentIsCJK, currentIsCJK != isCJK {
                flush()
            }
            current.append(scalar)
            currentIsCJK = isCJK
        }
        flush()
        return output
    }

    private static func isCJKLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    private static func tags(in value: String) -> Set<String> {
        Set(tokens(value).compactMap { versionAliases[$0] })
    }

    private static func startsWithFeaturedMarker(_ value: String) -> Bool {
        guard let first = tokens(value).first else { return false }
        return featuredMarkers.contains(first)
    }

    private static func stripBracketQualifiers(
        from value: String,
        versions: inout Set<String>
    ) -> String {
        let nsValue = value as NSString
        let matches = qualifierRegex.matches(
            in: value,
            range: NSRange(location: 0, length: nsValue.length)
        )
        guard !matches.isEmpty else { return value }

        var output = value
        for match in matches.reversed() {
            guard
                let fullRange = Range(match.range, in: output),
                let innerRange = Range(match.range(at: 1), in: output)
            else { continue }
            let inner = String(output[innerRange])
            let innerTags = tags(in: inner)
            guard !innerTags.isEmpty || startsWithFeaturedMarker(inner) else { continue }
            versions.formUnion(innerTags)
            output.removeSubrange(fullRange)
        }
        return output
    }
}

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
        let rawLines = BoundedText.lines(
            raw,
            maxLines: maxLines * 2,
            maxLineBytes: 4096,
            maxTotalBytes: 2_000_000
        )

        outer: for rawLine in rawLines {
            let line = rawLine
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
            let text = BoundedText.prefixUTF8(
                withoutOffset.trimmingCharacters(in: .whitespacesAndNewlines),
                maxBytes: 1024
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
        let lines = BoundedText.lines(
            raw,
            maxLines: maxLines * 2,
            maxLineBytes: 4096,
            maxTotalBytes: 2_000_000
        )
        for line in lines {
            let trimmed = line
            guard !trimmed.isEmpty else { continue }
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
        case .floating: return "保持悬浮胶囊形态，位于菜单栏上层；可单独控制是否随鼠标悬停展开。"
        case .statusItem: return "使用系统状态栏项目（刘海右侧）：点击展开，不再覆盖其他菜单栏图标。"
        }
    }
}

enum PresentationPolicy {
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

    /// 只有悬浮形态且用户开启开关时，鼠标悬停才允许自动展开。
    static func allowsHoverExpansion(
        style: PresentationStyle,
        hoverEnabled: Bool
    ) -> Bool {
        style == .floating && hoverEnabled
    }
}

// MARK: - Island geometry

struct IslandDimensions: Equatable, Sendable {
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let cameraGap: CGFloat
    let barHeight: CGFloat
    let height: CGFloat

    var width: CGFloat { leftWidth + cameraGap + rightWidth }
}

enum IslandLayout {
    static let systemCompactSide: CGFloat = 104
    static let musicSide: CGFloat = 176
    static let bluetoothLeft: CGFloat = 218
    static let bluetoothRight: CGFloat = 154
    static let systemExpandedSide: CGFloat = 268
    static let systemExpandedHeight: CGFloat = 112
    static let musicExpandedHeight: CGFloat = 200
    static let hoverShadowPadding: CGFloat = 24
    static let floatingSystemHeight: CGFloat = 145
    static let floatingMusicHeight: CGFloat = 170
    static let floatingSystemWidthExtra: CGFloat = 160
    static let floatingMusicWidthExtra: CGFloat = 170
    static let minimumVisibleWidth: CGFloat = 80
    static let screenMargin: CGFloat = 4

    static func floatingContentInset(barHeight: CGFloat) -> CGFloat {
        barHeight + 8
    }

    /// 给阴影和屏幕左右边界留出余量后的最大可见岛宽。
    static func maximumVisibleWidth(screenWidth: CGFloat) -> CGFloat {
        guard screenWidth.isFinite, screenWidth > 0 else { return minimumVisibleWidth }
        let available = screenWidth - hoverShadowPadding * 2 - screenMargin
        return max(minimumVisibleWidth, available)
    }

    static func scaled(_ dimensions: IslandDimensions, maxWidth: CGFloat?) -> IslandDimensions {
        guard let maxWidth, maxWidth.isFinite, maxWidth > 0 else { return dimensions }
        let width = dimensions.width
        guard width > maxWidth, width > 0 else { return dimensions }
        let ratio = maxWidth / width
        return IslandDimensions(
            leftWidth: dimensions.leftWidth * ratio,
            rightWidth: dimensions.rightWidth * ratio,
            cameraGap: dimensions.cameraGap * ratio,
            barHeight: dimensions.barHeight,
            height: dimensions.height
        )
    }

    static func floatingDimensions(
        mode: IslandMode,
        cameraGap: CGFloat,
        barHeight: CGFloat,
        maxWidth: CGFloat? = nil
    ) -> IslandDimensions {
        let height = mode == .music ? floatingMusicHeight : floatingSystemHeight
        // 宽度略大于“刘海宽 + 高度”，让内容在左右弧度内仍有余量。
        let widthExtra = mode == .music ? floatingMusicWidthExtra : floatingSystemWidthExtra
        let width = cameraGap + widthExtra
        let dimensions = IslandDimensions(
            leftWidth: width / 2,
            rightWidth: width / 2,
            cameraGap: 0,
            barHeight: barHeight,
            height: height
        )
        return scaled(dimensions, maxWidth: maxWidth)
    }

    static func dimensions(
        mode: IslandMode,
        expanded: Bool,
        cameraGap: CGFloat,
        barHeight: CGFloat,
        maxWidth: CGFloat? = nil
    ) -> IslandDimensions {
        let dimensions: IslandDimensions
        switch mode {
        case .system:
            if expanded {
                dimensions = IslandDimensions(
                    leftWidth: systemExpandedSide,
                    rightWidth: systemExpandedSide,
                    cameraGap: cameraGap,
                    barHeight: barHeight,
                    height: systemExpandedHeight
                )
            } else {
                dimensions = IslandDimensions(
                    leftWidth: systemCompactSide,
                    rightWidth: systemCompactSide,
                    cameraGap: cameraGap,
                    barHeight: barHeight,
                    height: barHeight
                )
            }

        case .music:
            dimensions = IslandDimensions(
                leftWidth: musicSide,
                rightWidth: musicSide,
                cameraGap: cameraGap,
                barHeight: barHeight,
                height: expanded ? musicExpandedHeight : barHeight
            )

        case .bluetooth, .power, .network:
            dimensions = IslandDimensions(
                leftWidth: bluetoothLeft,
                rightWidth: bluetoothRight,
                cameraGap: cameraGap,
                barHeight: barHeight,
                height: barHeight
            )
        }
        return scaled(dimensions, maxWidth: maxWidth)
    }
}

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
        let screenWidth = max(0, spec.screenMaxX - spec.screenMinX)
        let availableWidth = max(0, screenWidth - IslandLayout.screenMargin)
        let rawWidth = max(0, spec.leftWidth) + max(0, spec.cameraGap) + max(0, spec.rightWidth)
        let ratio = rawWidth > availableWidth && rawWidth > 0 ? availableWidth / rawWidth : 1
        let leftWidth = max(0, spec.leftWidth) * ratio
        let rightWidth = max(0, spec.rightWidth) * ratio
        let cameraGap = max(0, spec.cameraGap) * ratio
        let width = leftWidth + cameraGap + rightWidth
        let gapOffset = leftWidth + cameraGap / 2
        let minX = spec.screenMinX + IslandLayout.screenMargin / 2
        let maxX = spec.screenMaxX - width - IslandLayout.screenMargin / 2
        let preferredX = spec.centerX - gapOffset
        let x: CGFloat
        if maxX < minX {
            x = spec.screenMinX + (screenWidth - width) / 2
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
