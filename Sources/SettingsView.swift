import AppKit
import Foundation
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var launchAtLogin: LaunchAtLoginManager
    @ObservedObject var diagnostics: DiagnosticCenter

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.5"
    }

    var body: some View {
        Form {
            Section("显示形态") {
                Picker("形态", selection: $settings.presentationStyle) {
                    ForEach(PresentationStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Text(settings.presentationStyle.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Toggle("鼠标悬停时自动展开", isOn: $settings.hoverExpandEnabled)
                    .disabled(settings.presentationStyle != .floating)

                Text(
                    settings.presentationStyle == .floating
                        ? "关闭后悬浮胶囊保持收起；右键菜单和状态栏菜单仍可使用。"
                        : "仅悬浮胶囊形态使用悬停展开；嵌入状态栏通过点击展开。"
                )
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            }

            Section("显示样式") {
                Picker("模式", selection: $settings.styleMode) {
                    ForEach(DisplayStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Text(settings.styleMode.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("显示内容") {
                Toggle("蓝牙监测与连接提示（5 秒）", isOn: $settings.bluetoothBannerEnabled)
                Toggle("显示在线歌词", isOn: $settings.lyricsEnabled)

                Text("歌词自动匹配，时间轴来自 LRCLIB；没有匹配时会显示纯音乐或暂无歌词。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                Text("歌词查询只发送歌曲名、歌手、专辑和时长到 lrclib.net。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Section("开机启动") {
                Toggle(
                    "开机时自动启动",
                    isOn: Binding(
                        get: { launchAtLogin.isEnabled },
                        set: { launchAtLogin.setEnabled($0) }
                    )
                )

                Text("需要将 Mac Island 放在“应用程序”文件夹中。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                if let message = launchAtLogin.errorMessage {
                    Text(message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)

                    if launchAtLogin.requiresApproval {
                        Button("打开登录项设置") {
                            launchAtLogin.openLoginItemsSettings()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10.5))
                    }
                }
            }

            Section("系统监测") {
                Picker("刷新频率", selection: $settings.refreshInterval) {
                    ForEach(RefreshInterval.options, id: \.self) { interval in
                        Text(RefreshInterval.label(for: interval)).tag(interval)
                    }
                }

                Text("控制 CPU 与内存的刷新频率。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Section("运行诊断") {
                if diagnostics.issues.isEmpty {
                    Label("各服务运行正常", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(diagnostics.issues) { issue in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(issue.source.title)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Spacer()
                                Text(issue.severity.prefix)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(severityColor(issue.severity))
                            }
                            Text(issue.message)
                                .font(.system(size: 10.5))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(issue.recovery)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section {
                HStack {
                    Text("Mac Island \(appVersion)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text("macOS 14+")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(
            minWidth: 400,
            idealWidth: 430,
            maxWidth: .infinity,
            minHeight: 360,
            idealHeight: 720,
            maxHeight: .infinity
        )
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }

    private func severityColor(_ severity: DiagnosticSeverity) -> Color {
        switch severity {
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }
}
