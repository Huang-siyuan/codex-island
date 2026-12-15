@testable import CodexIslandApp
@testable import CodexIslandCore
import AppKit
import SwiftUI
import Testing

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["CODEX_ISLAND_RENDER_UI"] == "1"))
func renderSubscriptionQuestionAndSettingsInBothLanguagesAndAppearances() throws {
    let directory = URL(fileURLWithPath: "/tmp/codex-island-ui")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let defaults = UserDefaults.standard
    let originalLanguage = defaults.object(forKey: "interfaceLanguage")
    let originalAppearance = defaults.object(forKey: "islandAppearance")
    defer {
        defaults.set(originalLanguage, forKey: "interfaceLanguage")
        defaults.set(originalAppearance, forKey: "islandAppearance")
    }
    let viewModel = IslandViewModel(focusRouter: FocusRouter(), soundPreferenceStore: SoundPreferenceStore())
    viewModel.subscriptionQuota = try JSONDecoder().decode(SubscriptionQuotaResponse.self, from: Data(#"{"rateLimits":{"limitId":"codex","planType":"pro","credits":{"hasCredits":true,"unlimited":false,"balance":"61752.8573015000"},"primary":{"usedPercent":83,"windowDurationMins":300,"resetsAt":1793885488},"secondary":{"usedPercent":53,"windowDurationMins":10080,"resetsAt":1793885488}}}"#.utf8))
    viewModel.quotaRefreshedAt = Date()
    let questions = try JSONDecoder().decode([CodexQuestion].self, from: Data(#"[{"id":"scope","header":"Scope / 范围","question":"Which implementation should we use? 请选择实现方式。","isOther":true,"options":[{"label":"Recommended / 推荐方案","description":"Keep existing behavior and add the requested controls. 保留现有行为并添加所需控件。"},{"label":"Custom / 自定义","description":"Describe your preferred behavior. 描述你希望的行为。"}]}]"#.utf8))
    let request = CodexQuestionRequest(threadID: "preview", requestID: .number(1), ownerID: "preview", questions: questions)
    viewModel.applyQuestions([request])
    viewModel.activeQuestionID = request.id
    let root = IslandRootView(viewModel: viewModel, panelState: IslandPanelState(), displayPreferences: IslandDisplayPreferences())
    viewModel.unreadSideChatIDs = ["side-3", "side-4", "side-5"]
    viewModel.unreadCodexThreadIDs = ["main"]
    for language in InterfaceLanguage.allCases {
        let title = language.text("Event registration", "活动报名需求开发")
        let chats = sampleSideChats(language: language, title: title)
        func card(_ chats: [SideChat]) -> some View {
            let preview = SessionPreview(
                threadID: "main", title: title, statusText: "Running", sourceLabel: "Codex",
                userPreview: language.text("Review the handover and check the registration flow.", "看看交接文档，帮我梳理一下活动报名流程。"),
                assistantPreview: nil, latestToolSummary: nil, updatedAt: Date(), isPrimary: true, sideChats: chats
            )
            return root.sessionPreviewCard(preview).frame(width: 588)
        }
        defaults.set(language.rawValue, forKey: "interfaceLanguage")
        for appearance in IslandAppearance.allCases {
            defaults.set(appearance.rawValue, forKey: "islandAppearance")
            let single = NSHostingView(rootView: card([chats[0]]))
            let many = NSHostingView(rootView: card(chats))
            #expect(single.fittingSize.height == many.fittingSize.height)
            let pages: [(String, AnyView)] = [
                ("side-summary", AnyView(card(chats))),
                ("quota-question", AnyView(VStack(spacing: 12) {
                    SubscriptionQuotaView(viewModel: viewModel, language: language)
                    CodexQuestionView(viewModel: viewModel, request: request, language: language)
                })),
                ("settings", AnyView(IslandSettingsView(viewModel: viewModel, launchAtLoginStore: viewModel.launchAtLoginStore, displayPreferences: IslandDisplayPreferences())))
            ]
            for (page, content) in pages {
                let host = NSHostingView(rootView: content.padding(16).frame(width: 620)
                    .background(IslandOverlayBackground(appearance: appearance))
                    .foregroundStyle(IslandPalette.title).environment(\.colorScheme, .dark).environment(\.locale, language.locale))
                let size = host.fittingSize
                #expect(size.height > 100 && size.height < 1400)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(page)-\(language.rawValue)-\(appearance.rawValue).png"))
                window.close()
            }
        }
    }
}

private func sampleSideChats(language: InterfaceLanguage, title: String) -> [SideChat] {
    let now = Date()
    let titles = [
        language.text("Confirm required fields", "确认报名必填字段"),
        language.text("Review content filter", "排查敏感词接口异常"),
        language.text("Check traffic allocation", "检查活动投流逻辑"),
        language.text("Investigate link generation failure", "排查活动链接生成失败的问题"),
        language.text("Check test database changes", "检查测试环境 DDL"),
        language.text("Verify registration parameters", "核对活动报名参数"),
    ]
    return (0..<16).map { index in
        let kind: CodexLogEventKind = index == 0 ? .userInputRequested : index < 3 ? .responseCreated : .taskCompleted
        return sampleSideChat(index, kind, at: now.addingTimeInterval(-Double(index * 65)),
                              title: index < titles.count ? titles[index] : "\(title) · \(index)")
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["CODEX_ISLAND_RENDER_UI"] == "1"))
func renderSideChatNavigationAndVerifyAccessibleActions() throws {
    let directory = URL(fileURLWithPath: "/tmp/codex-island-ui")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for language in InterfaceLanguage.allCases {
        let title = language.text("Event registration", "活动报名需求开发")
        let chats = sampleSideChats(language: language, title: title)
        let overview = SideChatOverview(chats: chats, unreadIDs: ["side-3", "side-4", "side-5"])
        for appearance in IslandAppearance.allCases {
            var opened: String?
            var returned = false
            let list = SideChatList(parentTitle: title, overview: overview, language: language,
                                    back: { returned = true }, open: { opened = $0.id })
            let host = NSHostingView(rootView: list.environment(\.accessibilityEnabled, true).padding(16).frame(width: 760)
                .background(IslandOverlayBackground(appearance: appearance))
                .foregroundStyle(IslandPalette.title).environment(\.colorScheme, .dark).environment(\.locale, language.locale))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("side-list-\(language.rawValue)-\(appearance.rawValue).png"))
            func button(at point: NSPoint) throws -> AnyObject {
                let location = window.convertPoint(toScreen: NSPoint(x: point.x, y: host.frame.height - point.y))
                let hit = try #require(host.accessibilityHitTest(location)) as AnyObject
                #expect(hit.accessibilityRole?() == .button)
                return hit
            }
            let row = try button(at: NSPoint(x: 100, y: 129))
            #expect(row.accessibilityIdentifier?() == "island.sideChat.side-0")
            #expect(row.accessibilityPerformPress?() == true)
            #expect(opened == "side-0")
            let unread = try button(at: NSPoint(x: 175, y: 70))
            #expect(unread.accessibilityPerformPress?() == true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let filtered = try button(at: NSPoint(x: 100, y: 129))
            #expect(filtered.accessibilityIdentifier?() == "island.sideChat.side-3")
            let back = try button(at: NSPoint(x: 50, y: 30))
            #expect(back.accessibilityIdentifier?() == "island.sideChats.back")
            #expect(back.accessibilityPerformPress?() == true)
            #expect(returned)
        }
    }
}
