import SwiftUI
import AgentPetCore

/// Floating dark glass hover card showing CLI type, PID, project name, cwd, and live status.
struct AgentTooltipView: View {
    let agent: AgentInstance

    private var isIdleUnread: Bool {
        agent.state == .idle && agent.hasUnread
    }

    private var statusBadgeColor: Color {
        if isIdleUnread {
            return Color(red: 1.0, green: 0.34, blue: 0.42)
        }
        switch agent.state {
        case .working: return Color(red: 0.22, green: 0.85, blue: 0.50)
        case .waiting: return Color(red: 1.0, green: 0.78, blue: 0.22)
        case .idle: return Color(red: 0.62, green: 0.70, blue: 0.84)
        }
    }

    private var statusTitle: String {
        if isIdleUnread {
            return "有未讀訊息（閒置中）"
        }
        return agent.state.displayName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(agent.theme.bodyPrimary.swiftUIColor)
                    .frame(width: 8, height: 8)

                Text(agent.cliDisplayName)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.white)

                Spacer(minLength: 8)

                Text("PID \(agent.pid)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.68))
            }

            Divider()
                .background(Color.white.opacity(0.14))

            HStack(spacing: 6) {
                Text("專案")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(width: 28, alignment: .leading)

                Text(agent.projectLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }

            if let cwd = agent.cwd, !cwd.isEmpty {
                Text(abbreviatedPath(cwd))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            HStack(spacing: 6) {
                Text("狀態")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(width: 28, alignment: .leading)

                HStack(spacing: 4) {
                    Circle()
                        .fill(statusBadgeColor)
                        .frame(width: 6, height: 6)
                    Text(statusTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(statusBadgeColor)
                }
            }

            Text("\(agent.statusDetail) · \(agent.statusSource)")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.72))
                .lineLimit(2)

            HStack(spacing: 4) {
                Text(agent.avatar.summaryLabel)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.48))
                Spacer(minLength: 4)
                Text(isIdleUnread ? "點擊閱讀回覆 · 右鍵已讀" : "點擊對話 · 右鍵選單")
                    .font(.system(size: 9.5))
                    .foregroundColor(isIdleUnread ? statusBadgeColor : agent.theme.accentColor.swiftUIColor.opacity(0.85))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(minWidth: 215, maxWidth: 270, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(red: 0.10, green: 0.11, blue: 0.15).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(agent.theme.accentColor.swiftUIColor.opacity(0.45), lineWidth: 1)
                )
        )
        .padding(4)
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
