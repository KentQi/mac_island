import AppKit
import ObjectiveC.runtime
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
    private static let styleSelector = NSSelectorFromString("setStyle:")
    private static let cornerRadiusSelector = NSSelectorFromString("setCornerRadius:")
    private static let tintColorSelector = NSSelectorFromString("setTintColor:")
    private static let effectIsInteractiveSelector = NSSelectorFromString("setEffectIsInteractive:")

    private typealias SetStyleIMP = @convention(c) (NSView, Selector, Int) -> Void
    private typealias SetCornerRadiusIMP = @convention(c) (NSView, Selector, CGFloat) -> Void
    private typealias SetTintColorIMP = @convention(c) (NSView, Selector, NSColor?) -> Void
    private typealias SetInteractiveIMP = @convention(c) (NSView, Selector, Bool) -> Void

    private var glass: NSView?
    private var fallback: PassthroughVisualEffectView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(cornerRadius: CGFloat, interactive: Bool) {
        if let glass {
            guard Self.applyRequiredConfiguration(
                to: glass,
                cornerRadius: cornerRadius
            ) else {
                glass.removeFromSuperview()
                self.glass = nil
                installFallback(cornerRadius: cornerRadius)
                return
            }
            Self.applyOptionalConfiguration(to: glass, interactive: interactive)
            return
        }

        if fallback == nil {
            if let view = makeGlassView(cornerRadius: cornerRadius, interactive: interactive) {
                addSubview(view)
                glass = view
            } else {
                installFallback(cornerRadius: cornerRadius)
            }
        }
        fallback?.layer?.cornerRadius = cornerRadius
    }

    private func makeGlassView(cornerRadius: CGFloat, interactive: Bool) -> NSView? {
        guard
            let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type,
            Self.supportsRequiredContract(glassClass)
        else { return nil }

        let view = glassClass.init(frame: bounds)
        guard Self.applyRequiredConfiguration(to: view, cornerRadius: cornerRadius) else { return nil }
        Self.applyOptionalConfiguration(to: view, interactive: interactive)
        view.autoresizingMask = [.width, .height]
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    private func installFallback(cornerRadius: CGFloat) {
        guard fallback == nil else {
            fallback?.layer?.cornerRadius = cornerRadius
            return
        }
        let view = PassthroughVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.cornerRadius = cornerRadius
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        fallback = view
    }

    private static func supportsRequiredContract(_ viewClass: NSView.Type) -> Bool {
        hasExpectedSignature(
            on: viewClass,
            selector: styleSelector,
            argumentType: "q"
        ) && hasExpectedSignature(
            on: viewClass,
            selector: cornerRadiusSelector,
            argumentType: "d"
        )
    }

    private static func applyRequiredConfiguration(
        to view: NSView,
        cornerRadius: CGFloat
    ) -> Bool {
        guard
            hasExpectedSignature(
                on: type(of: view),
                selector: styleSelector,
                argumentType: "q"
            ),
            hasExpectedSignature(
                on: type(of: view),
                selector: cornerRadiusSelector,
                argumentType: "d"
            ),
            view.responds(to: styleSelector),
            view.responds(to: cornerRadiusSelector),
            let styleIMP = view.method(for: styleSelector),
            let cornerRadiusIMP = view.method(for: cornerRadiusSelector)
        else { return false }

        // Swift 无法捕获 KVC setValue 抛出的 NSException；改用已校验 ABI 的公开 setter。
        let setStyle = unsafeBitCast(styleIMP, to: SetStyleIMP.self)
        let setCornerRadius = unsafeBitCast(cornerRadiusIMP, to: SetCornerRadiusIMP.self)
        // NSGlassEffectViewStyleClear = 1
        setStyle(view, styleSelector, 1)
        setCornerRadius(view, cornerRadiusSelector, cornerRadius)
        return true
    }

    private static func applyOptionalConfiguration(to view: NSView, interactive: Bool) {
        if hasExpectedSignature(
            on: type(of: view),
            selector: tintColorSelector,
            argumentType: "@"
        ), view.responds(to: tintColorSelector),
           let tintIMP = view.method(for: tintColorSelector) {
            let setTintColor = unsafeBitCast(tintIMP, to: SetTintColorIMP.self)
            setTintColor(view, tintColorSelector, NSColor.white.withAlphaComponent(0.02))
        }

        if hasExpectedSignature(
            on: type(of: view),
            selector: effectIsInteractiveSelector,
            argumentType: "B"
        ), view.responds(to: effectIsInteractiveSelector),
           let interactiveIMP = view.method(for: effectIsInteractiveSelector) {
            let setInteractive = unsafeBitCast(interactiveIMP, to: SetInteractiveIMP.self)
            setInteractive(view, effectIsInteractiveSelector, interactive)
        }
    }

    private static func hasExpectedSignature(
        on viewClass: NSView.Type,
        selector: Selector,
        argumentType: String
    ) -> Bool {
        guard
            let method = class_getInstanceMethod(viewClass, selector),
            method_getNumberOfArguments(method) == 3,
            let encoding = method_getTypeEncoding(method),
            String(cString: encoding).hasPrefix("v")
        else { return false }

        var buffer = [CChar](repeating: 0, count: 64)
        method_getArgumentType(method, 2, &buffer, buffer.count)
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        let bytes = buffer[..<end].map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self) == argumentType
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
