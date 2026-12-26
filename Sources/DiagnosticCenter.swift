import Combine
import Foundation

/// 汇总各服务当前可恢复的健康状态，仅保存在内存中，不写日志、不联网。
@MainActor
final class DiagnosticCenter: ObservableObject {
    static let shared = DiagnosticCenter()

    @Published private(set) var issues: [DiagnosticIssue] = []

    private var issuesBySource: [DiagnosticSource: DiagnosticIssue] = [:]

    private init() {}

    func report(_ issue: DiagnosticIssue) {
        let sanitized = DiagnosticIssue(
            source: issue.source,
            severity: issue.severity,
            message: BoundedText.prefixUTF8(issue.message, maxBytes: 512),
            recovery: BoundedText.prefixUTF8(issue.recovery, maxBytes: 512)
        )
        issuesBySource[issue.source] = sanitized
        publish()
    }

    func clear(_ source: DiagnosticSource) {
        guard issuesBySource.removeValue(forKey: source) != nil else { return }
        publish()
    }

    private func publish() {
        issues = issuesBySource.values.sorted { lhs, rhs in
            if lhs.severity != rhs.severity {
                return lhs.severity > rhs.severity
            }
            return lhs.source.rawValue < rhs.source.rawValue
        }
    }
}
