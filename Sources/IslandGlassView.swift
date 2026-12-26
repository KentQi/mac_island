import AppKit
import SwiftUI

struct IslandGlassBackground: View {
    let progress: CGFloat
    let cornerRadius: CGFloat
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var clampedProgress: CGFloat {
        min(max(progress, 0), 1)
    }

    var body: some View {
        ZStack {
            if reduceTransparency {
                LinearGradient(
                    colors: [Color(white: 0.09), Color(white: 0.025)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else if #available(macOS 26.0, *) {
                NativeIslandGlass(
                    cornerRadius: cornerRadius,
                    interactive: !reduceMotion
                )
                Color.black.opacity(0.03)
            } else {
                LegacyIslandGlass(cornerRadius: cornerRadius)
                Color.black.opacity(0.10)
                tint.opacity(Double(clampedProgress) * 0.10)
                Color.white.opacity(0.02)
                if !reduceMotion {
                    IslandGlassSheen(progress: clampedProgress)
                }
            }

            LinearGradient(
                colors: [.clear, Color.white.opacity(0.09), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct IslandGlassSheen: View {
    let progress: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let bandWidth = max(proxy.size.height * 0.8, 40)
            let travel = proxy.size.width + bandWidth * 2
            let opacity = sin(Double(progress) * .pi) * 0.42

            LinearGradient(
                colors: [.clear, Color.white.opacity(0.24), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: bandWidth, height: proxy.size.height * 1.8)
            .rotationEffect(.degrees(16))
            .position(
                x: -bandWidth + travel * progress,
                y: proxy.size.height / 2
            )
            .opacity(opacity)
        }
        .clipped()
    }
}

private final class PassthroughVisualEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct LegacyIslandGlass: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> PassthroughVisualEffectView {
        let view = PassthroughVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: PassthroughVisualEffectView, context: Context) {
        view.layer?.cornerRadius = cornerRadius
    }
}

/// 运行时查找 NSGlassEffectView：这样在 macOS 26 之前的 SDK 上也能编译，
/// 运行时若系统提供该类则使用原生玻璃，否则由调用方的 #available 分支降级。
private final class GlassEffectHostView: NSView {
    private var glass: NSView?
    private var fallback: PassthroughVisualEffectView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(cornerRadius: CGFloat, interactive: Bool) {
        if glass == nil, fallback == nil {
            if let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type {
                let view = glassClass.init(frame: bounds)
                view.autoresizingMask = [.width, .height]
                view.appearance = NSAppearance(named: .darkAqua)
                addSubview(view)
                glass = view
                if view.responds(to: NSSelectorFromString("setStyle:")) {
                    // NSGlassEffectViewStyleClear = 1
                    view.setValue(NSNumber(value: 1), forKey: "style")
                }
            } else {
                let view = PassthroughVisualEffectView()
                view.material = .hudWindow
                view.blendingMode = .behindWindow
                view.state = .active
                view.appearance = NSAppearance(named: .darkAqua)
                view.wantsLayer = true
                view.layer?.masksToBounds = true
                view.autoresizingMask = [.width, .height]
                addSubview(view)
                fallback = view
            }
        }

        if let glass {
            if glass.responds(to: NSSelectorFromString("setCornerRadius:")) {
                glass.setValue(NSNumber(value: Double(cornerRadius)), forKey: "cornerRadius")
            }
            if glass.responds(to: NSSelectorFromString("setTintColor:")) {
                glass.setValue(NSColor.white.withAlphaComponent(0.02), forKey: "tintColor")
            }
            if glass.responds(to: NSSelectorFromString("setEffectIsInteractive:")) {
                glass.setValue(NSNumber(value: interactive), forKey: "effectIsInteractive")
            }
        } else {
            fallback?.layer?.cornerRadius = cornerRadius
        }
    }
}

private struct NativeIslandGlass: NSViewRepresentable {
    let cornerRadius: CGFloat
    let interactive: Bool

    func makeNSView(context: Context) -> GlassEffectHostView {
        let view = GlassEffectHostView()
        view.wantsLayer = true
        // 固定深色外观：浅色桌面/窗口下也能保证白色内容可读。
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ view: GlassEffectHostView, context: Context) {
        view.configure(cornerRadius: cornerRadius, interactive: interactive)
    }
}
