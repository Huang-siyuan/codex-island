import Foundation

public struct ProviderSessionMaterial: Sendable, Equatable {
    public let threadSnapshot: ThreadSnapshot
    public let userPreview: SessionMessagePreview?
    public let assistantPreview: SessionMessagePreview?
    public let event: CodexLogEvent?

    public init(
        threadSnapshot: ThreadSnapshot,
        userPreview: SessionMessagePreview?,
        assistantPreview: SessionMessagePreview?,
        event: CodexLogEvent?
    ) {
        self.threadSnapshot = threadSnapshot
        self.userPreview = userPreview
        self.assistantPreview = assistantPreview
        self.event = event
    }
}

public struct ProviderPollResult: Sendable, Equatable {
    public let provider: ProviderKind
    public let threadSnapshots: [ThreadSnapshot]
    public let logEvents: [CodexLogEvent]
    public let messagePreviews: [SessionMessagePreview]

    public init(
        provider: ProviderKind,
        threadSnapshots: [ThreadSnapshot],
        logEvents: [CodexLogEvent],
        messagePreviews: [SessionMessagePreview]
    ) {
        self.provider = provider
        self.threadSnapshots = threadSnapshots
        self.logEvents = logEvents
        self.messagePreviews = messagePreviews
    }
}

public protocol SessionProvider: AnyObject {
    var kind: ProviderKind { get }
    var minimumPollingInterval: TimeInterval { get }
    func poll() throws -> ProviderPollResult
}

public extension SessionProvider {
    var minimumPollingInterval: TimeInterval { 1 }
}

public final class CodexSessionProvider: SessionProvider {
    public let kind: ProviderKind = .codex

    private var monitoredTranscripts: [URL] = []
    private let trackedThreadLimit: Int
    private let transcriptReader = CodexTranscriptEventReader()
    private let monitoringStartedAt: Date
    private var lastTranscriptEvents: [String: CodexLogEvent] = [:]
    private let parser: LogsEventParser
    private let previewParser: SessionPreviewParser
    private let store: CodexStateStore
    private var lastSeenLogIDByThread: [String: Int64]
    private var lastDataVersion: DataSourceVersion?
    private var cachedThreadSnapshots: [ThreadSnapshot] = []
    private var hasCachedResult = false

    public init(
        trackedThreadLimit: Int = 6,
        parser: LogsEventParser = LogsEventParser(),
        previewParser: SessionPreviewParser = SessionPreviewParser(),
        store: CodexStateStore = CodexStateStore(),
        lastSeenLogIDByThread: [String: Int64] = [:],
        monitoringStartedAt: Date = Date()
    ) {
        self.trackedThreadLimit = trackedThreadLimit
        self.monitoringStartedAt = monitoringStartedAt
        self.parser = parser
        self.previewParser = previewParser
        self.store = store
        self.lastSeenLogIDByThread = lastSeenLogIDByThread
    }

    public func poll() throws -> ProviderPollResult {
        let dataVersion = store.currentDataVersion(
            transcriptURLs: monitoredTranscripts
        )
        // The title-only index cannot identify child threads. On a transient database
        // failure keep the last classified list and retry on the next poll.
        guard !hasCachedResult || dataVersion != lastDataVersion,
              let family = try? store.fetchThreadFamily(limit: trackedThreadLimit) else {
            return ProviderPollResult(
                provider: kind,
                threadSnapshots: cachedThreadSnapshots,
                logEvents: [],
                messagePreviews: []
            )
        }

        var sidesByParent: [String: [SideChat]] = [:]
        for side in family {
            guard let parent = side.mainThreadID else { continue }
            let event: CodexLogEvent?
            if let path = side.rolloutPath {
                do {
                    event = try transcriptReader.latestEvent(at: URL(fileURLWithPath: path), threadID: side.threadID)
                    // A new side chat can inherit the parent's title before the first prompt.
                    // Keep monitoring its file so task_started makes it visible immediately.
                    if event == nil, (side.firstUserMessage ?? "").isEmpty { continue }
                } catch {
                    // An unreadable transcript is not evidence of an empty side chat.
                    event = nil
                }
            } else {
                event = nil
            }
            sidesByParent[parent, default: []].append(
                SideChat(thread: side, event: event, monitoringStartedAt: monitoringStartedAt)
            )
        }
        let trackedThreads = family.filter { $0.mainThreadID == nil }.map { root in
            var thread = root
            thread.sideChats = (sidesByParent[root.threadID] ?? []).sorted {
                $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp
            }
            return thread
        }
        let afterIDsByThread = trackedThreads.reduce(into: [String: Int64]()) { partialResult, thread in
            partialResult[thread.threadID] = lastSeenLogIDByThread[thread.threadID] ?? 0
        }
        // Transcript lifecycle events remain usable when the optional diagnostic log store is unavailable.
        let fetchedRows = (try? store.fetchLogRows(afterIDsByThread: afterIDsByThread)) ?? []
        let rowsByThread = Dictionary(grouping: fetchedRows, by: { $0.threadID ?? "" })

        var logEvents: [CodexLogEvent] = []
        var previews: [SessionMessagePreview] = []

        for thread in trackedThreads {
            let rows = rowsByThread[thread.threadID] ?? []
            if let newestRow = rows.last {
                lastSeenLogIDByThread[thread.threadID] = newestRow.id
            }
            previews.append(contentsOf: rows.compactMap(previewParser.parse(row:)))
            let parsedLogEvents = rows.compactMap(parser.parse(row:))
            if let path = thread.rolloutPath,
               let lifecycle = try? transcriptReader.latestEvent(
                   at: URL(fileURLWithPath: path), threadID: thread.threadID
               ) {
                // A model response can finish before the task does. Once a transcript has
                // lifecycle events, only task_complete may confirm completion for this thread.
                if lifecycle != lastTranscriptEvents[thread.threadID] {
                    if ![.taskCompleted, .userInputRequested].contains(lifecycle.kind) || lifecycle.timestamp >= monitoringStartedAt {
                        logEvents.append(lifecycle)
                    }
                    lastTranscriptEvents[thread.threadID] = lifecycle
                }
                if [.responseCreated, .responseInProgress].contains(lifecycle.kind) {
                    logEvents.append(contentsOf: parsedLogEvents.filter {
                        $0.timestamp >= lifecycle.timestamp && $0.kind != .responseCompleted
                    })
                }
            } else {
                logEvents.append(contentsOf: parsedLogEvents)
            }
        }

        let result = ProviderPollResult(
            provider: kind,
            threadSnapshots: trackedThreads,
            logEvents: logEvents,
            messagePreviews: previews
        )
        lastDataVersion = dataVersion
        cachedThreadSnapshots = trackedThreads
        monitoredTranscripts = family.compactMap { $0.rolloutPath.map { URL(fileURLWithPath: $0) } }
        hasCachedResult = true
        return result
    }
}

public final class ClaudeCodeSessionProvider: SessionProvider {
    public let kind: ProviderKind = .claudeCode
    public let minimumPollingInterval: TimeInterval = 2

    private let environment: AppEnvironment
    private let parser: ClaudeTranscriptParser
    private let sessionLimit: Int
    private var lastDataVersion: DataSourceVersion?
    private var cachedThreadSnapshots: [ThreadSnapshot] = []
    private var hasCachedResult = false
    private var knownTranscriptFiles: [URL] = []

    public init(
        environment: AppEnvironment = .default,
        parser: ClaudeTranscriptParser = ClaudeTranscriptParser(),
        sessionLimit: Int = 6
    ) {
        self.environment = environment
        self.parser = parser
        self.sessionLimit = sessionLimit
    }

    public func poll() throws -> ProviderPollResult {
        guard FileManager.default.fileExists(atPath: environment.claudeProjectsDirectory.path) else {
            return ProviderPollResult(provider: kind, threadSnapshots: [], logEvents: [], messagePreviews: [])
        }

        let dataVersion = currentDataVersion()
        if hasCachedResult, dataVersion == lastDataVersion {
            return ProviderPollResult(
                provider: kind,
                threadSnapshots: cachedThreadSnapshots,
                logEvents: [],
                messagePreviews: []
            )
        }

        let files = try recentTranscriptFiles(limit: sessionLimit)
        let materials = try files.compactMap { fileURL -> ProviderSessionMaterial? in
            let transcript = try String(contentsOf: fileURL, encoding: .utf8)
            let updatedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date()
            let sessionID = fileURL.deletingPathExtension().lastPathComponent
            return parser.parse(
                sessionID: sessionID,
                transcript: transcript,
                updatedAt: updatedAt,
                workingDirectory: nil
            )
        }

        let result = ProviderPollResult(
            provider: kind,
            threadSnapshots: materials.map(\.threadSnapshot),
            logEvents: materials.compactMap(\.event),
            messagePreviews: materials.flatMap { material in
                [material.userPreview, material.assistantPreview].compactMap { $0 }
            }
        )
        knownTranscriptFiles = files
        lastDataVersion = currentDataVersion()
        cachedThreadSnapshots = result.threadSnapshots
        hasCachedResult = true
        return result
    }

    private func currentDataVersion() -> DataSourceVersion {
        let parentDirectories = Set(knownTranscriptFiles.map { $0.deletingLastPathComponent() })
        return DataSourceVersion.capture(files: [environment.claudeProjectsDirectory]
            + Array(parentDirectories)
            + knownTranscriptFiles)
    }

    private func recentTranscriptFiles(limit: Int) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: environment.claudeProjectsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let files = enumerator.compactMap { element -> URL? in
            guard let url = element as? URL,
                  url.pathExtension == "jsonl",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return nil
            }
            return url
        }

        return files
            .sorted {
                let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhs > rhs
            }
            .prefix(limit)
            .map { $0 }
    }
}

public struct CodeBuddySessionRecord: Sendable, Equatable {
    public let conversationID: String
    public let cwd: String?
    public let title: String
    public let status: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        conversationID: String,
        cwd: String?,
        title: String,
        status: String,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.conversationID = conversationID
        self.cwd = cwd
        self.title = title
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CodeBuddyTodo: Sendable, Equatable {
    public let id: String
    public let status: String
    public let content: String

    public init(id: String, status: String, content: String) {
        self.id = id
        self.status = status
        self.content = content
    }
}

public struct CodeBuddyTodos: Sendable, Equatable {
    public let conversationID: String
    public let items: [CodeBuddyTodo]
    public let updatedAt: Date

    public init(conversationID: String, items: [CodeBuddyTodo], updatedAt: Date) {
        self.conversationID = conversationID
        self.items = items
        self.updatedAt = updatedAt
    }
}

public struct CodeBuddySessionBuilder {
    public init() {}

    public func build(
        session: CodeBuddySessionRecord,
        todos: CodeBuddyTodos?,
        historyUpdatedAt: Date?
    ) -> ProviderSessionMaterial? {
        let inProgressTodo = todos?.items.first(where: { normalizedTodoStatus($0.status) == "in_progress" })
        let completedTodos = todos?.items.filter { normalizedTodoStatus($0.status) == "completed" } ?? []
        let assistantText: String?
        let eventKind: CodexLogEventKind?

        if let inProgressTodo {
            assistantText = "Working on: \(SessionPreviewTextSanitizer.sanitize(inProgressTodo.content, previewLimit: 120))"
            eventKind = .toolUpdated
        } else if normalizedSessionStatus(session.status) == "completed" {
            assistantText = completedTodos.isEmpty ? "Completed" : "Completed \(completedTodos.count) tasks"
            eventKind = .responseCompleted
        } else if let todos, !todos.items.isEmpty {
            assistantText = "Tracking \(todos.items.count) tasks"
            eventKind = .responseInProgress
        } else if normalizedSessionStatus(session.status) == "running" {
            assistantText = "Working"
            eventKind = .responseInProgress
        } else {
            assistantText = nil
            eventKind = nil
        }

        let updatedAt = [session.updatedAt, todos?.updatedAt, historyUpdatedAt]
            .compactMap { $0 }
            .max() ?? session.updatedAt
        let title = SessionPreviewTextSanitizer.sanitize(session.title, previewLimit: 90)
        let assistantPreview = assistantText.map {
            SessionMessagePreview(
                provider: .codeBuddy,
                threadID: session.conversationID,
                author: .assistant,
                text: $0,
                timestamp: updatedAt
            )
        }
        let event = assistantText.flatMap { summary in
            eventKind.map {
                CodexLogEvent(
                    provider: .codeBuddy,
                    threadID: session.conversationID,
                    kind: $0,
                    toolName: $0 == .toolUpdated ? "todo" : nil,
                    summary: summary,
                    timestamp: updatedAt
                )
            }
        }

        let snapshot = ThreadSnapshot(
            provider: .codeBuddy,
            threadID: session.conversationID,
            title: title.isEmpty ? "Untitled CodeBuddy session" : title,
            source: "codebuddy",
            cwd: session.cwd,
            updatedAt: updatedAt,
            firstUserMessage: nil
        )

        return ProviderSessionMaterial(
            threadSnapshot: snapshot,
            userPreview: nil,
            assistantPreview: assistantPreview,
            event: event
        )
    }

    private func normalizedSessionStatus(_ status: String) -> String {
        status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func normalizedTodoStatus(_ status: String) -> String {
        status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public final class CodeBuddySessionProvider: SessionProvider {
    public let kind: ProviderKind = .codeBuddy
    public let minimumPollingInterval: TimeInterval = 2

    private let store: CodeBuddyStateStore
    private let builder: CodeBuddySessionBuilder
    private let sessionLimit: Int
    private var lastDataVersion: DataSourceVersion?
    private var cachedThreadSnapshots: [ThreadSnapshot] = []
    private var hasCachedResult = false

    public init(
        store: CodeBuddyStateStore = CodeBuddyStateStore(),
        builder: CodeBuddySessionBuilder = CodeBuddySessionBuilder(),
        sessionLimit: Int = 6
    ) {
        self.store = store
        self.builder = builder
        self.sessionLimit = sessionLimit
    }

    public func poll() throws -> ProviderPollResult {
        let cachedConversationIDs = Set(cachedThreadSnapshots.map(\.threadID))
        let dataVersion = store.currentDataVersion(conversationIDs: cachedConversationIDs)
        if hasCachedResult, dataVersion == lastDataVersion {
            return ProviderPollResult(
                provider: kind,
                threadSnapshots: cachedThreadSnapshots,
                logEvents: [],
                messagePreviews: []
            )
        }

        let sessions = try store.fetchRecentSessions(limit: sessionLimit)
        guard !sessions.isEmpty else {
            lastDataVersion = dataVersion
            cachedThreadSnapshots = []
            hasCachedResult = true
            return ProviderPollResult(provider: kind, threadSnapshots: [], logEvents: [], messagePreviews: [])
        }

        let conversationIDs = Set(sessions.map(\.conversationID))
        let todosByConversation = try store.fetchTodos(conversationIDs: conversationIDs)
        let historyByConversation = try store.fetchHistory(conversationIDs: conversationIDs)
        let materials = sessions.compactMap { session in
            builder.build(
                session: session,
                todos: todosByConversation[session.conversationID],
                historyUpdatedAt: historyByConversation[session.conversationID]
            )
        }

        let result = ProviderPollResult(
            provider: kind,
            threadSnapshots: materials.map(\.threadSnapshot),
            logEvents: materials.compactMap(\.event),
            messagePreviews: materials.flatMap { material in
                [material.userPreview, material.assistantPreview].compactMap { $0 }
            }
        )
        lastDataVersion = dataVersion
        cachedThreadSnapshots = result.threadSnapshots
        hasCachedResult = true
        return result
    }
}

public final class CodeBuddyStateStore {
    private let environment: AppEnvironment
    private let shell = SQLiteShell()
    private var historyFileURLs: [URL] = []

    public init(environment: AppEnvironment = .default) {
        self.environment = environment
    }

    func currentDataVersion(conversationIDs: Set<String>) -> DataSourceVersion {
        let todoFiles = conversationIDs.map {
            environment.codeBuddyTodosDirectory.appendingPathComponent("\($0).json")
        }
        return DataSourceVersion.capture(files: [
            environment.codeBuddySessionsStoreURL,
            URL(fileURLWithPath: environment.codeBuddySessionsStoreURL.path + "-wal"),
            environment.codeBuddyTodosDirectory,
            environment.codeBuddyGenieHistoryDirectory,
        ] + todoFiles + historyFileURLs)
    }

    public func fetchRecentSessions(limit: Int = 6) throws -> [CodeBuddySessionRecord] {
        let query = """
        select key, value
        from ItemTable
        where key like 'session:%';
        """

        let rows: [CodeBuddySessionRow] = try shell.query(databaseURL: environment.codeBuddySessionsStoreURL, query: query)
        let records = rows.compactMap { row in
            decodeSessionRecord(row.value)
        }
        return records
            .sorted(by: { $0.updatedAt > $1.updatedAt })
            .prefix(limit)
            .map { $0 }
    }

    public func fetchTodos(conversationIDs: Set<String>) throws -> [String: CodeBuddyTodos] {
        guard !conversationIDs.isEmpty else {
            return [:]
        }

        return try conversationIDs.reduce(into: [String: CodeBuddyTodos]()) { partialResult, conversationID in
            let fileURL = environment.codeBuddyTodosDirectory.appendingPathComponent("\(conversationID).json")
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return
            }
            let data = try Data(contentsOf: fileURL)
            let payload = try JSONDecoder().decode(CodeBuddyTodosPayload.self, from: data)
            partialResult[conversationID] = CodeBuddyTodos(
                conversationID: payload.conversationID,
                items: payload.todos.map { CodeBuddyTodo(id: $0.id, status: $0.status, content: $0.content) },
                updatedAt: Date(timeIntervalSince1970: TimeInterval(payload.updatedAt) / 1000)
            )
        }
    }

    public func fetchHistory(conversationIDs: Set<String>) throws -> [String: Date] {
        guard !conversationIDs.isEmpty,
              FileManager.default.fileExists(atPath: environment.codeBuddyGenieHistoryDirectory.path) else {
            return [:]
        }

        guard let enumerator = FileManager.default.enumerator(
            at: environment.codeBuddyGenieHistoryDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var discoveredHistoryFiles: [URL] = []
        let history = try enumerator.reduce(into: [String: Date]()) { partialResult, element in
            guard let fileURL = element as? URL,
                  fileURL.lastPathComponent == "current.json",
                  (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return
            }
            discoveredHistoryFiles.append(fileURL)

            let data = try Data(contentsOf: fileURL)
            let payload = try JSONDecoder().decode(CodeBuddyHistoryPayload.self, from: data)
            guard conversationIDs.contains(payload.conversationID),
                  let updatedAt = ISO8601DateFormatter().date(from: payload.lastUpdated) else {
                return
            }
            partialResult[payload.conversationID] = max(partialResult[payload.conversationID] ?? .distantPast, updatedAt)
        }
        historyFileURLs = discoveredHistoryFiles
        return history
    }

    private func decodeSessionRecord(_ rawValue: String) -> CodeBuddySessionRecord? {
        guard let data = rawValue.data(using: .utf8),
              let payload = try? JSONDecoder().decode(CodeBuddySessionPayload.self, from: data) else {
            return nil
        }
        let title = SessionPreviewTextSanitizer.sanitize(payload.title, previewLimit: 90)
        return CodeBuddySessionRecord(
            conversationID: payload.conversationID,
            cwd: payload.cwd,
            title: title.isEmpty ? "Untitled CodeBuddy session" : title,
            status: payload.status,
            createdAt: Date(timeIntervalSince1970: TimeInterval(payload.createdAt) / 1000),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(payload.updatedAt) / 1000)
        )
    }
}

private struct CodeBuddySessionRow: Decodable {
    let key: String
    let value: String
}

private struct CodeBuddySessionPayload: Decodable {
    let conversationID: String
    let cwd: String?
    let title: String
    let status: String
    let createdAt: Int64
    let updatedAt: Int64
}

private struct CodeBuddyTodosPayload: Decodable {
    let conversationID: String
    let todos: [CodeBuddyTodoPayload]
    let updatedAt: Int64
}

private struct CodeBuddyTodoPayload: Decodable {
    let id: String
    let status: String
    let content: String
}

private struct CodeBuddyHistoryPayload: Decodable {
    let conversationID: String
    let lastUpdated: String
}
