import CodexIslandCore
import SwiftUI

enum SideChatFilter: CaseIterable {
    case all, running, unread, completed

    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .all: language.text("All", "全部")
        case .running: language.text("Running", "运行中")
        case .unread: language.text("Unread", "未读")
        case .completed: language.text("Done", "已完成")
        }
    }
}

struct SideChatOverview {
    let chats: [SideChat]
    let unreadIDs: Set<String>?

    func filtered(_ filter: SideChatFilter) -> [SideChat] {
        switch filter {
        case .all: chats
        case .running: chats.filter { $0.status == .running }
        case .completed: chats.filter { $0.status == .completed }
        case .unread: chats.filter { unreadIDs?.contains($0.id) == true }
        }
    }

    func highlight(at date: Date) -> SideChat? {
        // Provider order is newest first. A pending question always wins over a completion.
        chats.first { $0.status == .waiting } ?? chats.first { ($0.highlightUntil ?? .distantPast) > date }
    }
}

private extension SideChat.Status {
    func label(_ language: InterfaceLanguage) -> String {
        switch self {
        case .waiting: language.text("Input needed", "等待输入")
        case .running: language.text("Running", "运行中")
        case .completed: language.text("Done", "已完成")
        case .stopped: language.text("Stopped", "已停止")
        case .unknown: language.text("Status unavailable", "状态未知")
        }
    }

    var tint: Color {
        switch self {
        case .waiting: IslandPalette.tool
        case .running: IslandPalette.running
        case .completed: IslandPalette.completed
        case .stopped, .unknown: IslandPalette.subtitle
        }
    }
}

private extension SideChat {
    func label(_ language: InterfaceLanguage) -> String {
        title.isEmpty ? language.text("Untitled side chat", "未命名侧聊") : title
    }
}

struct SideChatSummary: View {
    let overview: SideChatOverview
    let language: InterfaceLanguage
    let showList: () -> Void
    let open: (SideChat) -> Void

    var body: some View {
        Button(action: showList) {
            HStack(spacing: IslandLayout.sectionSpacing) {
                Label(language.text("Side chats \(overview.chats.count)", "侧聊 \(overview.chats.count)"),
                      systemImage: "arrow.triangle.branch")
                    .foregroundStyle(IslandPalette.title)
                ForEach([SideChat.Status.waiting, .running, .completed], id: \.self) { status in
                    let count = overview.chats.count { $0.status == status }
                    if count > 0 {
                        Text("\(count) \(status.label(language))")
                            .foregroundStyle(status.tint)
                    }
                }
                Spacer(minLength: 0)
                if let text = IslandStatusPresentation.unreadText(
                    count: overview.filtered(.unread).count, language: language
                ) {
                    Text(text).foregroundStyle(IslandPalette.unread)
                }
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .lineLimit(1)
            .monospacedDigit()
        }
        .buttonStyle(IslandButtonStyle())
        .accessibilityHint(language.text("Show side chats", "查看侧聊列表"))
        .accessibilityIdentifier("island.sideChats.show")

        if let chat = overview.highlight(at: Date()) {
            if let expiry = chat.highlightUntil {
                TimelineView(.explicit([Date(), expiry])) { context in
                    if context.date < expiry {
                        highlight(chat)
                    }
                }
                .id(expiry)
            } else {
                highlight(chat)
            }
        }
    }

    private func highlight(_ chat: SideChat) -> some View {
        Button { open(chat) } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right").accessibilityHidden(true)
                Text(chat.status.label(language)).foregroundStyle(chat.status.tint)
                Text(chat.label(language)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .font(IslandTypography.section)
            .foregroundStyle(IslandPalette.subtitle)
            .padding(.horizontal, 10)
            .frame(minHeight: IslandLayout.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(chat.label(language))
        .accessibilityHint(language.text("Open side chat in Codex", "在 Codex 中打开侧聊"))
    }
}

struct SideChatList: View {
    let parentTitle: String
    let overview: SideChatOverview
    let language: InterfaceLanguage
    var minimumListHeight: CGFloat = 120
    let back: () -> Void
    let open: (SideChat) -> Void
    @State private var filter: SideChatFilter = .all

    var body: some View {
        VStack(alignment: .leading, spacing: IslandLayout.sectionSpacing) {
            HStack(spacing: IslandLayout.sectionSpacing) {
                Button(action: back) {
                    Label(language.text("Back", "返回"), systemImage: "chevron.left")
                }
                .buttonStyle(IslandButtonStyle())
                .accessibilityIdentifier("island.sideChats.back")
                Text(parentTitle).font(IslandTypography.heading).lineLimit(1).help(parentTitle)
                Spacer()
                Text(language.text("Side chats \(overview.chats.count)", "侧聊 \(overview.chats.count)"))
                    .font(IslandTypography.section)
                    .foregroundStyle(IslandPalette.subtitle)
                    .fixedSize()
            }
            IslandChoiceGroup(
                title: language.text("Filter side chats", "筛选侧聊"),
                options: SideChatFilter.allCases.filter { $0 != .unread || overview.unreadIDs != nil },
                selection: $filter
            ) { option in
                Text("\(option.title(language))  \(overview.filtered(option).count)").monospacedDigit()
            }
            IslandPanelScrollView {
                let visible = overview.filtered(filter)
                VStack(alignment: .leading, spacing: IslandLayout.sectionSpacing) {
                    if visible.isEmpty {
                        Text(language.text("No matching side chats", "暂无符合条件的侧聊"))
                            .font(IslandTypography.body)
                            .foregroundStyle(IslandPalette.subtitle)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    ForEach(SideChat.Status.allCases, id: \.self) { status in
                        let group = visible.filter { $0.status == status }
                        if !group.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(status.label(language))  \(group.count)")
                                    .font(IslandTypography.section)
                                    .foregroundStyle(status.tint)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(group) { chat in
                                    row(chat)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(filter)
            // Keep the controls fixed and the panel under the pointer when filtering.
            .frame(height: max(minimumListHeight, min(420, CGFloat(overview.chats.count) * 44 + 32)))
        }
        .onChange(of: overview.unreadIDs == nil) { _, unavailable in
            if unavailable && filter == .unread { filter = .all }
        }
    }

    private func row(_ chat: SideChat) -> some View {
        Button { open(chat) } label: {
            HStack(spacing: 10) {
                Circle().fill(chat.status.tint).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(chat.label(language))
                    .font(IslandTypography.body)
                    .foregroundStyle(IslandPalette.title)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if overview.unreadIDs?.contains(chat.id) == true {
                    IslandUnreadBadge(language: language)
                }
                Text(language.relativeAgeText(for: chat.timestamp))
                    .foregroundStyle(IslandPalette.subtitle)
                    .fixedSize()
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .frame(minHeight: IslandLayout.controlHeight)
        }
        .buttonStyle(IslandButtonStyle())
        .help(chat.label(language))
        .accessibilityValue(chat.status.label(language))
        .accessibilityHint(language.text("Open side chat in Codex", "在 Codex 中打开侧聊"))
        .accessibilityIdentifier("island.sideChat.\(chat.id)")
    }
}
