import Foundation

public struct SideChat: Identifiable, Equatable, Sendable {
    public enum Status: CaseIterable, Sendable {
        case waiting, running, completed, stopped, unknown
    }

    public let id: String
    public let title: String
    public let timestamp: Date
    public let status: Status
    public let highlightUntil: Date?
    public var navigationTarget: SessionNavigationTarget { .codex(threadID: id) }

    private static let completionDisplayDuration: TimeInterval = 30

    init(thread: ThreadSnapshot, event: CodexLogEvent?, monitoringStartedAt: Date) {
        id = thread.threadID
        title = Self.displayTitle(thread.title, firstMessage: thread.firstUserMessage)
        timestamp = event?.timestamp ?? thread.updatedAt
        switch event?.kind {
        case .userInputRequested:
            status = .waiting
        case .responseCreated, .responseInProgress:
            status = .running
        case .taskCompleted:
            status = .completed
        case .responseInterrupted:
            status = .stopped
        default:
            status = .unknown
        }
        // History remains in the list, but restarting Island must not replay old completions.
        if status == .completed, timestamp >= monitoringStartedAt, event?.shouldNotifyCompletion == true {
            highlightUntil = timestamp.addingTimeInterval(Self.completionDisplayDuration)
        } else {
            highlightUntil = nil
        }
    }

    static func displayTitle(_ title: String, firstMessage: String?) -> String {
        var text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFiles = text.hasPrefix("# Files mentioned") || text.hasPrefix("# Files pasted")
        if hasFiles || text.isEmpty {
            let source = firstMessage.flatMap { $0.isEmpty ? nil : $0 } ?? text
            if let marker = source.range(of: "# My request:", options: .caseInsensitive) {
                text = String(source[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if source.hasPrefix("# Files ") {
                text = source.components(separatedBy: "## ").dropFirst().first?
                    .components(separatedBy: ":").first ?? ""
            } else {
                text = source
            }
        }
        text = text.replacingOccurrences(of: "&#x20;", with: " ")
            .replacingOccurrences(of: #"\/"#, with: "/")
        if text.hasPrefix("{"), let code = text.firstMatch(of: /"code"\s*:\s*"?([A-Za-z0-9_.-]+)/) {
            text = String(code.1)
        }
        let sanitized = SessionPreviewTextSanitizer.sanitize(text, previewLimit: 512)
        let shortened = sanitized.replacingOccurrences(of: #"https?://[^\s]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if shortened.isEmpty, let url = URL(string: sanitized), let host = url.host {
            let label = [host, url.lastPathComponent].filter { !$0.isEmpty }.joined(separator: " · ")
            return SessionPreviewTextSanitizer.sanitize(label, previewLimit: 90)
        }
        return SessionPreviewTextSanitizer.sanitize(shortened, previewLimit: 90)
    }
}
