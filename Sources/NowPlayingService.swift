import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import ImageIO

struct NowPlayingState {
    var title: String = ""
    var artist: String = ""
    var album: String = ""
    var duration: TimeInterval = 0
    var elapsed: TimeInterval = 0
    var playbackRate: Double = 0
    var isPlaying: Bool = false
    var trackIdentity: TrackIdentity = .empty
    var artwork: NSImage?
    var fetchedUptime: TimeInterval = 0

    var hasTrack: Bool { !title.isEmpty }

    var currentPosition: TimeInterval {
        guard isPlaying, playbackRate > 0 else { return elapsed }
        let delta = max(0, ProcessInfo.processInfo.systemUptime - fetchedUptime)
        let position = elapsed + delta * playbackRate
        if duration > 0 {
            return min(max(position, 0), duration)
        }
        return max(position, 0)
    }
}

/// 后台队列解析出的纯值快照；主线程只做状态套用与 NSImage 创建。
private struct PollSnapshot: Sendable {
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let elapsed: TimeInterval
    let rate: Double
    let playing: Bool
    let identity: TrackIdentity
    let artworkData: Data?
}

private enum MediaFailure: Equatable, Sendable {
    case launchFailed
    case timeout
    case outputTooLarge
    case nonZero(Int32)
    case integrityMismatch
    case invalidPayload
}

private struct HelperOutput: Sendable {
    let data: Data
    let elapsed: TimeInterval
}

private enum HelperRunResult: Sendable {
    case success(HelperOutput)
    case failure(MediaFailure)
}

/// 一次轮询的后台结果：区分「无在播（null）」「失败类型」与正常快照。
private enum PollResult: Sendable {
    case snapshot(PollSnapshot)
    case absent
    case failure(MediaFailure)
}

private final class HelperProcessRegistry: @unchecked Sendable {
    static let shared = HelperProcessRegistry()

    private let lock = NSLock()
    private var processes: [Int32: Process] = [:]
    private var acceptsRegistrations = true

    func beginSession() {
        lock.lock()
        acceptsRegistrations = true
        lock.unlock()
    }

    @discardableResult
    func register(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard acceptsRegistrations else { return false }
        processes[process.processIdentifier] = process
        return true
    }

    func unregister(_ pid: Int32) {
        lock.lock()
        processes.removeValue(forKey: pid)
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        acceptsRegistrations = false
        let active = Array(processes.values)
        lock.unlock()
        guard !active.isEmpty else { return }

        for process in active where process.isRunning {
            process.terminate()
        }
        usleep(100_000)
        for process in active where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

/// 通过随 App 打包的 MediaRemote 适配器读取系统“正在播放”信息。
/// 适配器由 /usr/bin/perl 加载，每 1.2 秒读取一次。
@MainActor
final class NowPlayingService: ObservableObject {

    @Published private(set) var state = NowPlayingState()
    @Published private(set) var lyricText = "暂无歌词"
    @Published private(set) var isAvailable = true

    var isLyricsEnabled = false {
        didSet {
            guard oldValue != isLyricsEnabled else { return }
            if isLyricsEnabled {
                // 与 README 的隐私承诺一致：只有正在播放时才发起歌词请求。
                if state.hasTrack, state.isPlaying, lyrics == nil {
                    fetchLyrics(for: state)
                }
                updateLyricLine()
                syncLyricTick()
            } else {
                lyricsTask?.cancel()
                lyricsTask = nil
                lyrics = nil
                lyricsKey = nil
                // 关闭歌词即清空内存中的听歌历史相关缓存（LRU 与负缓存）。
                lyricsCache.removeAll()
                lyricsCacheOrder.removeAll()
                lyricsCacheBytes = 0
                missRetryAt.removeAll()
                missBackoff.removeAll()
                lastLyricsFailure = nil
                DiagnosticCenter.shared.clear(.lyrics)
                setLyricText("歌词已关闭")
                syncLyricTick()
            }
        }
    }

    private let scriptPath: String?
    private let dylibPath: String?

    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var fastPollWorkItem: DispatchWorkItem?
    private var isPolling = false
    private var stopped = false
    private var emptyPolls = 0
    private var failedPolls = 0
    private var nextPollAt: TimeInterval = 0

    private var lyrics: Lyrics?
    private var lastLyricsFailure: LyricsFailure?
    private var lyricsTask: Task<Void, Never>?
    private var lyricsKey: LyricsCacheKey?
    private var lyricsCache: [LyricsCacheKey: Lyrics] = [:]
    private var lyricsCacheOrder: [LyricsCacheKey] = []    // 由旧到新，头部是最久未用的键
    private var lyricsCacheBytes = 0
    private var missRetryAt: [LyricsCacheKey: Date] = [:]  // 负缓存：该键最早可重试时间
    private var missBackoff: [LyricsCacheKey: TimeInterval] = [:]
    private var currentTrack: TrackIdentity = .empty
    private var lastTrack: TrackIdentity?
    private var lastArtwork: NSImage?
    private var stateRevision: UInt64 = 0
    private var artworkFetchInFlight = false
    private var artworkRequestIdentity: TrackIdentity?
    private var pendingArtworkIdentity: TrackIdentity?
    private var artworkRetryIdentity: TrackIdentity?
    private var pendingSeekTarget: TimeInterval?
    private var pendingSeekAttempts = 0

    init() {
        HelperProcessRegistry.shared.beginSession()
        scriptPath = Bundle.main.url(forResource: "mediaremote-mini", withExtension: "pl")?.path
        dylibPath = Bundle.main.url(forResource: "MediaRemoteMini", withExtension: "dylib")?.path

        // 正式构建把重签后的哈希嵌入可执行文件；源码检查时回退 Info.plist。
        isAvailable = scriptPath != nil && dylibPath != nil
            && Self.verifyBundledHelper(scriptPath: scriptPath, dylibPath: dylibPath)

        startTimers()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        if isAvailable {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.poll()
            }
        } else {
            DiagnosticCenter.shared.report(
                DiagnosticIssue(
                    source: .media,
                    severity: .error,
                    message: "媒体 helper 缺失或完整性校验失败",
                    recovery: "请从官方 Release 重新安装 Mac Island；媒体读取已按安全策略禁用。"
                )
            )
        }
    }

    func stop() {
        stopped = true
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        pollTimer?.invalidate()
        pollTimer = nil
        tickTimer?.invalidate()
        tickTimer = nil
        fastPollWorkItem?.cancel()
        fastPollWorkItem = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        pendingArtworkIdentity = nil
        artworkRetryIdentity = nil
        pendingSeekTarget = nil
        pendingSeekAttempts = 0
        nextPollAt = 0
        HelperProcessRegistry.shared.terminateAll()
    }

    func refreshNow() {
        guard !stopped, isAvailable else { return }
        cancelFastPoll()
        failedPolls = 0
        emptyPolls = 0
        nextPollAt = 0
        poll()
    }

    // MARK: - Playback controls

    func togglePlayback() {
        guard isAvailable else { return }
        let position = state.currentPosition
        let wasPlaying = state.isPlaying

        guard MediaRemoteControl.shared.togglePlayPause() else {
            reportPlaybackControlFailure("播放/暂停")
            return
        }
        stateRevision &+= 1
        clearPendingSeek()

        state.elapsed = position
        state.isPlaying = !wasPlaying
        state.playbackRate = wasPlaying ? 0 : 1
        state.fetchedUptime = ProcessInfo.processInfo.systemUptime
        if wasPlaying {
            cancelPendingLyrics()
        }
        syncLyricTick()
        DiagnosticCenter.shared.clear(.media)
    }

    func nextTrack() {
        guard isAvailable else { return }
        guard MediaRemoteControl.shared.nextTrack() else {
            reportPlaybackControlFailure("下一首")
            return
        }
        stateRevision &+= 1
        clearPendingSeek()
        state.elapsed = 0
        state.fetchedUptime = ProcessInfo.processInfo.systemUptime
        cancelPendingLyrics()
        DiagnosticCenter.shared.clear(.media)
    }

    func previousTrack() {
        guard isAvailable else { return }
        guard MediaRemoteControl.shared.previousTrack() else {
            reportPlaybackControlFailure("上一首")
            return
        }
        stateRevision &+= 1
        clearPendingSeek()
        state.elapsed = 0
        state.fetchedUptime = ProcessInfo.processInfo.systemUptime
        cancelPendingLyrics()
        DiagnosticCenter.shared.clear(.media)
    }

    func seek(to seconds: TimeInterval) {
        guard isAvailable else { return }
        let safeSeconds = SafeSeconds.clamped(seconds)
        let upperBound = state.duration > 0 ? state.duration : safeSeconds
        let target = min(max(safeSeconds, 0), upperBound)

        guard MediaRemoteControl.shared.seek(to: target) else {
            reportPlaybackControlFailure("进度跳转")
            return
        }
        stateRevision &+= 1
        state.elapsed = target
        state.fetchedUptime = ProcessInfo.processInfo.systemUptime
        pendingSeekTarget = target
        pendingSeekAttempts = 0
        scheduleFastPoll(after: 0.25)
    }

    private func reportPlaybackControlFailure(_ action: String) {
        DiagnosticCenter.shared.report(
            DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "播放器控制暂不可用：\(action)",
                recovery: "确认当前播放器仍在运行并支持系统媒体控制，稍后重试。"
            )
        )
    }

    private func reportMediaFailure(_ failure: MediaFailure) {
        let issue: DiagnosticIssue
        switch failure {
        case .integrityMismatch:
            issue = DiagnosticIssue(
                source: .media,
                severity: .error,
                message: "媒体 helper 运行时完整性校验失败",
                recovery: "媒体读取已禁用；请从官方 Release 重新安装应用。"
            )
        case .timeout:
            issue = DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "媒体信息读取超时，正在退避重试",
                recovery: "确认播放器或系统媒体服务仍有响应；反复超时可重启播放器。"
            )
        case .launchFailed:
            issue = DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "无法启动随包媒体读取 helper",
                recovery: "确认系统 Perl 可用；若问题持续，请重新安装 Mac Island。"
            )
        case .outputTooLarge:
            issue = DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "媒体 helper 输出超过 8 MB 上限",
                recovery: "已拒绝异常响应；若持续发生，请检查当前歌曲封面或元数据。"
            )
        case let .nonZero(status):
            issue = DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "媒体 helper 异常退出（状态 \(status)）",
                recovery: "确认系统媒体服务可用；应用会按指数退避自动重试。"
            )
        case .invalidPayload:
            issue = DiagnosticIssue(
                source: .media,
                severity: .warning,
                message: "媒体 helper 返回了无法解析的数据",
                recovery: "应用会按指数退避自动重试；持续失败时请重启播放器。"
            )
        }
        DiagnosticCenter.shared.report(issue)
    }

    // MARK: - Timers

    private func startTimers() {
        // block 形式并弱引用 self，避免 Timer 与 service 互相持有；
        // 定时器注册在 RunLoop.main 上，因此这里显式声明已知在主线程。
        let poll = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
        RunLoop.main.add(poll, forMode: .common)
        pollTimer = poll
        syncLyricTick()
    }

    private func syncLyricTick() {
        let shouldRun = isLyricsEnabled && state.hasTrack && state.isPlaying
        if shouldRun {
            guard tickTimer == nil else { return }
            let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateLyricLine()
                    self?.maybeRetryLyrics()
                }
            }
            RunLoop.main.add(tick, forMode: .common)
            tickTimer = tick
        } else {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }

    @objc private func handleSystemWake() {
        guard !stopped else { return }
        failedPolls = 0
        emptyPolls = 0
        nextPollAt = 0
        cancelFastPoll()
        poll()
    }

    private func scheduleFastPoll(after delay: TimeInterval) {
        cancelFastPoll()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                self.fastPollWorkItem = nil
                if self.isPolling {
                    self.scheduleFastPoll(after: 0.2)
                    return
                }
                self.nextPollAt = 0
                self.poll()
            }
        }
        fastPollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelFastPoll() {
        fastPollWorkItem?.cancel()
        fastPollWorkItem = nil
    }

    private func clearPendingSeek() {
        pendingSeekTarget = nil
        pendingSeekAttempts = 0
        cancelFastPoll()
    }

    // MARK: - MediaRemote helper

    private func poll() {
        guard !stopped, !isPolling, isAvailable,
              ProcessInfo.processInfo.systemUptime >= nextPollAt,
              let scriptPath, let dylibPath else { return }
        isPolling = true
        let revisionAtStart = stateRevision

        DispatchQueue.global(qos: .utility).async { [weak self] in
            // 原始字节层面的 "null" 判定与 JSON 解析都留在后台，主线程不再整包解析。
            let result: PollResult
            switch Self.runHelper(
                scriptPath: scriptPath,
                dylibPath: dylibPath,
                includeArtwork: false
            ) {
            case let .failure(failure):
                result = .failure(failure)
            case let .success(output):
                if output.data.isEmpty {
                    result = .failure(.invalidPayload)
                } else if Self.isNullPayload(output.data) {
                    // 适配器在 2 秒 MediaRemote 超时时也打印 null；按耗时区分「没在播放」与「读取超时」。
                    result = output.elapsed >= 1.9 ? .failure(.timeout) : .absent
                } else if let snapshot = Self.parse(output.data) {
                    result = .snapshot(snapshot)
                } else {
                    result = .failure(.invalidPayload)
                }
            }

            // 无论成功、null 还是失败都必须回到主线程收尾，确保 isPolling 一定复位。
            DispatchQueue.main.async {
                self?.finishPoll(result, revisionAtStart: revisionAtStart)
            }
        }
    }

    private func finishPoll(_ result: PollResult, revisionAtStart: UInt64) {
        // 先无条件复位闩锁：任何完成路径都不允许把 isPolling 留在 true。
        isPolling = false
        guard !stopped else { return }
        // 用户在本次轮询飞行途中按过播放/暂停/切歌/seek：丢弃旧快照，避免覆盖乐观状态。
        guard revisionAtStart == stateRevision else { return }

        if case .absent = result {
            failedPolls = 0
            let idleDelay = PollingBackoff.idleDelay(emptyPolls: emptyPolls + 1)
            nextPollAt = idleDelay > 0
                ? ProcessInfo.processInfo.systemUptime + idleDelay
                : 0
            DiagnosticCenter.shared.clear(.media)
            markEmptyIfNeeded()
            return
        }

        guard case let .snapshot(snapshot) = result else {
            guard case let .failure(failure) = result else { return }
            failedPolls += 1
            nextPollAt = ProcessInfo.processInfo.systemUptime
                + PollingBackoff.failureDelay(consecutiveFailures: failedPolls)
            reportMediaFailure(failure)
            if failure == .integrityMismatch {
                isAvailable = false
                pollTimer?.invalidate()
                pollTimer = nil
            }
            // 超时/解析失败先保留上次状态，连续多次失败才清空，避免瞬时抖动清屏。
            if failedPolls >= 5 { markEmptyIfNeeded(force: true) }
            return
        }

        failedPolls = 0
        emptyPolls = 0
        nextPollAt = 0

        let title = snapshot.title
        let artist = snapshot.artist
        let album = snapshot.album
        let duration = snapshot.duration
        let elapsed = snapshot.elapsed
        let rate = snapshot.rate
        let playing = snapshot.playing
        let identity = snapshot.identity

        let trackChanged = currentTrack != identity
        if trackChanged {
            currentTrack = identity
            lyrics = nil
            lastLyricsFailure = nil
            lyricsTask?.cancel()
            lyricsTask = nil
            lyricsKey = nil
            DiagnosticCenter.shared.clear(.lyrics)
            // 换歌后重置负缓存退避，新歌重新从 30 秒起步。
            missRetryAt.removeAll()
            missBackoff.removeAll()
        }

        var artwork = lastArtwork
        if identity != lastTrack || trackChanged {
            artwork = nil
            if identity != lastTrack {
                artworkRetryIdentity = nil
            }
            lastTrack = identity
            lastArtwork = nil
            fetchArtwork(for: identity)
        }

        let newState = NowPlayingState(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            elapsed: elapsed,
            playbackRate: rate,
            isPlaying: playing,
            trackIdentity: identity,
            artwork: artwork,
            fetchedUptime: ProcessInfo.processInfo.systemUptime
        )
        state = newState
        DiagnosticCenter.shared.clear(.media)
        syncLyricTick()

        if !newState.isPlaying {
            cancelPendingLyrics()
        }

        if let target = pendingSeekTarget {
            if PlaybackSeek.confirmed(
                target: target,
                reportedElapsed: elapsed,
                duration: duration,
                playbackRate: rate
            ) {
                clearPendingSeek()
            } else if pendingSeekAttempts < 1 {
                pendingSeekAttempts += 1
                scheduleFastPoll(after: 0.25)
            } else {
                clearPendingSeek()
                DiagnosticCenter.shared.report(
                    DiagnosticIssue(
                        source: .media,
                        severity: .warning,
                        message: "当前播放器未接受进度跳转",
                        recovery: "该播放器可能不支持远程 seek；可改用播放器自身进度条。"
                    )
                )
            }
        }

        if trackChanged {
            // 只在开启歌词且确实在播放时才抓取；暂停时仅刷新展示文本。
            if isLyricsEnabled && newState.isPlaying {
                fetchLyrics(for: newState)
            } else {
                updateLyricLine()
            }
        } else {
            updateLyricLine()
        }

        maybeRetryLyrics()
    }

    /// 换歌时单独取一次封面；稳态轮询不再传输/解码 base64 封面。
    private func fetchArtwork(for identity: TrackIdentity) {
        guard isAvailable, let scriptPath, let dylibPath else { return }
        if artworkFetchInFlight {
            if identity != artworkRequestIdentity {
                pendingArtworkIdentity = identity
            }
            return
        }

        artworkFetchInFlight = true
        artworkRequestIdentity = identity

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output: HelperOutput?
            switch Self.runHelper(
                scriptPath: scriptPath,
                dylibPath: dylibPath,
                includeArtwork: true
            ) {
            case let .success(value): output = value
            case .failure: output = nil
            }
            let snapshot = output.flatMap { Self.parse($0.data) }

            DispatchQueue.main.async {
                guard let self else { return }
                self.artworkFetchInFlight = false
                self.artworkRequestIdentity = nil

                if !self.stopped,
                   self.state.trackIdentity == identity,
                   snapshot?.identity == identity,
                   let imageData = snapshot?.artworkData,
                   let image = NSImage(data: imageData) {
                    self.state.artwork = image
                    self.lastArtwork = image
                    self.artworkRetryIdentity = nil
                } else if self.state.trackIdentity == identity,
                          self.artworkRetryIdentity != identity,
                          !self.stopped {
                    // 封面可能比播放元数据晚一步就绪，每首歌只补抓一次。
                    self.artworkRetryIdentity = identity
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, !self.stopped,
                              self.state.trackIdentity == identity,
                              self.state.artwork == nil else { return }
                        self.fetchArtwork(for: identity)
                    }
                }

                if let pending = self.pendingArtworkIdentity {
                    self.pendingArtworkIdentity = nil
                    if self.state.trackIdentity == pending {
                        self.fetchArtwork(for: pending)
                    }
                }
            }
        }
    }

    private func markEmptyIfNeeded(force: Bool = false) {
        emptyPolls += 1
        guard force || emptyPolls >= 3 else { return }
        guard state.hasTrack else { return }

        state = NowPlayingState()
        currentTrack = .empty
        lastTrack = nil
        lastArtwork = nil
        pendingArtworkIdentity = nil
        artworkRetryIdentity = nil
        lyrics = nil
        lastLyricsFailure = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        lyricsKey = nil
        DiagnosticCenter.shared.clear(.lyrics)
        setLyricText("暂无歌词")
        syncLyricTick()
    }

    nonisolated private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return nil
    }

    nonisolated private static func bool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    /// 在后台把 JSON payload 解析成纯值快照；封面 base64 解码也在这里完成。
    nonisolated private static func parse(_ data: Data) -> PollSnapshot? {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any],
            let rawTitle = (dictionary["title"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawTitle.isEmpty
        else {
            return nil
        }
        let title = BoundedText.prefixUTF8(rawTitle, maxBytes: 512)
        guard !title.isEmpty else { return nil }

        let artist = BoundedText.prefixUTF8(
            ((dictionary["artist"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: 512
        )
        let album = BoundedText.prefixUTF8(
            ((dictionary["album"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: 512
        )
        let duration = SafeSeconds.clamped(number(dictionary["duration"]) ?? 0)
        let elapsed = SafeSeconds.clamped(
            number(dictionary["elapsedTimeNow"]) ?? number(dictionary["elapsedTime"]) ?? 0
        )
        let rate = SafeSeconds.clamped(number(dictionary["playbackRate"]) ?? 0)
        let playing = bool(dictionary["playing"]) ?? (rate > 0)
        func identifier(_ key: String) -> String? {
            guard let raw = dictionary[key] as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SHA256.hash(data: Data(trimmed.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        }
        let stableID = identifier("contentItemIdentifier")
            ?? identifier("uniqueIdentifier")
        let identity = TrackIdentity(
            stableID: stableID,
            title: title,
            artist: artist,
            album: album
        )
        let artworkData = (dictionary["artworkData"] as? String)
            .flatMap(sanitizedArtworkData)

        return PollSnapshot(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            elapsed: elapsed,
            rate: rate,
            playing: playing,
            identity: identity,
            artworkData: artworkData
        )
    }

    nonisolated private static func sanitizedArtworkData(_ base64: String) -> Data? {
        guard
            let data = Data(base64Encoded: base64),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            width > 0,
            height > 0,
            width <= 8_192,
            height <= 8_192,
            width <= 16_777_216 / height
        else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 在原始字节上跳过前导 ASCII 空白后判断是否为字面量 "null"，
    /// 避免为整段 payload 构造 String。
    nonisolated private static func isNullPayload(_ data: Data) -> Bool {
        var index = data.startIndex
        while index < data.endIndex {
            switch data[index] {
            case 0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C: // 空格 / 制表 / CR / LF / VT / FF
                index = data.index(after: index)
            default:
                return data[index...].starts(with: Data("null".utf8))
            }
        }
        return false
    }

    nonisolated private static func runHelper(
        scriptPath: String,
        dylibPath: String,
        includeArtwork: Bool
    ) -> HelperRunResult {
        guard verifyBundledHelper(scriptPath: scriptPath, dylibPath: dylibPath) else {
            return .failure(.integrityMismatch)
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptPath, dylibPath, "adapter_get_env"]

        // 最小环境：只传入适配器选项；绝对路径运行 perl，不继承 HOME/PATH/PERL5OPT/DYLD_*。
        var environment = [
            "MEDIAREMOTEADAPTER_OPTION_now": "1"
        ]
        if !includeArtwork {
            environment["MEDIAREMOTEADAPTER_OPTION_no-artwork"] = "1"
        }
        process.environment = environment

        let output = Pipe()
        process.standardOutput = output
        // 失败原因当前不参与恢复决策；丢弃 stderr，避免未并发读取导致管道写满阻塞。
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return .failure(.launchFailed)
        }

        let pid = process.processIdentifier
        guard HelperProcessRegistry.shared.register(process) else {
            kill(pid, SIGKILL)
            process.waitUntilExit()
            return .failure(.launchFailed)
        }
        defer { HelperProcessRegistry.shared.unregister(pid) }

        // 看门狗：4 秒后先 SIGTERM；随包 dylib 的构造器会吞掉 SIGTERM，
        // 因此 1 秒宽限后升级 SIGKILL，确保子进程一定会退出（加固报告 M1）。
        let watchdog = DispatchWorkItem {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4, execute: watchdog)

        // 分块读取 stdout，累计超过 8 MB 即终止子进程并放弃本次结果。
        let handle = output.fileHandleForReading
        let byteCap = 8 * 1024 * 1024
        var data = Data()
        var exceededCap = false
        while true {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            data.append(chunk)
            if data.count > byteCap {
                exceededCap = true
                if process.isRunning {
                    process.terminate()
                }
                kill(pid, SIGKILL)
                break
            }
        }

        // 等待退出也有兜底：信号终止无效时强杀，避免 waitUntilExit 永久阻塞。
        let deadline = startedAt + 6
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            kill(pid, SIGKILL)
        }
        process.waitUntilExit()
        watchdog.cancel()
        if exceededCap {
            return .failure(.outputTooLarge)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard process.terminationStatus == 0 else {
            return elapsed >= 3.9
                ? .failure(.timeout)
                : .failure(.nonZero(process.terminationStatus))
        }
        return .success(HelperOutput(data: data, elapsed: elapsed))
    }

    /// 每次启动前复核 helper；正式构建优先使用编入二进制的期望哈希。
    nonisolated private static func verifyBundledHelper(scriptPath: String?, dylibPath: String?) -> Bool {
        guard let scriptPath, let dylibPath else { return false }
        func expected(embedded: String?, infoKey: String) -> String? {
            if let embedded, !embedded.isEmpty { return embedded }
            return Bundle.main.object(forInfoDictionaryKey: infoKey) as? String
        }
        func matches(_ path: String, _ expected: String?) -> Bool {
            guard let expected, !expected.isEmpty else { return false }
            guard let actual = sha256Hex(of: path) else { return false }
            return actual.caseInsensitiveCompare(expected) == .orderedSame
        }
        return matches(
            scriptPath,
            expected(embedded: BundledHelperTrust.scriptSHA256, infoKey: "MediaRemoteScriptSHA256")
        ) && matches(
            dylibPath,
            expected(embedded: BundledHelperTrust.dylibSHA256, infoKey: "MediaRemoteDylibSHA256")
        )
    }

    nonisolated private static func sha256Hex(of path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Lyrics

    private func cancelPendingLyrics() {
        guard let task = lyricsTask else { return }
        task.cancel()
        lyricsTask = nil
        if let key = lyricsKey {
            missRetryAt.removeValue(forKey: key)
        }
        updateLyricLine()
    }

    private func fetchLyrics(for state: NowPlayingState) {
        let key = makeLyricsKey(for: state)
        lyricsKey = key
        lastLyricsFailure = nil
        DiagnosticCenter.shared.clear(.lyrics)

        if let cached = lyricsCache[key] {
            // 命中即视为最近使用，挪到淘汰队列尾部。
            lyricsCacheOrder.removeAll { $0 == key }
            lyricsCacheOrder.append(key)
            lyrics = cached
            updateLyricLine()
            return
        }

        setLyricText("正在匹配歌词…")
        // 请求在途期间先占位，避免 0.5 秒 tick 重复触发。
        missRetryAt[key] = Date().addingTimeInterval(30)
        lyricsTask?.cancel()
        lyricsTask = Task { [weak self] in
            var outcome = LyricsFetchOutcome(lyrics: nil, failure: nil)
            for attempt in 0..<3 {
                guard !Task.isCancelled else { return }
                // 每次重试前复检播放状态：暂停后不再继续外发（加固报告 L2）。
                guard let self else { return }
                guard self.state.isPlaying else {
                    // 暂停中断不是失败：清掉在途占位，恢复播放后可立即重试。
                    self.missRetryAt.removeValue(forKey: key)
                    if self.lyricsKey == key { self.lyricsTask = nil }
                    return
                }
                outcome = await LyricsProvider.fetchOutcome(
                    title: state.title,
                    artist: state.artist,
                    album: state.album,
                    duration: state.duration
                )
                guard !Task.isCancelled else { return }
                guard self.state.isPlaying else {
                    self.missRetryAt.removeValue(forKey: key)
                    if self.lyricsKey == key { self.lyricsTask = nil }
                    return
                }
                if outcome.lyrics != nil { break }
                guard let failure = outcome.failure else {
                    // 正常无匹配，不把它当服务故障反复请求。
                    break
                }
                if case .cancelled = failure { break }
                guard failure.isRetryable else { break }
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }

            guard !Task.isCancelled,
                  let self,
                  self.lyricsKey == key,
                  self.state.isPlaying else { return }
            if case .cancelled = outcome.failure {
                self.lyricsTask = nil
                self.lastLyricsFailure = nil
                self.updateLyricLine()
                return
            }
            self.lyricsTask = nil
            if let fetched = outcome.lyrics {
                self.lyricsCache[key] = fetched
                self.lyricsCacheBytes += Self.lyricsByteCount(fetched)
                self.lyricsCacheOrder.removeAll { $0 == key }
                self.lyricsCacheOrder.append(key)
                self.evictLyricsCacheIfNeeded()
                self.missRetryAt.removeValue(forKey: key)
                self.missBackoff.removeValue(forKey: key)
                self.lyrics = fetched
                self.lastLyricsFailure = nil
                DiagnosticCenter.shared.clear(.lyrics)
            } else if let failure = outcome.failure {
                self.lyrics = nil
                self.lastLyricsFailure = failure
                self.reportLyricsFailure(failure)
                let delay: TimeInterval
                switch failure {
                case let .rateLimited(retryAfter):
                    delay = retryAfter ?? 60
                default:
                    delay = min(self.missBackoff[key] ?? 30, 300)
                    self.missBackoff[key] = min(delay * 2, 300)
                }
                self.missRetryAt[key] = Date().addingTimeInterval(delay)
            } else {
                self.lyrics = nil
                self.lastLyricsFailure = nil
                DiagnosticCenter.shared.clear(.lyrics)
                // 逐次失败退避：30 秒起步、翻倍增长、300 秒封顶。
                let delay = min(self.missBackoff[key] ?? 30, 300)
                self.missBackoff[key] = min(delay * 2, 300)
                self.missRetryAt[key] = Date().addingTimeInterval(delay)
            }
            self.updateLyricLine()
        }
    }

    private func reportLyricsFailure(_ failure: LyricsFailure) {
        let issue: DiagnosticIssue
        switch failure {
        case .cancelled:
            return
        case .network:
            issue = DiagnosticIssue(
                source: .lyrics,
                severity: .warning,
                message: "无法连接在线歌词服务",
                recovery: "检查网络连接与系统时间后等待自动重试；可在设置中关闭在线歌词。"
            )
        case let .httpStatus(status):
            issue = DiagnosticIssue(
                source: .lyrics,
                severity: .warning,
                message: "在线歌词服务返回 HTTP \(status)",
                recovery: "稍后会自动重试；持续失败时可在设置中关闭在线歌词。"
            )
        case let .rateLimited(retryAfter):
            let seconds = Int((retryAfter ?? 60).rounded())
            issue = DiagnosticIssue(
                source: .lyrics,
                severity: .warning,
                message: "在线歌词请求过于频繁（HTTP 429）",
                recovery: "已暂停请求，约 \(seconds) 秒后自动重试。"
            )
        case .invalidResponse:
            issue = DiagnosticIssue(
                source: .lyrics,
                severity: .warning,
                message: "在线歌词响应无法解析",
                recovery: "服务可能临时异常；稍后会自动重试。"
            )
        case .responseTooLarge:
            issue = DiagnosticIssue(
                source: .lyrics,
                severity: .warning,
                message: "在线歌词响应超过 2 MB 上限",
                recovery: "已拒绝异常响应；若持续发生，可在设置中关闭在线歌词。"
            )
        }
        DiagnosticCenter.shared.report(issue)
    }

    private func makeLyricsKey(for state: NowPlayingState) -> LyricsCacheKey {
        LyricsCacheKey(
            identity: state.trackIdentity,
            title: state.title,
            artist: state.artist,
            album: state.album,
            roundedDuration: SafeSeconds.whole(state.duration)
        )
    }

    private static func lyricsByteCount(_ lyrics: Lyrics) -> Int {
        lyrics.lines.reduce(0) { $0 + $1.text.utf8.count }
    }

    private func evictLyricsCacheIfNeeded() {
        while !lyricsCacheOrder.isEmpty
            && (lyricsCacheOrder.count > 64 || lyricsCacheBytes > 8_000_000) {
            let oldest = lyricsCacheOrder.removeFirst()
            if let removed = lyricsCache.removeValue(forKey: oldest) {
                lyricsCacheBytes = max(0, lyricsCacheBytes - Self.lyricsByteCount(removed))
            }
        }
    }

    private func maybeRetryLyrics() {
        guard isLyricsEnabled, state.isPlaying, state.hasTrack, lyrics == nil, lyricsTask == nil else {
            return
        }
        let key = makeLyricsKey(for: state)
        if let retryAt = missRetryAt[key], Date() < retryAt { return }
        fetchLyrics(for: state)
    }

    private func updateLyricLine() {
        guard isLyricsEnabled else {
            setLyricText("歌词已关闭")
            return
        }
        guard state.hasTrack else {
            setLyricText("暂无歌词")
            return
        }
        guard let lyrics else {
            if lyricsTask != nil {
                setLyricText("正在匹配歌词…")
            } else if let lastLyricsFailure {
                setLyricText(Self.lyricStatusText(lastLyricsFailure))
            } else {
                setLyricText("暂无歌词")
            }
            return
        }
        guard !lyrics.instrumental else {
            setLyricText("纯音乐")
            return
        }

        let position = state.currentPosition
        var current: String?
        for line in lyrics.lines {
            if line.time <= position + 0.3 {
                if !line.text.isEmpty { current = line.text }
            } else {
                break
            }
        }

        if let current {
            setLyricText(current)
        } else if let first = lyrics.lines.first {
            setLyricText(position + 1 < first.time ? "♪ 前奏" : first.text)
        } else {
            setLyricText("暂无歌词")
        }
    }

    private func setLyricText(_ text: String) {
        if lyricText != text {
            lyricText = text
        }
    }

    private static func lyricStatusText(_ failure: LyricsFailure) -> String {
        switch failure {
        case .cancelled: return "暂无歌词"
        case .network, .httpStatus: return "歌词服务暂不可用"
        case .rateLimited: return "歌词请求过于频繁"
        case .invalidResponse: return "歌词响应异常"
        case .responseTooLarge: return "歌词响应过大"
        }
    }
}

private extension LyricsFailure {
    var isRetryable: Bool {
        switch self {
        case .network:
            return true
        case let .httpStatus(status):
            return status == 408 || status == 425 || status >= 500
        case .rateLimited, .invalidResponse, .responseTooLarge, .cancelled:
            return false
        }
    }
}
