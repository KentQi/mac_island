import Foundation

struct Lyrics: Equatable {
    let lines: [LyricLine]
    let instrumental: Bool
}

enum LyricsFailure: Error, Equatable, Sendable {
    case cancelled
    case network
    case httpStatus(Int)
    case rateLimited(retryAfter: TimeInterval?)
    case invalidResponse
    case responseTooLarge
}

struct LyricsFetchOutcome: Sendable {
    let lyrics: Lyrics?
    let failure: LyricsFailure?
}

enum LyricsProvider {
    private static let maxResponseBytes = 2_000_000

    private struct Response: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private final class RequestDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var session: URLSession?
        private var task: URLSessionTask?
        private var continuation: CheckedContinuation<Result<Data, LyricsFailure>, Never>?
        private var terminalResult: Result<Data, LyricsFailure>?

        func attach(session: URLSession, task: URLSessionTask) {
            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                task.cancel()
                session.invalidateAndCancel()
                return
            }
            self.session = session
            self.task = task
            lock.unlock()
        }

        func start(_ continuation: CheckedContinuation<Result<Data, LyricsFailure>, Never>) {
            lock.lock()
            let result = terminalResult
            if result == nil {
                self.continuation = continuation
            }
            lock.unlock()

            if let result {
                continuation.resume(returning: result)
            }
        }

        func resume() {
            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                return
            }
            let task = self.task
            lock.unlock()
            task?.resume()
        }

        func cancel() {
            finish(.failure(.cancelled), cancelTask: true)
        }

        private func isFinished() -> Bool {
            lock.lock()
            let finished = terminalResult != nil
            lock.unlock()
            return finished
        }

        private func finish(_ result: Result<Data, LyricsFailure>, cancelTask: Bool) {
            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                return
            }
            terminalResult = result
            let continuation = self.continuation
            self.continuation = nil
            let session = self.session
            self.session = nil
            let task = self.task
            self.task = nil
            buffer = Data()
            lock.unlock()

            if cancelTask {
                task?.cancel()
                session?.invalidateAndCancel()
            } else {
                session?.finishTasksAndInvalidate()
            }
            continuation?.resume(returning: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard !isFinished() else {
                completionHandler(nil)
                return
            }
            guard LyricsProvider.isAllowedURL(response.url),
                  LyricsProvider.isAllowedURL(request.url) else {
                completionHandler(nil)
                finish(.failure(.invalidResponse), cancelTask: true)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard !isFinished() else {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse,
                  LyricsProvider.isAllowedURL(http.url) else {
                completionHandler(.cancel)
                finish(.failure(.invalidResponse), cancelTask: true)
                return
            }

            switch http.statusCode {
            case 200..<300:
                let expectedLength = http.expectedContentLength
                guard expectedLength <= Int64(LyricsProvider.maxResponseBytes) else {
                    completionHandler(.cancel)
                    finish(.failure(.responseTooLarge), cancelTask: true)
                    return
                }
                if expectedLength > 0 {
                    lock.lock()
                    if terminalResult == nil, buffer.isEmpty {
                        buffer.reserveCapacity(Int(expectedLength))
                    }
                    lock.unlock()
                }
                completionHandler(.allow)
            case 429:
                let retryAfter = LyricsProvider.parseRetryAfter(
                    http.value(forHTTPHeaderField: "Retry-After")
                )
                completionHandler(.cancel)
                finish(.failure(.rateLimited(retryAfter: retryAfter)), cancelTask: true)
            default:
                completionHandler(.cancel)
                finish(.failure(.httpStatus(http.statusCode)), cancelTask: true)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            guard !data.isEmpty else { return }

            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                return
            }
            let (newCount, overflow) = buffer.count.addingReportingOverflow(data.count)
            guard !overflow, newCount <= LyricsProvider.maxResponseBytes else {
                lock.unlock()
                finish(.failure(.responseTooLarge), cancelTask: true)
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            if let error {
                finish(.failure(Self.classify(error)), cancelTask: false)
                return
            }

            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                return
            }
            let data = buffer
            buffer = Data()
            lock.unlock()
            finish(.success(data), cancelTask: false)
        }

        private static func classify(_ error: Error) -> LyricsFailure {
            if error is CancellationError {
                return .cancelled
            }
            if let failure = error as? LyricsFailure {
                return failure
            }
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else {
                return .network
            }
            switch URLError.Code(rawValue: nsError.code) {
            case .cancelled:
                return .cancelled
            case .badURL, .unsupportedURL, .cannotParseResponse, .badServerResponse,
                 .httpTooManyRedirects:
                return .invalidResponse
            default:
                return .network
            }
        }
    }

    /// 每个请求使用独立 ephemeral 会话并在结束时 invalidate，查询 URL 不会写入本地缓存。
    /// 刻意不做证书固定：lrclib.net 证书轮换频繁，固定会导致更新后歌词失效；
    /// 依赖系统 TLS 信任链（已在 README 隐私说明中披露）。
    private static func makeSession(delegate: RequestDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.5"
        return "MacIsland/\(version) (macOS)"
    }

    private static func isAllowedURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "lrclib.net" else {
            return false
        }
        return url.port == nil || url.port == 443
    }

    private static func parseRetryAfter(_ headerValue: String?) -> TimeInterval? {
        guard let headerValue else { return nil }
        let value = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        if let seconds = TimeInterval(value), seconds.isFinite {
            return clampRetryAfter(seconds)
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
            "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            formatter.isLenient = false
            if let date = formatter.date(from: value) {
                return clampRetryAfter(date.timeIntervalSinceNow)
            }
        }
        return nil
    }

    private static func clampRetryAfter(_ interval: TimeInterval) -> TimeInterval {
        min(max(interval, 1), 300)
    }

    private static func failureOutcome(_ failure: LyricsFailure) -> LyricsFetchOutcome {
        LyricsFetchOutcome(lyrics: nil, failure: failure)
    }

    static func fetch(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) async -> Lyrics? {
        await fetchOutcome(
            title: title,
            artist: artist,
            album: album,
            duration: duration
        ).lyrics
    }

    static func fetchOutcome(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) async -> LyricsFetchOutcome {
        guard !Task.isCancelled else { return failureOutcome(.cancelled) }

        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        // 时长先收敛到有限区间，避免 NaN / 无穷进入请求参数与行时间计算。
        let duration = duration.isFinite ? min(max(duration, 0), 86_400) : 0

        guard !title.isEmpty else {
            return LyricsFetchOutcome(lyrics: nil, failure: nil)
        }

        let exactResult = await exactLookup(
            title: title,
            artist: artist,
            album: album,
            duration: duration
        )
        guard !Task.isCancelled else { return failureOutcome(.cancelled) }

        switch exactResult {
        case .success(let response):
            if let lyrics = makeLyrics(from: response, fallbackDuration: duration) {
                if Task.isCancelled { return failureOutcome(.cancelled) }
                return LyricsFetchOutcome(lyrics: lyrics, failure: nil)
            }
        case .failure(.httpStatus(404)):
            break
        case .failure(let failure):
            return failureOutcome(failure)
        }
        guard !Task.isCancelled else { return failureOutcome(.cancelled) }

        // 精确接口失败时稍等再搜索，避免连发请求触发限流；任务被取消则立即放弃。
        do {
            try await Task.sleep(nanoseconds: 350_000_000)
        } catch {
            return failureOutcome(.cancelled)
        }
        guard !Task.isCancelled else { return failureOutcome(.cancelled) }

        let query = artist.isEmpty ? title : "\(title) \(artist)"
        let searchResult = await search(query: query)
        guard !Task.isCancelled else { return failureOutcome(.cancelled) }

        let results: [Response]
        switch searchResult {
        case .success(let value):
            results = value
        case .failure(let failure):
            return failureOutcome(failure)
        }

        let sorted = results.prefix(20).sorted { lhs, rhs in
            let lhsSynced = !(lhs.syncedLyrics ?? "").isEmpty
            let rhsSynced = !(rhs.syncedLyrics ?? "").isEmpty
            if lhsSynced != rhsSynced { return lhsSynced }
            let lhsDelta = abs((lhs.duration ?? 0) - duration)
            let rhsDelta = abs((rhs.duration ?? 0) - duration)
            return lhsDelta < rhsDelta
        }

        let verified = sorted.filter { matches($0, title: title, artist: artist) }
        for response in verified {
            if let lyrics = makeLyrics(from: response, fallbackDuration: duration) {
                if Task.isCancelled { return failureOutcome(.cancelled) }
                return LyricsFetchOutcome(lyrics: lyrics, failure: nil)
            }
        }
        return LyricsFetchOutcome(lyrics: nil, failure: nil)
    }

    /// 搜索兜底时优先接受标题/歌手匹配的结果，避免把翻唱或现场版歌词配到当前歌曲。
    private static func matches(_ response: Response, title: String, artist: String) -> Bool {
        let expectedTitle = LyricsMatcher.canonicalTitle(title)
        let resultTitle = LyricsMatcher.canonicalTitle(response.trackName ?? "")

        guard !expectedTitle.base.isEmpty, !resultTitle.base.isEmpty else { return false }
        guard expectedTitle.base == resultTitle.base,
              expectedTitle.versions == resultTitle.versions else {
            return false
        }

        return LyricsMatcher.artistMatches(expected: artist, candidate: response.artistName ?? "")
    }

    // MARK: - Requests

    private static func exactLookup(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) async -> Result<Response, LyricsFailure> {
        var components = URLComponents(string: "https://lrclib.net/api/get")
        var items = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if !album.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: album))
        }
        if duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        components?.queryItems = items
        guard let url = components?.url else { return .failure(.invalidResponse) }
        return await decode(Response.self, from: url)
    }

    private static func search(query: String) async -> Result<[Response], LyricsFailure> {
        var components = URLComponents(string: "https://lrclib.net/api/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else { return .failure(.invalidResponse) }

        let dataResult = await requestData(from: url)
        guard !Task.isCancelled else { return .failure(.cancelled) }

        let data: Data
        switch dataResult {
        case .success(let value):
            data = value
        case .failure(let failure):
            return .failure(failure)
        }

        guard let elements = BoundedJSON.arrayElements(data, maxItems: 20) else {
            return .failure(.invalidResponse)
        }

        var responses: [Response] = []
        responses.reserveCapacity(elements.count)
        for element in elements {
            do {
                responses.append(try JSONDecoder().decode(Response.self, from: element))
            } catch {
                if Task.isCancelled { return .failure(.cancelled) }
                return .failure(.invalidResponse)
            }
        }
        return .success(responses)
    }

    private static func decode<T: Decodable>(
        _ type: T.Type,
        from url: URL
    ) async -> Result<T, LyricsFailure> {
        let dataResult = await requestData(from: url)
        guard !Task.isCancelled else { return .failure(.cancelled) }

        let data: Data
        switch dataResult {
        case .success(let value):
            data = value
        case .failure(let failure):
            return .failure(failure)
        }

        do {
            let decoded = try JSONDecoder().decode(type, from: data)
            if Task.isCancelled { return .failure(.cancelled) }
            return .success(decoded)
        } catch {
            if Task.isCancelled { return .failure(.cancelled) }
            return .failure(.invalidResponse)
        }
    }

    private static func requestData(from url: URL) async -> Result<Data, LyricsFailure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard isAllowedURL(url) else { return .failure(.invalidResponse) }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let delegate = RequestDelegate()
        let session = makeSession(delegate: delegate)
        let task = session.dataTask(with: request)
        delegate.attach(session: session, task: task)

        let result: Result<Data, LyricsFailure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.start(continuation)
                delegate.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
        return Task.isCancelled ? .failure(.cancelled) : result
    }

    // MARK: - Parsing

    private static func makeLyrics(from response: Response, fallbackDuration: TimeInterval) -> Lyrics? {
        if response.instrumental == true {
            return Lyrics(lines: [], instrumental: true)
        }

        if let synced = response.syncedLyrics, !synced.isEmpty {
            let lines = LyricsParser.parseSynced(synced)
            if !lines.isEmpty {
                return Lyrics(lines: lines, instrumental: false)
            }
        }

        guard let plain = response.plainLyrics else { return nil }
        let rawLines = BoundedText.lines(
            plain,
            maxLines: 2000,
            maxLineBytes: 1024,
            maxTotalBytes: 2_000_000
        ).filter { !$0.isEmpty }

        guard !rawLines.isEmpty else { return nil }

        // 已知歌曲时长时严格在歌曲内铺排；仅完全未知时才使用每行约 3 秒的估算。
        var reportedDuration: Double?
        if let reported = response.duration, reported.isFinite {
            let clampedReported = min(max(reported, 0), 86_400)
            if clampedReported > 0 { reportedDuration = clampedReported }
        }

        let duration: Double
        if fallbackDuration > 0 {
            duration = fallbackDuration
        } else if let reportedDuration {
            duration = reportedDuration
        } else {
            duration = max(30, Double(rawLines.count) * 3)
        }

        let start = min(max(2, duration * 0.05), duration * 0.2)
        let end = max(start, min(duration, max(start + 1, duration * 0.92)))
        let step = rawLines.count > 1 ? (end - start) / Double(rawLines.count - 1) : 0

        let lines = rawLines.enumerated().map { index, text in
            LyricLine(time: start + Double(index) * step, text: text)
        }
        return Lyrics(lines: lines, instrumental: false)
    }
}
