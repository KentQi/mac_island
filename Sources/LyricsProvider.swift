import Foundation

struct Lyrics: Equatable {
    let lines: [LyricLine]
    let instrumental: Bool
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

    /// 只放行 lrclib.net 的重定向，其余一律取消，避免查询被劫持到第三方。
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let url = request.url
            let host = url?.host?.lowercased()
            let scheme = url?.scheme?.lowercased()
            let port = url?.port
            // 只放行 https 且为默认端口的 lrclib.net，避免降级或异常端口。
            if host == "lrclib.net", scheme == "https", port == nil || port == 443 {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    /// ephemeral 会话并关闭 URLCache：查询 URL（歌名 / 歌手）不会写入本地缓存。
    /// 刻意不做证书固定：lrclib.net 证书轮换频繁，固定会导致更新后歌词失效；
    /// 依赖系统 TLS 信任链（已在 README 隐私说明中披露）。
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.4"
        return "MacIsland/\(version) (macOS)"
    }

    static func fetch(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) async -> Lyrics? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        // 时长先收敛到有限区间，避免 NaN / 无穷进入请求参数与行时间计算。
        let duration = duration.isFinite ? min(max(duration, 0), 86_400) : 0

        guard !title.isEmpty else { return nil }

        if let response = await exactLookup(title: title, artist: artist, album: album, duration: duration) {
            guard !Task.isCancelled else { return nil }
            if let lyrics = makeLyrics(from: response, fallbackDuration: duration) {
                return lyrics
            }
        }
        guard !Task.isCancelled else { return nil }

        // 精确接口失败时稍等再搜索，避免连发请求触发限流；任务被取消则立即放弃。
        do {
            try await Task.sleep(nanoseconds: 350_000_000)
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        let query = artist.isEmpty ? title : "\(title) \(artist)"
        guard let results = await search(query: query) else { return nil }
        guard !Task.isCancelled else { return nil }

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
                return lyrics
            }
        }
        return nil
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
    ) async -> Response? {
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
        guard let url = components?.url else { return nil }
        return await decode(Response.self, from: url)
    }

    private static func search(query: String) async -> [Response]? {
        var components = URLComponents(string: "https://lrclib.net/api/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else { return nil }
        guard
            let data = await requestData(from: url),
            let elements = BoundedJSON.arrayElements(data, maxItems: 20)
        else {
            return nil
        }

        var responses: [Response] = []
        responses.reserveCapacity(elements.count)
        for element in elements {
            guard let response = try? JSONDecoder().decode(Response.self, from: element) else {
                return nil
            }
            responses.append(response)
        }
        return responses
    }

    private static func decode<T: Decodable>(_ type: T.Type, from url: URL) async -> T? {
        guard let data = await requestData(from: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func requestData(from url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            if http.expectedContentLength > Int64(maxResponseBytes) {
                return nil
            }
            guard data.count <= maxResponseBytes else { return nil }
            return data
        } catch {
            return nil
        }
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
