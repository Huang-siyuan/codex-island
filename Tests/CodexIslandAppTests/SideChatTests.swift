@testable import CodexIslandApp
@testable import CodexIslandCore
import Foundation
import Testing

func sampleSideChat(_ index: Int, _ kind: CodexLogEventKind, at date: Date, title: String) -> SideChat {
    let thread = ThreadSnapshot(threadID: "side-\(index)", title: title, source: "vscode", cwd: nil, updatedAt: date)
    let event = CodexLogEvent(threadID: thread.threadID, kind: kind, toolName: nil, summary: "", timestamp: date)
    return SideChat(thread: thread, event: event, monitoringStartedAt: .distantPast)
}

@Test
func sideChatSummaryPrioritizesInputAndExpiresOnlyCompletions() {
    let now = Date()
    let completed = sampleSideChat(1, .taskCompleted, at: now, title: "Latest")
    let previous = sampleSideChat(2, .taskCompleted, at: now.addingTimeInterval(-5), title: "Previous")
    let running = sampleSideChat(3, .responseCreated, at: now.addingTimeInterval(-6), title: "Running")
    let waiting = sampleSideChat(4, .userInputRequested, at: now.addingTimeInterval(-7), title: "Waiting")
    let recent = SideChatOverview(chats: [completed, previous, running], unreadIDs: ["side-1", "other"])
    #expect(recent.filtered(.unread) == [completed])
    #expect(recent.filtered(.completed) == [completed, previous])
    #expect(recent.filtered(.running) == [running])
    #expect(recent.highlight(at: now) == completed)
    #expect(recent.highlight(at: now.addingTimeInterval(30)) == nil)
    let all = SideChatOverview(chats: recent.chats + [waiting], unreadIDs: nil)
    #expect(all.highlight(at: now) == waiting)
    #expect(all.highlight(at: now.addingTimeInterval(60)) == waiting)
    #expect(all.filtered(.all).count == 4)
}

@Test
func sideChatTitlesPreferRequestsAndKeepUsefulIdentifiers() {
    let files = "# Files mentioned by the user:"
    #expect(SideChat.displayTitle(files, firstMessage: files + "\n## file.md: /tmp/file.md\n# My request:\n检查报名接口") == "检查报名接口")
    #expect(SideChat.displayTitle("手工改名", firstMessage: files) == "手工改名")
    #expect(SideChat.displayTitle("# Files pasted by the user:\n## test.md: /tmp/test.md", firstMessage: nil) == "test.md")
    #expect(SideChat.displayTitle(#"{&#x20; "code": "INVALID_ARGUMENT"}"#, firstMessage: nil) == "INVALID_ARGUMENT")
    #expect(SideChat.displayTitle("[https://example.com/bug/123](https://example.com/bug/123)", firstMessage: nil) == "example.com · 123")
    #expect(SideChat.displayTitle("检查 https://example.com/path?token=abc", firstMessage: nil) == "检查")
}
