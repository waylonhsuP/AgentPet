import SwiftUI
import AgentPetCore

/// Clean Telegram-inspired SF Symbols notification button shared by Messenger rail/header and Pet dock.
struct NotificationIconButton: View {
    enum Style {
        case compactRail
        case inline
        case floatingPill
    }

    let summary: NotificationSummary
    let style: Style
    let onTap: () -> Void
    @State private var isHovered = false

    private var symbolName: String {
        summary.hasPending ? "bell.badge.fill" : "bell"
    }

    private var iconColor: Color {
        switch summary.urgency {
        case .waitingPermission: return Color(hex: 0xFF9F43)
        case .error:             return Color(hex: 0xFF5D5D)
        case .unread:            return Color(hex: 0x58B4FF)
        case .none:              return Color.white.opacity(isHovered ? 0.92 : 0.68)
        }
    }

    private var badgeFill: Color {
        switch summary.urgency {
        case .waitingPermission: return Color(hex: 0xFF8A2B)
        case .error:             return Color(hex: 0xE5484D)
        case .unread:            return Color(hex: 0x3390EC)
        case .none:              return .clear
        }
    }

    private var helpText: String {
        switch summary.urgency {
        case .waitingPermission:
            return "\(summary.waitingPermissionCount) 個 Agent 等待權限確認 · 點擊開啟對話"
        case .error:
            return "\(summary.errorCount) 個 Agent 發生錯誤 · 點擊查看對話"
        case .unread:
            return "\(summary.unreadCount) 則未讀回覆 · 點擊開啟最新對話"
        case .none:
            return "無待處理通知 · 點擊聚焦入口視窗"
        }
    }

    var body: some View {
        Button(action: onTap) {
            switch style {
            case .compactRail:
                compactRailBody
            case .inline:
                inlineBody
            case .floatingPill:
                floatingPillBody
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }

    private var compactRailBody: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: symbolName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: 36, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(hex: 0x151D29, opacity: isHovered ? 0.94 : 0.86))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(
                                    summary.urgency.isHighPriority
                                        ? badgeFill.opacity(isHovered ? 0.28 : 0.20)
                                        : Color.white.opacity(isHovered ? 0.10 : 0.04)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(
                                    summary.hasPending
                                        ? badgeFill.opacity(isHovered ? 0.90 : 0.65)
                                        : Color.white.opacity(isHovered ? 0.34 : 0.20),
                                    lineWidth: 1.0
                                )
                        )
                )
                .shadow(color: .black.opacity(0.36), radius: 4, x: 0, y: 2)

            if summary.totalPendingCount > 0 {
                Text(badgeLabel)
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(badgeFill))
                    .overlay(Capsule().strokeBorder(Color(hex: 0x131A24), lineWidth: 1.2))
                    .offset(x: 5, y: -4)
            }
        }
    }

    private var inlineBody: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(iconColor)
            if summary.totalPendingCount > 0 {
                Text(badgeLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(badgeFill))
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .glassPill(
            fill: summary.urgency.isHighPriority
                ? badgeFill.opacity(isHovered ? 0.28 : 0.18)
                : Color.white.opacity(isHovered ? 0.14 : 0.08),
            stroke: summary.hasPending
                ? badgeFill.opacity(isHovered ? 0.85 : 0.55)
                : Color.white.opacity(isHovered ? 0.26 : 0.14),
            lineWidth: 0.9
        )
    }

    private var floatingPillBody: some View {
        HStack(spacing: 3.5) {
            Image(systemName: symbolName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(iconColor)
            if summary.totalPendingCount > 0 {
                Text(badgeLabel)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(badgeFill))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .glassPill(
            fill: summary.urgency.isHighPriority
                ? badgeFill.opacity(isHovered ? 0.36 : 0.24)
                : Color.black.opacity(isHovered ? 0.78 : 0.46),
            stroke: summary.hasPending
                ? badgeFill.opacity(isHovered ? 0.95 : 0.70)
                : Color.white.opacity(isHovered ? 0.42 : 0.20),
            lineWidth: 1
        )
    }

    private var badgeLabel: String {
        summary.totalPendingCount > 99 ? "99+" : "\(summary.totalPendingCount)"
    }
}
