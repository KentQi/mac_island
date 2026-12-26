import AppKit
import SwiftUI

/// 状态栏按钮里的 SwiftUI 内容不应吞掉按钮点击；命中测试交回 NSButton。
final class StatusItemPassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 嵌入状态栏时按钮里的紧凑摘要；只读展示，不参与悬浮胶囊的布局与命中。
struct StatusItemSummaryView: View {
    @ObservedObject var model: IslandViewModel
    @ObservedObject var monitor: StatsMonitor
    @ObservedObject var nowPlaying: NowPlayingService

    var body: some View {
        HStack(spacing: 7) {
            content
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Capsule(style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0.66), Color.black.opacity(0.48)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )
        )
        .padding(.vertical, 2)
        .padding(.horizontal, 1)
        .foregroundStyle(Color.white.opacity(0.92))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private var content: some View {
        switch model.mode {
        case .system:
            metric(
                symbol: "cpu",
                value: percentage(monitor.cpuUsage),
                tint: WingPalette.cpu(monitor.cpuUsage)
            )
            divider
            metric(
                symbol: "memorychip",
                value: percentage(monitor.memoryUsage),
                tint: WingPalette.memory(monitor.memoryUsage)
            )

        case .music:
            Image(systemName: musicSymbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(WingPalette.music)
            Text(nowPlaying.state.title.isEmpty ? "Mac Island" : nowPlaying.state.title)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .lineLimit(1)
                .truncationMode(.tail)

        case .bluetooth:
            event(
                symbol: model.bluetoothBanner?.symbol ?? "dot.radiowaves.left.and.right",
                title: model.bluetoothBanner?.name ?? "蓝牙"
            )

        case .power:
            event(symbol: "powerplug.fill", title: "电源已连接")

        case .network:
            event(
                symbol: model.networkBanner?.symbol ?? "wifi",
                title: model.networkBanner?.title ?? "网络"
            )
        }
    }

    private func metric(symbol: String, value: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var musicSymbol: String {
        if !nowPlaying.state.hasTrack {
            return "music.note"
        }
        return nowPlaying.state.isPlaying ? "music.note" : "pause.fill"
    }

    private func event(symbol: String, title: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 11)
    }

    private func percentage(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private var accessibilityText: String {
        switch model.mode {
        case .system:
            return "CPU \(percentage(monitor.cpuUsage))，内存 \(percentage(monitor.memoryUsage))"
        case .music:
            guard nowPlaying.state.hasTrack else { return "Mac Island" }
            return nowPlaying.state.isPlaying
                ? "正在播放 \(nowPlaying.state.title)"
                : "已暂停 \(nowPlaying.state.title)"
        case .bluetooth:
            return "蓝牙 \(model.bluetoothBanner?.name ?? "已连接")"
        case .power:
            return "电源已连接"
        case .network:
            return model.networkBanner?.title ?? "网络状态"
        }
    }
}

enum StatusItemMetrics {
    static func width(for mode: IslandMode) -> CGFloat {
        switch mode {
        // 两项同时为 100% 时内容约需 134pt，保留少量余量避免截断。
        case .system: return 138
        case .music: return 168
        case .bluetooth, .power, .network: return 146
        }
    }
}
