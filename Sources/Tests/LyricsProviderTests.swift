import Foundation

@main
struct LyricsProviderTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func main() async {
        let empty = await LyricsProvider.fetchOutcome(
            title: "   ",
            artist: "Artist",
            album: "Album",
            duration: 120
        )
        check(
            empty.lyrics == nil && empty.failure == nil,
            "歌词空标题不发请求也不报服务错误"
        )

        let cancelledTask = Task { () -> LyricsFetchOutcome in
            withUnsafeCurrentTask { task in
                task?.cancel()
            }
            return await LyricsProvider.fetchOutcome(
                title: "Song",
                artist: "Artist",
                album: "Album",
                duration: 120
            )
        }
        let cancelled = await cancelledTask.value
        check(cancelled.failure == .cancelled, "歌词任务取消分类不误报网络错误")

        print(failures == 0 ? "ALL SERVICE TESTS PASSED" : "\(failures) SERVICE TEST(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
