import AppKit
import SwiftUI
import AgentPetCore

/// Telegram-inspired floating Messenger launcher supporting two persisted widths:
/// - `compactRail` (default, ~68pt): vertical single-column circle avatar rail.
/// - `expandedList` (~308pt): Telegram Desktop sidebar contact list.
/// Both share the exact same `ChatPanelController` and `NewAgentPanelController` as Pet mode.
struct MessengerLauncherView: View {
    @ObservedObject var monitor: AgentMonitor
    let activeChatAgentId: String?
    let compactRailNeedsScroll: Bool
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let onOpenChat: (AgentInstance) -> Void
    let onOpenNewAgent: () -> Void
    let onNotificationTap: () -> Void
    let onToggleLayout: () -> Void
    let onSwitchToPet: () -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onHeightChanged: (CGFloat) -> Void
    let onDragEnd: () -> Void

    @State private var searchQuery = ""
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFocused: Bool

    private var isCompactRail: Bool {
        monitor.messengerLayout == .compactRail
    }

    private var contacts: [MessengerContactSummary] {
        monitor.messengerContacts(searchQuery: isCompactRail ? "" : searchQuery)
    }

    var body: some View {
        if isCompactRail {
            compactRailBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            VStack(spacing: 0) {
                MessengerVerticalResizeHandle(
                    edge: .top,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    onResizeFinished: onHeightChanged
                )
                .frame(height: 6)

                expandedListBody

                MessengerVerticalResizeHandle(
                    edge: .bottom,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    onResizeFinished: onHeightChanged
                )
                .frame(height: 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(hex: 0x131A24, opacity: 0.96))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - Compact Rail Mode (~68pt frameless floating vertical circle-avatar column)

    private var compactRailBody: some View {
        VStack(spacing: 6) {
            // Standalone floating drag grip pill (transparent gaps around it pass clicks through).
            Capsule()
                .fill(Color(hex: 0x151D29, opacity: 0.84))
                .overlay(
                    Capsule()
                        .fill(Color.white.opacity(0.42))
                        .frame(width: 18, height: 2.5)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.8)
                )
                .frame(width: 34, height: 14)
                .shadow(color: .black.opacity(0.32), radius: 3, x: 0, y: 1.5)
                .overlay(MessengerWindowDragOverlay(onDragEnd: onDragEnd))
                .help("拖曳移動通訊列位置")

            NotificationIconButton(
                summary: monitor.notificationSummary,
                style: .compactRail,
                onTap: onNotificationTap
            )

            HStack(spacing: 6) {
                compactToolButton(
                    symbol: "sidebar.leading",
                    helpText: "展開聯絡人清單"
                ) {
                    onToggleLayout()
                }

                compactToolButton(
                    symbol: "pawprint.fill",
                    helpText: "切換回桌寵模式 (Pet)"
                ) {
                    onSwitchToPet()
                }
            }
            .frame(height: 26)

            if !contacts.isEmpty {
                if compactRailNeedsScroll {
                    ScrollView(.vertical, showsIndicators: false) {
                        compactRailAvatarStack
                    }
                    .padding(.top, 2)
                } else {
                    compactRailAvatarStack
                        .padding(.top, 2)
                }
            }

            Button(action: onOpenNewAgent) {
                Image(systemName: "plus")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.92))
                    .frame(width: 36, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(hex: 0x151D29, opacity: 0.86))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1.0)
                            )
                    )
                    .shadow(color: .black.opacity(0.36), radius: 4, x: 0, y: 2)
            }
            .buttonStyle(.plain)
            .help("新增 Agent")
            .padding(.top, 2)
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var compactRailAvatarStack: some View {
        VStack(spacing: 8) {
            ForEach(contacts) { contact in
                CompactRailAvatarItem(
                    contact: contact,
                    isSelected: activeChatAgentId == contact.id,
                    onTap: { onOpenChat(contact.agent) },
                    onFocusHost: { onFocusHost(contact.agent) },
                    onOpenInIDE: { onOpenInIDE(contact.agent) },
                    onMarkAsRead: { onMarkAsRead(contact.agent) },
                    onExpandList: onToggleLayout,
                    onSwitchToPet: onSwitchToPet,
                    onTerminate: { force in onTerminateAgent(contact.agent, force) }
                )
            }
        }
        .padding(.vertical, 4)
    }

    private func compactToolButton(
        symbol: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(Color(hex: 0x151D29, opacity: 0.86))
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.9)
                        )
                )
                .shadow(color: .black.opacity(0.34), radius: 3.5, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    // MARK: - Expanded Contact List Mode (~308pt Telegram Desktop sidebar)

    private var expandedListBody: some View {
        VStack(spacing: 0) {
            expandedHeaderBar

            if isSearchExpanded || !searchQuery.isEmpty {
                searchBar
            }

            Divider().background(Color.white.opacity(0.08))

            if contacts.isEmpty {
                emptyListState
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(contacts) { contact in
                            MessengerContactRow(
                                contact: contact,
                                isSelected: activeChatAgentId == contact.id,
                                onTap: { onOpenChat(contact.agent) },
                                onFocusHost: { onFocusHost(contact.agent) },
                                onOpenInIDE: { onOpenInIDE(contact.agent) },
                                onMarkAsRead: { onMarkAsRead(contact.agent) },
                                onCollapseToRail: onToggleLayout,
                                onSwitchToPet: onSwitchToPet,
                                onTerminate: { force in onTerminateAgent(contact.agent, force) }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var expandedHeaderBar: some View {
        HStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.40))

                Text("AgentPet")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.95))

                if !monitor.agents.isEmpty {
                    Text("\(monitor.agents.count)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.70))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .overlay(MessengerWindowDragOverlay(onDragEnd: onDragEnd))

            NotificationIconButton(
                summary: monitor.notificationSummary,
                style: .inline,
                onTap: onNotificationTap
            )

            headerIconButton(
                symbol: "magnifyingglass",
                isActive: isSearchExpanded || !searchQuery.isEmpty,
                helpText: "搜尋專案或對話"
            ) {
                if isSearchExpanded && searchQuery.isEmpty {
                    isSearchExpanded = false
                    isSearchFocused = false
                } else {
                    isSearchExpanded = true
                    isSearchFocused = true
                }
            }

            headerIconButton(symbol: "plus", isActive: false, helpText: "新增 Agent") {
                onOpenNewAgent()
            }

            headerIconButton(
                symbol: "sidebar.right",
                isActive: false,
                helpText: "收合為圓形頭像列"
            ) {
                onToggleLayout()
            }

            headerIconButton(
                symbol: "pawprint.fill",
                isActive: false,
                helpText: "切換回桌寵模式 (Pet)"
            ) {
                onSwitchToPet()
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func headerIconButton(
        symbol: String,
        isActive: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(isActive ? Color(hex: 0x58B4FF) : .white.opacity(0.74))
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(isActive ? Color(hex: 0x3390EC, opacity: 0.22) : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundColor(.white.opacity(0.45))

            TextField("搜尋專案、CLI 或狀態...", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundColor(.white)
                .focused($isSearchFocused)

            if !searchQuery.isEmpty {
                Button(action: { searchQuery = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.48))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .glassBox(radius: 9, fill: Color.white.opacity(0.06), stroke: Color.white.opacity(0.10), lineWidth: 0.8)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var emptyListState: some View {
        VStack(spacing: 8) {
            Image(systemName: monitor.agents.isEmpty ? "bubble.left.and.bubble.right" : "magnifyingglass")
                .font(.system(size: 22))
                .foregroundColor(.white.opacity(0.28))

            Text(monitor.agents.isEmpty ? "目前沒有活躍中的 Agent" : "找不到符合「\(searchQuery)」的對話")
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.66))

            if monitor.agents.isEmpty {
                Button(action: onOpenNewAgent) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("新增 Agent")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .glassPill(fill: Color(hex: 0x3390EC, opacity: 0.78), stroke: Color(hex: 0x6BB8FF, opacity: 0.75))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
    }
}

// MARK: - Shared Avatar & Status Color Helpers

private enum MessengerPalette {
    static func statusDotColor(for status: MessengerRowStatus) -> Color {
        switch status {
        case .waitingPermission: return Color(hex: 0xFF9F43)
        case .error:             return Color(hex: 0xFF5D5D)
        case .thinking:          return Color(hex: 0x47E08A)
        case .idle:              return Color(hex: 0x8A99AE)
        }
    }

    static func badgeFill(for status: MessengerRowStatus) -> Color {
        switch status {
        case .waitingPermission: return Color(hex: 0xFF8A2B)
        case .error:             return Color(hex: 0xE5484D)
        case .thinking, .idle:   return Color(hex: 0x3390EC)
        }
    }
}

private struct MessengerAvatarBadgeView: View {
    let contact: MessengerContactSummary
    let diameter: CGFloat
    let isSelected: Bool
    let isHovered: Bool
    let showTopRightBadge: Bool
    var isFloating: Bool = false

    private var ringColor: Color {
        if isSelected { return Color(hex: 0x58B4FF, opacity: 0.92) }
        if contact.isUrgentBadge { return MessengerPalette.badgeFill(for: contact.status).opacity(0.88) }
        if isHovered { return contact.agent.theme.accentColor.swiftUIColor.opacity(0.90) }
        return contact.agent.theme.accentColor.swiftUIColor.opacity(isFloating ? 0.50 : 0.32)
    }

    var body: some View {
        ZStack {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    if isFloating {
                        Circle()
                            .fill(Color(hex: 0x151D29, opacity: 0.90))
                    }
                    Circle()
                        .fill(contact.agent.theme.bodyPrimary.swiftUIColor.opacity(0.22))
                        .overlay(
                            Circle().strokeBorder(ringColor, lineWidth: isSelected || contact.isUrgentBadge ? 1.5 : 1.0)
                        )

                    AgentCharacterView(agent: contact.agent)
                        .scaleEffect(diameter / 74.0)
                        .frame(width: diameter - 4, height: diameter - 4)
                        .clipShape(Circle())
                }
                .frame(width: diameter, height: diameter)
                .shadow(
                    color: isFloating ? .black.opacity(0.38) : .clear,
                    radius: isFloating ? 4.5 : 0,
                    x: 0,
                    y: isFloating ? 2 : 0
                )

                Circle()
                    .fill(MessengerPalette.statusDotColor(for: contact.status))
                    .frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color(hex: 0x131A24), lineWidth: 1.8))
                    .offset(x: 1, y: 1)
            }

            if showTopRightBadge && contact.badgeCount > 0 {
                Text(contact.status == .error ? "!" : "\(contact.badgeCount)")
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(MessengerPalette.badgeFill(for: contact.status)))
                    .overlay(Capsule().strokeBorder(Color(hex: 0x131A24), lineWidth: 1.2))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .offset(x: 4, y: -3)
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

private struct MessengerContactContextMenu: View {
    let contact: MessengerContactSummary
    let toggleLayoutTitle: String
    let onOpenChat: () -> Void
    let onFocusHost: () -> Void
    let onOpenInIDE: () -> Void
    let onMarkAsRead: () -> Void
    let onToggleLayout: () -> Void
    let onSwitchToPet: () -> Void
    let onTerminate: (Bool) -> Void

    var body: some View {
        if contact.agent.hasUnread {
            Button("標記為已讀", action: onMarkAsRead)
            Divider()
        }
        Button("開啟對話框", action: onOpenChat)
        Button("聚焦所屬視窗 (Terminal / IDE)", action: onFocusHost)
        Button("用 IDE 開啟此專案", action: onOpenInIDE)
        Divider()
        Button(toggleLayoutTitle, action: onToggleLayout)
        Button("切換為桌寵模式 (Pet)", action: onSwitchToPet)
        Divider()
        Button("關閉此進程 (PID \(contact.agent.pid))") { onTerminate(false) }
        Button("強制結束進程 (SIGKILL)") { onTerminate(true) }
    }
}

// MARK: - Compact Rail Circle Avatar Item

private struct CompactRailAvatarItem: View {
    let contact: MessengerContactSummary
    let isSelected: Bool
    let onTap: () -> Void
    let onFocusHost: () -> Void
    let onOpenInIDE: () -> Void
    let onMarkAsRead: () -> Void
    let onExpandList: () -> Void
    let onSwitchToPet: () -> Void
    let onTerminate: (Bool) -> Void

    @State private var isHovered = false

    private var tooltipText: String {
        "\(contact.agent.projectLabel) (\(contact.agent.cliDisplayName))\n\(contact.previewText)"
    }

var body: some View {
        Button(action: onTap) {
            VStack(spacing: 3) {
                MessengerAvatarBadgeView(
                    contact: contact,
                    diameter: 56,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    showTopRightBadge: true,
                    isFloating: true
                )
                .frame(width: 58, height: 58)
                .scaleEffect(isHovered ? 1.07 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isHovered)

                Text(contact.agent.projectLabel)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 78)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(Color(hex: 0x151D29, opacity: 0.86))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
                            )
                    )
                    .shadow(color: .black.opacity(0.32), radius: 2, x: 0, y: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltipText)
        .contextMenu {
            MessengerContactContextMenu(
                contact: contact,
                toggleLayoutTitle: "展開聯絡人清單",
                onOpenChat: onTap,
                onFocusHost: onFocusHost,
                onOpenInIDE: onOpenInIDE,
                onMarkAsRead: onMarkAsRead,
                onToggleLayout: onExpandList,
                onSwitchToPet: onSwitchToPet,
                onTerminate: onTerminate
            )
        }
    }
}

// MARK: - Telegram-Style Expanded Contact Row

private struct MessengerContactRow: View {
    let contact: MessengerContactSummary
    let isSelected: Bool
    let onTap: () -> Void
    let onFocusHost: () -> Void
    let onOpenInIDE: () -> Void
    let onMarkAsRead: () -> Void
    let onCollapseToRail: () -> Void
    let onSwitchToPet: () -> Void
    let onTerminate: (Bool) -> Void

    @State private var isHovered = false

    private var previewColor: Color {
        switch contact.status {
        case .waitingPermission: return Color(hex: 0xFFD08A)
        case .error:             return Color(hex: 0xFFA4A4)
        case .thinking:          return Color(hex: 0x8EF0B6)
        case .idle:              return Color.white.opacity(contact.agent.hasUnread ? 0.84 : 0.56)
        }
    }

    private var rowBackground: Color {
        if isSelected { return Color(hex: 0x3390EC, opacity: 0.22) }
        if isHovered { return Color.white.opacity(0.065) }
        return .clear
    }

    private var providerShortTag: String {
        switch contact.agent.providerId.lowercased() {
        case "claude": return "Claude"
        case "codex":  return "Codex"
        case "agy":    return "Agy"
        default:       return contact.agent.providerId
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                MessengerAvatarBadgeView(
                    contact: contact,
                    diameter: 38,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    showTopRightBadge: false
                )

                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 5) {
                        Text(contact.agent.projectLabel)
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.95))
                            .lineLimit(1)

                        Text(providerShortTag)
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(contact.agent.theme.accentColor.swiftUIColor.opacity(0.88))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(contact.agent.theme.bodyPrimary.swiftUIColor.opacity(0.18))
                            )

                        Spacer(minLength: 4)

                        Text(MessengerAggregator.formatTimestamp(contact.sortTimestamp))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.45))
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        Text(contact.previewText)
                            .font(.system(size: 11))
                            .foregroundColor(previewColor)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if contact.badgeCount > 0 {
                            Text(contact.status == .error ? "!" : "\(contact.badgeCount)")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(MessengerPalette.badgeFill(for: contact.status)))
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(rowBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color(hex: 0x58B4FF, opacity: 0.40) : .clear,
                                lineWidth: 0.9
                            )
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu {
            MessengerContactContextMenu(
                contact: contact,
                toggleLayoutTitle: "收合為圓形頭像列",
                onOpenChat: onTap,
                onFocusHost: onFocusHost,
                onOpenInIDE: onOpenInIDE,
                onMarkAsRead: onMarkAsRead,
                onToggleLayout: onCollapseToRail,
                onSwitchToPet: onSwitchToPet,
                onTerminate: onTerminate
            )
        }
    }
}

// MARK: - Header Window Drag & Vertical Edge Resize Handles

private struct MessengerWindowDragOverlay: NSViewRepresentable {
    let onDragEnd: () -> Void

    func makeNSView(context: Context) -> DragHandleNSView {
        let view = DragHandleNSView()
        view.onDragEnd = onDragEnd
        return view
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {
        nsView.onDragEnd = onDragEnd
    }

    final class DragHandleNSView: NSView {
        var onDragEnd: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
            onDragEnd?()
        }
    }
}

private struct MessengerVerticalResizeHandle: NSViewRepresentable {
    enum Edge {
        case top
        case bottom
    }

    let edge: Edge
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let onResizeFinished: (CGFloat) -> Void

    func makeNSView(context: Context) -> VerticalResizeNSView {
        let view = VerticalResizeNSView(edge: edge, minHeight: minHeight, maxHeight: maxHeight)
        view.onResizeFinished = onResizeFinished
        return view
    }

    func updateNSView(_ nsView: VerticalResizeNSView, context: Context) {
        nsView.edge = edge
        nsView.minHeight = minHeight
        nsView.maxHeight = maxHeight
        nsView.onResizeFinished = onResizeFinished
    }

    final class VerticalResizeNSView: NSView {
        var edge: Edge
        var minHeight: CGFloat
        var maxHeight: CGFloat
        var onResizeFinished: ((CGFloat) -> Void)?

        private var startMouseY: CGFloat = 0
        private var startFrame: NSRect = .zero
        private var isDragging = false

        init(edge: Edge, minHeight: CGFloat, maxHeight: CGFloat) {
            self.edge = edge
            self.minHeight = minHeight
            self.maxHeight = maxHeight
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            isDragging = true
            startMouseY = NSEvent.mouseLocation.y
            startFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let window else { return }
            let deltaY = NSEvent.mouseLocation.y - startMouseY
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame
            let maxAllowedHeight = visible.map { min(maxHeight, $0.height - 16) } ?? maxHeight

            var nextFrame = startFrame
            switch edge {
            case .top:
                let rawHeight = startFrame.height + deltaY
                let clampedHeight = min(max(rawHeight, minHeight), maxAllowedHeight)
                nextFrame.size.height = clampedHeight
                if let visible, nextFrame.maxY > visible.maxY - 8 {
                    nextFrame.size.height = max(minHeight, visible.maxY - 8 - nextFrame.minY)
                }
            case .bottom:
                let rawHeight = startFrame.height - deltaY
                let clampedHeight = min(max(rawHeight, minHeight), maxAllowedHeight)
                var nextMinY = startFrame.maxY - clampedHeight
                if let visible, nextMinY < visible.minY + 8 {
                    nextMinY = visible.minY + 8
                }
                nextFrame.origin.y = nextMinY
                nextFrame.size.height = max(minHeight, startFrame.maxY - nextMinY)
            }

            window.setFrame(nextFrame, display: true)
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            if let window {
                onResizeFinished?(window.frame.height)
            }
        }
    }
}
