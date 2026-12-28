import Darwin
import Foundation

/// 零依赖单测入口：`bash scripts/test.sh` 编译并运行（不引入 XCTest/SwiftPM）。
@main
struct IslandCoreTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func approx(_ lhs: Double, _ rhs: Double, _ epsilon: Double = 1e-9) -> Bool {
        abs(lhs - rhs) <= epsilon
    }

    static func main() {
        // MARK: CPU
        let previous = CPUTicksSample(user: 100, system: 50, idle: 850, nice: 0)
        let current = CPUTicksSample(user: 200, system: 100, idle: 1700, nice: 0)
        if let raw = CPUMath.rawUsage(previous: previous, current: current) {
            check(approx(raw, 0.15), "CPU 原始占用率 = 15%")
        } else {
            check(false, "CPU 原始占用率可计算")
        }
        check(CPUMath.rawUsage(previous: previous, current: previous) == nil, "CPU 无进展返回 nil")
        check(
            approx(CPUMath.smoothed(nil, raw: 0.4, elapsed: 1), 0.4),
            "CPU 首次采样不平滑"
        )
        let cpuFactor = CPUMath.smoothingFactor(elapsed: 1, timeConstant: 0.8)
        check(
            approx(
                CPUMath.smoothed(0.5, raw: 0.1, elapsed: 1, timeConstant: 0.8),
                0.5 * cpuFactor + 0.1 * (1 - cpuFactor)
            ),
            "CPU EMA 按真实采样间隔加权"
        )
        let halfStep = CPUMath.smoothed(0.5, raw: 0.1, elapsed: 0.5, timeConstant: 0.8)
        let twoHalfSteps = CPUMath.smoothed(halfStep, raw: 0.1, elapsed: 0.5, timeConstant: 0.8)
        let fullStep = CPUMath.smoothed(0.5, raw: 0.1, elapsed: 1, timeConstant: 0.8)
        check(approx(twoHalfSteps, fullStep), "CPU EMA 时间常数可组合")
        check(
            CPUMath.smoothingFactor(elapsed: 5, timeConstant: 0.8)
                < CPUMath.smoothingFactor(elapsed: 0.5, timeConstant: 0.8),
            "CPU EMA 长间隔更快收敛"
        )
        let idleResetPrevious = CPUTicksSample(user: 1, system: 0, idle: 0, nice: 0)
        let idleResetCurrent = CPUTicksSample(user: 2, system: 0, idle: 0, nice: 0)
        if let raw = CPUMath.rawUsage(previous: idleResetPrevious, current: idleResetCurrent) {
            check(approx(raw, 1.0), "CPU idle 回绕按 0 处理")
        } else {
            check(false, "CPU idle 回绕可计算")
        }
        let wrappedPrevious = CPUTicksSample(
            user: 1000,
            system: 500,
            idle: 4_294_967_195,
            nice: 20
        )
        let wrappedCurrent = CPUTicksSample(
            user: 1100,
            system: 550,
            idle: 50,
            nice: 20
        )
        if let raw = CPUMath.rawUsage(previous: wrappedPrevious, current: wrappedCurrent) {
            check(approx(raw, 150.0 / 301.0), "CPU UInt32 tick 回绕按模计算")
        } else {
            check(false, "CPU UInt32 回绕可计算")
        }
        let allWrappedPrevious = CPUTicksSample(
            user: UInt32.max - 10,
            system: UInt32.max - 5,
            idle: UInt32.max - 20,
            nice: UInt32.max - 1
        )
        let allWrappedCurrent = CPUTicksSample(user: 5, system: 3, idle: 10, nice: 2)
        if let raw = CPUMath.rawUsage(previous: allWrappedPrevious, current: allWrappedCurrent) {
            check(approx(raw, 29.0 / 60.0), "CPU 全字段 UInt32 回绕")
        } else {
            check(false, "CPU 全字段回绕可计算")
        }

        // MARK: Memory
        let counts = MemoryCounts(
            internalPages: 1000,
            purgeablePages: 100,
            wiredPages: 200,
            compressedPages: 50
        )
        let memory = MemoryMath.used(counts: counts, pageSize: 4096, total: 4096 * 2000)
        check(memory.used == 1150 * 4096, "内存 used 字节数")
        check(approx(memory.usage, 0.575), "内存使用率")
        let underflow = MemoryCounts(internalPages: 10, purgeablePages: 100, wiredPages: 0, compressedPages: 0)
        check(MemoryMath.used(counts: underflow, pageSize: 1, total: 100).used == 0, "内存下溢保护")
        let capped = MemoryCounts(internalPages: 1000, purgeablePages: 0, wiredPages: 1000, compressedPages: 1000)
        check(MemoryMath.used(counts: capped, pageSize: 1, total: 500).used == 500, "内存封顶物理内存")

        // MARK: Lyrics
        let lrc = "[00:12.34]Hello\n[00:10][00:20.5]World\n[00:12]NoFraction\n[offset:500]"
        let lines = LyricsParser.parseSynced(lrc)
        check(lines.count == 4, "LRC 行数（多标签展开）")
        if lines.count == 4 {
            check(approx(lines[0].time, 10.5) && lines[0].text == "World", "LRC 多标签与 offset")
            check(approx(lines[1].time, 12.5) && lines[1].text == "NoFraction", "LRC 无小数秒")
            check(approx(lines[2].time, 12.84) && lines[2].text == "Hello", "LRC 厘秒小数")
            check(approx(lines[3].time, 21.0), "LRC 第二标签时间")
        }
        check(lines.map(\.time) == lines.map(\.time).sorted(), "LRC 结果按时间排序")
        check(LyricsParser.parseSynced("[00:05]").isEmpty, "LRC 空文本行跳过")
        check(LyricsParser.parseSynced("no tags at all").isEmpty, "LRC 无标签返回空")
        let trailingTag = LyricsParser.parseSynced("Hello [00:12.34]")
        check(
            trailingTag.count == 1 && trailingTag[0].text == "Hello" && approx(trailingTag[0].time, 12.34),
            "LRC 行尾标签保留文本"
        )
        let inlineOffset = LyricsParser.parseSynced("[00:10]Hi [offset:-200]")
        check(
            inlineOffset.count == 1 && inlineOffset[0].text == "Hi" && approx(inlineOffset[0].time, 10),
            "LRC 行内 offset 不进入文本也不生效"
        )

        // MARK: Lyrics matching
        let liveTitle = LyricsMatcher.canonicalTitle("Live Forever")
        let liveQualifier = LyricsMatcher.canonicalTitle("Forever (Live)")
        check(liveTitle != liveQualifier, "标题开头 Live 不当作版本后缀")
        check(
            LyricsMatcher.canonicalTitle("Forever (Live)") == LyricsMatcher.canonicalTitle("Forever - Live"),
            "括号与尾缀 Live 规范化一致"
        )
        check(
            LyricsMatcher.canonicalTitle("晴天 (现场版)") == LyricsMatcher.canonicalTitle("晴天现场版"),
            "中文紧邻版本后缀可识别"
        )
        check(LyricsMatcher.artistMatches(expected: "Artist", candidate: "Artist & Guest"), "歌手 & 合作者匹配")
        check(LyricsMatcher.artistMatches(expected: "The Beatles", candidate: "Beatles"), "歌手可选冠词匹配")

        // MARK: Track identity
        let pipeA = TrackIdentity(stableID: nil, title: "A|B", artist: "C", album: "D")
        let pipeB = TrackIdentity(stableID: nil, title: "A", artist: "B|C", album: "D")
        check(pipeA != pipeB, "曲目身份不受竖线分隔符碰撞影响")
        let reusedIDA = TrackIdentity(stableID: "id", title: "Song A", artist: "Artist", album: "Album")
        let reusedIDB = TrackIdentity(stableID: "id", title: "Song B", artist: "Artist", album: "Album")
        check(reusedIDA != reusedIDB, "稳定 ID 复用时元数据仍区分曲目")

        let lyricsKeyA = LyricsCacheKey(
            identity: pipeA,
            title: "Intro",
            artist: "X",
            album: "Album A",
            roundedDuration: 60
        )
        let lyricsKeyB = LyricsCacheKey(
            identity: pipeA,
            title: "Intro",
            artist: "X",
            album: "Album B",
            roundedDuration: 60
        )
        check(lyricsKeyA != lyricsKeyB, "歌词缓存键包含专辑")

        let combining = "a" + String(repeating: "\u{0301}", count: 2000)
        check(
            BoundedText.prefixUTF8(combining, maxBytes: 16).utf8.count <= 16,
            "文本截断限制 UTF-8 字节数"
        )
        let manyLines = String(repeating: "x\n", count: 10_000)
        let boundedLines = BoundedText.lines(
            manyLines,
            maxLines: 2000,
            maxLineBytes: 1024,
            maxTotalBytes: 4096
        )
        check(boundedLines.count <= 2000, "换行拆分受行数上限约束")
        check(
            boundedLines.reduce(0) { $0 + $1.utf8.count } <= 4096,
            "换行拆分受总字节上限约束"
        )
        let jsonArray = "[" + (0..<100).map { "{\"i\":\($0)}" }.joined(separator: ",") + "]"
        let firstElements = BoundedJSON.arrayElements(
            Data(jsonArray.utf8),
            maxItems: 5
        )
        check(firstElements?.count == 5, "JSON 搜索数组只解码前 N 项")
        check(
            firstElements.map { elements in
                elements.count == 5
                    && String(data: elements[1], encoding: .utf8)?.contains("\"i\":1") == true
            } ?? false,
            "JSON 搜索元素边界保持独立"
        )
        check(
            BoundedJSON.arrayElements(Data("[{\"i\":1}".utf8), maxItems: 5) == nil,
            "截断的 JSON 数组被拒绝"
        )

        // MARK: Polling and seek
        check(
            PollingBackoff.failureDelay(consecutiveFailures: 1) == 1
                && PollingBackoff.failureDelay(consecutiveFailures: 4) == 8
                && PollingBackoff.failureDelay(consecutiveFailures: 9) == 30,
            "媒体失败指数退避封顶"
        )
        check(
            PollingBackoff.idleDelay(emptyPolls: 3) == 0
                && PollingBackoff.idleDelay(emptyPolls: 4) == 2
                && PollingBackoff.idleDelay(emptyPolls: 5) == 4
                && PollingBackoff.idleDelay(emptyPolls: 6) == 8,
            "无播放空轮询逐级退避"
        )
        check(
            PlaybackSeek.confirmed(
                target: 40,
                reportedElapsed: 41,
                duration: 180,
                playbackRate: 1
            ),
            "seek 上报接近目标确认成功"
        )
        check(
            !PlaybackSeek.confirmed(
                target: 40,
                reportedElapsed: 12,
                duration: 180,
                playbackRate: 1
            ),
            "seek 上报仍停在旧位置判定失败"
        )

        // MARK: Diagnostics and status
        var hoverState = HoverHysteresis(grace: 0.45)
        check(
            hoverState.shouldHover(
                isExpanded: false,
                pointerInCompact: true,
                pointerInExpanded: false,
                now: 0
            ),
            "悬停滞回：收起态进入 compact 展开"
        )
        check(
            hoverState.shouldHover(
                isExpanded: true,
                pointerInCompact: true,
                pointerInExpanded: false,
                now: 0.05
            ),
            "悬停滞回：过渡宽限内保持展开"
        )
        check(
            !hoverState.shouldHover(
                isExpanded: true,
                pointerInCompact: true,
                pointerInExpanded: false,
                now: 0.55
            ),
            "悬停滞回：compact-only 超时收起"
        )
        check(
            !hoverState.shouldHover(
                isExpanded: false,
                pointerInCompact: true,
                pointerInExpanded: false,
                now: 0.6
            ),
            "悬停滞回：未离开 compact 不重复展开"
        )
        check(
            !hoverState.shouldHover(
                isExpanded: false,
                pointerInCompact: false,
                pointerInExpanded: false,
                now: 0.7
            ),
            "悬停滞回：离开 compact 后解除闩锁"
        )
        check(
            hoverState.shouldHover(
                isExpanded: false,
                pointerInCompact: true,
                pointerInExpanded: false,
                now: 0.8
            ),
            "悬停滞回：解除后重新进入可展开"
        )
        check(
            StatusSummaryFormatter.percentage(.nan) == "0%",
            "状态摘要 NaN 百分比收敛"
        )
        check(
            StatusSummaryFormatter.text(
                mode: .music,
                cpuUsage: 1,
                memoryUsage: 0.5,
                trackTitle: "Song",
                isPlaying: false,
                bluetoothName: nil,
                networkTitle: nil
            ) == "已暂停 Song",
            "状态摘要区分暂停文案"
        )
        check(
            GlassEffectContract.requiredSelectors.contains("setStyle:")
                && GlassEffectContract.requiredSelectors.contains("setCornerRadius:"),
            "玻璃 API 必需 selector 契约"
        )

        // MARK: Geometry
        let spec = IslandFrameMath.Spec(
            leftWidth: 228,
            rightWidth: 228,
            cameraGap: 179,
            height: 200,
            centerX: 735,
            screenMinX: 0,
            screenMaxX: 1470,
            screenMaxY: 956
        )
        let frame = IslandFrameMath.frame(spec)
        check(frame.width == 635, "几何宽度 = 左 + 缺口 + 右")
        check(frame.origin.y == 756, "几何贴顶")
        check(approx(Double(frame.origin.x + 228 + 179 / 2), 735), "相机缺口中心对齐 centerX")
        let clampedSpec = IslandFrameMath.Spec(
            leftWidth: 228,
            rightWidth: 228,
            cameraGap: 179,
            height: 200,
            centerX: 10,
            screenMinX: 0,
            screenMaxX: 1470,
            screenMaxY: 956
        )
        check(IslandFrameMath.frame(clampedSpec).origin.x == 2, "几何左边界夹取")

        let clampedFloating = IslandFrameMath.frame(clampedSpec)
        check(approx(Double(clampedFloating.minX), 2), "悬浮几何保留左边界夹取")

        let compactSpec = IslandFrameMath.Spec(
            leftWidth: 128,
            rightWidth: 128,
            cameraGap: 179,
            height: 32,
            centerX: 735,
            screenMinX: 0,
            screenMaxX: 1470,
            screenMaxY: 956
        )
        let compact = IslandFrameMath.frame(compactSpec)
        let container = IslandFrameMath.containerFrame(
            compact: compact,
            floating: frame,
            shadowPadding: 24
        )
        check(
            approx(Double(container.minX), 393.5) && approx(Double(container.minY), 732)
                && approx(Double(container.width), 683) && approx(Double(container.maxY), 956),
            "悬浮容器保留顶边并容纳阴影"
        )
        let hover = IslandFrameMath.hoverFrame(compact: compact, floating: frame)
        check(
            approx(Double(hover.minX), 417.5) && approx(Double(hover.minY), 756)
                && approx(Double(hover.width), 635) && approx(Double(hover.maxY), 956),
            "悬停范围覆盖悬浮间隙"
        )
        check(hover.contains(compact) && hover.contains(frame), "悬停范围包含收起岛与玻璃胶囊")

        // MARK: 圆角命中
        let rounded = CGRect(x: 0, y: 0, width: 100, height: 40)
        check(
            IslandFrameMath.roundedContains(rounded, radius: 10, point: CGPoint(x: 50, y: 20)),
            "圆角命中：中心"
        )
        check(
            IslandFrameMath.roundedContains(rounded, radius: 10, point: CGPoint(x: 10, y: 20)),
            "圆角命中：直边"
        )
        check(
            !IslandFrameMath.roundedContains(rounded, radius: 10, point: CGPoint(x: 1, y: 1)),
            "圆角命中：角落被切掉"
        )
        check(
            !IslandFrameMath.roundedContains(rounded, radius: 10, point: CGPoint(x: 101, y: 20)),
            "圆角命中：矩形外"
        )
        check(
            IslandFrameMath.roundedContains(rounded, radius: 0, point: CGPoint(x: 1, y: 1)),
            "圆角命中：半径为 0 退化为矩形"
        )
        check(
            IslandFrameMath.roundedContains(rounded, radius: 100, point: CGPoint(x: 8, y: 4)),
            "圆角命中：半径超过半高时夹取"
        )
        check(
            !IslandFrameMath.roundedContains(rounded, radius: 100, point: CGPoint(x: 7.9, y: 4)),
            "圆角命中：夹取后的弧外拒绝"
        )
        let narrowSpec = IslandFrameMath.Spec(
            leftWidth: 176,
            rightWidth: 176,
            cameraGap: 179,
            height: 32,
            centerX: 150,
            screenMinX: 0,
            screenMaxX: 300,
            screenMaxY: 200
        )
        let narrowFrame = IslandFrameMath.frame(narrowSpec)
        check(
            narrowFrame.width <= 296
                && narrowFrame.minX >= 0
                && narrowFrame.maxX <= 300,
            "极窄屏几何缩宽并留在屏内"
        )
        let narrowLimit = IslandLayout.maximumVisibleWidth(screenWidth: 300)
        let narrowMusic = IslandLayout.dimensions(
            mode: .music,
            expanded: false,
            cameraGap: 179,
            barHeight: 32,
            maxWidth: narrowLimit
        )
        check(
            approx(Double(narrowMusic.width), Double(narrowLimit)),
            "极窄屏布局按可见宽度等比缩放"
        )

        // MARK: Safe seconds
        check(SafeSeconds.clamped(.nan) == 0, "时长收敛：NaN → 0")
        check(SafeSeconds.clamped(.infinity) == 0, "时长收敛：inf → 0")
        check(SafeSeconds.clamped(-5) == 0, "时长收敛：负数 → 0")
        check(SafeSeconds.clamped(1e19) == 86_400, "时长收敛：超大值封顶")
        check(SafeSeconds.whole(1e19) == 86_400, "整数秒：超大值不触发陷阱")
        check(SafeSeconds.whole(.nan) == 0, "整数秒：NaN → 0")

        // MARK: Presentation
        check(PresentationStyle(rawValue: "floating") == .floating, "形态：悬浮可解析")
        check(PresentationStyle(rawValue: "statusItem") == .statusItem, "形态：状态栏可解析")
        check(PresentationStyle(rawValue: "bogus") == nil, "形态：非法值由调用方回退")
        check(
            PresentationPolicy.showsIslandPanel(style: .floating, userHidden: false, expanded: false),
            "形态：悬浮常驻面板"
        )
        check(
            !PresentationPolicy.showsIslandPanel(style: .statusItem, userHidden: false, expanded: false),
            "形态：嵌入紧凑不显示面板"
        )
        check(
            PresentationPolicy.showsIslandPanel(style: .statusItem, userHidden: false, expanded: true),
            "形态：嵌入展开显示面板"
        )
        check(
            !PresentationPolicy.showsIslandPanel(style: .statusItem, userHidden: true, expanded: true),
            "形态：用户隐藏优先于展开"
        )
        check(
            PresentationPolicy.allowsHoverExpansion(style: .floating, hoverEnabled: true),
            "悬停展开：悬浮形态且开关开启时允许"
        )
        check(
            !PresentationPolicy.allowsHoverExpansion(style: .floating, hoverEnabled: false),
            "悬停展开：开关关闭时禁止"
        )
        check(
            !PresentationPolicy.allowsHoverExpansion(style: .statusItem, hoverEnabled: true),
            "悬停展开：嵌入形态不使用悬停展开"
        )

        // MARK: Scrubber
        check(approx(ScrubberMath.fraction(x: 50, width: 200), 0.25), "拖动比例")
        check(ScrubberMath.fraction(x: -10, width: 200) == 0, "拖动比例下限")
        check(ScrubberMath.fraction(x: 300, width: 200) == 1, "拖动比例上限")
        check(ScrubberMath.fraction(x: 10, width: 0) == 0, "拖动宽度为 0")
        check(approx(ScrubberMath.time(fraction: 0.25, duration: 200), 50), "拖动映射时间")
        check(ScrubberMath.time(fraction: 0.5, duration: 0) == 0, "时长为 0 返回 0")

        // MARK: Battery
        check(
            BatteryLevelMath.resolve(single: 40, combined: 90, left: 10, right: 20, caseLevel: 30) == 90,
            "电量优先 combined"
        )
        check(
            BatteryLevelMath.resolve(single: 40, combined: 0, left: 10, right: 20, caseLevel: 30) == 40,
            "电量优先 single"
        )
        check(
            BatteryLevelMath.resolve(single: 0, combined: 0, left: 10, right: 20, caseLevel: 30) == 20,
            "电量左右取最大"
        )
        check(
            BatteryLevelMath.resolve(single: nil, combined: nil, left: nil, right: nil, caseLevel: 30) == 30,
            "电量回退 case"
        )
        check(
            BatteryLevelMath.resolve(single: 0, combined: 0, left: 0, right: 0, caseLevel: 0) == nil,
            "电量 0 视为未知"
        )
        check(
            BatteryLevelMath.resolve(single: 200, combined: nil, left: nil, right: nil, caseLevel: nil) == nil,
            "电量 >100 无效"
        )

        // MARK: Mode
        let base = ModeResolver.Input(
            style: .auto,
            bluetoothStartedAt: nil,
            powerStartedAt: nil,
            networkStartedAt: nil,
            hasTrack: false,
            isPlaying: false,
            currentMode: .system,
            isExpanded: false
        )
        check(ModeResolver.resolve(base) == .system, "模式 auto 空闲回落 system")
        var playing = base
        playing.hasTrack = true
        playing.isPlaying = true
        check(ModeResolver.resolve(playing) == .music, "模式 auto 播放时 music")
        var pausedExpanded = base
        pausedExpanded.hasTrack = true
        pausedExpanded.currentMode = .music
        pausedExpanded.isExpanded = true
        check(ModeResolver.resolve(pausedExpanded) == .music, "模式 auto 暂停但展开保持 music")
        var transient = base
        transient.style = .system
        transient.bluetoothStartedAt = Date(timeIntervalSince1970: 1)
        check(ModeResolver.resolve(transient) == .bluetooth, "模式瞬时提示优先")
        var latest = base
        latest.powerStartedAt = Date(timeIntervalSince1970: 100)
        latest.networkStartedAt = Date(timeIntervalSince1970: 200)
        check(ModeResolver.resolve(latest) == .network, "模式最近提示胜出")
        var musicLock = base
        musicLock.style = .music
        check(ModeResolver.resolve(musicLock) == .music, "模式锁定 music")

        // MARK: Settings
        let suiteName = "mac-island-tests-\(UUID().uuidString)"
        if let testDefaults = UserDefaults(suiteName: suiteName) {
            testDefaults.removePersistentDomain(forName: suiteName)
            MainActor.assumeIsolated {
                let settings = AppSettings(defaults: testDefaults)
                check(settings.hoverExpandEnabled, "设置：悬停展开默认开启")
                settings.hoverExpandEnabled = false
                let reloaded = AppSettings(defaults: testDefaults)
                check(!reloaded.hoverExpandEnabled, "设置：悬停展开关闭状态持久化")
                reloaded.hoverExpandEnabled = true
                let reenabled = AppSettings(defaults: testDefaults)
                check(reenabled.hoverExpandEnabled, "设置：悬停展开可重新开启")
            }
            testDefaults.removePersistentDomain(forName: suiteName)
        } else {
            check(false, "设置：可创建隔离 UserDefaults")
        }

        print(failures == 0 ? "ALL TESTS PASSED" : "\(failures) TEST(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
