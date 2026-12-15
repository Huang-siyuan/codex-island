import Foundation

public struct CompletionNotificationRequest: Sendable, Equatable {
    public let provider: ProviderKind
    public let threadID: String
    public let threadTitle: String

    public init(provider: ProviderKind, threadID: String, threadTitle: String) {
        self.provider = provider
        self.threadID = threadID
        self.threadTitle = threadTitle
    }
}

public struct PollingResult: Sendable, Equatable {
    public let snapshot: IslandSnapshot
    public let unreadSideChatIDs: Set<String>?
    public let unreadCodexThreadIDs: Set<String>?
    public var unreadCodexThreadCount: Int? { unreadCodexThreadIDs?.count }
    public let userInputNotification: CodexLogEvent?
    public let completionNotification: CompletionNotificationRequest?

    public init(
        snapshot: IslandSnapshot,
        completionNotification: CompletionNotificationRequest?,
        userInputNotification: CodexLogEvent? = nil,
        unreadCodexThreadIDs: Set<String>? = nil,
        unreadSideChatIDs: Set<String>? = nil
    ) {
        self.snapshot = snapshot
        self.unreadSideChatIDs = unreadSideChatIDs
        self.unreadCodexThreadIDs = unreadCodexThreadIDs
        self.userInputNotification = userInputNotification
        self.completionNotification = completionNotification
    }
}

public actor PollingEngine {
    private let unreadStateReader: CodexUnreadStateReader
    private let coordinator: SessionCoordinator
    private let providers: [any SessionProvider]
    private var lastPollAtByProvider: [ProviderKind: Date] = [:]

    public init(
        coordinator: SessionCoordinator = SessionCoordinator(),
        unreadStateReader: CodexUnreadStateReader = CodexUnreadStateReader(),
        providers: [any SessionProvider] = [
            CodexSessionProvider(),
            ClaudeCodeSessionProvider(),
            CodeBuddySessionProvider(),
        ]
    ) {
        self.unreadStateReader = unreadStateReader
        self.coordinator = coordinator
        self.providers = providers
    }

    public func pollOnce(externalResults: [ProviderPollResult] = []) -> PollingResult {
        for result in externalResults {
            coordinator.pruneSessions(for: result.provider, keeping: Set(result.threadSnapshots.map(\.sessionKey)))
            coordinator.apply(threadSnapshots: result.threadSnapshots)
            coordinator.apply(messagePreviews: result.messagePreviews)
            coordinator.apply(logEvents: result.logEvents)
        }
        let unread = unreadStateReader.readState()
        do {
            let now = Date()
            for provider in providers {
                if let lastPollAt = lastPollAtByProvider[provider.kind],
                   now.timeIntervalSince(lastPollAt) < provider.minimumPollingInterval {
                    continue
                }

                let result = try provider.poll()
                lastPollAtByProvider[provider.kind] = now
                coordinator.pruneSessions(
                    for: provider.kind,
                    keeping: Set(result.threadSnapshots.map(\.sessionKey))
                )
                coordinator.apply(threadSnapshots: result.threadSnapshots)
                coordinator.apply(messagePreviews: result.messagePreviews)
                coordinator.apply(logEvents: result.logEvents)

                let timestamps = Dictionary(grouping: result.logEvents, by: \.sessionKey)
                    .compactMapValues { events in
                        events.map(\.timestamp).max()
                    }

                for snapshot in result.threadSnapshots {
                    if let timestamp = timestamps[snapshot.sessionKey] ?? result.messagePreviews
                        .filter({ $0.sessionKey == snapshot.sessionKey })
                        .map(\.timestamp)
                        .max() {
                        coordinator.recordActivity(
                            provider: snapshot.provider,
                            threadID: snapshot.threadID,
                            timestamp: timestamp
                        )
                    }
                }
            }

            let snapshot = coordinator.currentSnapshot
            let completionNotification = coordinator.pendingCompletion.map {
                CompletionNotificationRequest(
                    provider: $0.provider,
                    threadID: $0.threadID,
                    threadTitle: $0.title
                )
            }
            return PollingResult(
                snapshot: snapshot,
                completionNotification: completionNotification,
                userInputNotification: coordinator.pendingUserInput,
                unreadCodexThreadIDs: unread?.roots,
                unreadSideChatIDs: unread?.sides
            )
        } catch {
            return PollingResult(
                snapshot: fallbackSnapshot(errorDescription: error.localizedDescription),
                completionNotification: nil,
                unreadCodexThreadIDs: unread?.roots,
                unreadSideChatIDs: unread?.sides
            )
        }
    }

    public func consumeUserInputNotification(for event: CodexLogEvent) {
        coordinator.consumeUserInputNotification(for: event)
    }

    public func consumeCompletionNotification(for provider: ProviderKind, threadID: String) {
        coordinator.consumeCompletionNotification(for: provider, threadID: threadID)
    }

    public func consumeCompletionNotification(for threadID: String) {
        coordinator.consumeCompletionNotification(for: threadID)
    }

    private func fallbackSnapshot(errorDescription: String) -> IslandSnapshot {
        IslandSnapshot(
            activeProvider: nil,
            primaryThreadID: nil,
            threadTitle: "Codex Island",
            statusText: "Waiting for AI tools",
            latestToolSummary: errorDescription,
            sourceLabel: "AI Tools",
            activeSessionCount: 0,
            sessionPreviews: [],
            shouldNotifyCompletion: false
        )
    }

}
