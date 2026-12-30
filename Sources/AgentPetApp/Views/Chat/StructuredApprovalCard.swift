import SwiftUI
import AgentPetCore

struct StructuredApprovalCard: View {
    let request: ApprovalRequest
    let pendingCount: Int
    let isSubmitting: Bool
    let onAllow: () -> Void
    let onDeny: () -> Void
    let onSelectOption: (ApprovalOption) -> Void
    let onDismiss: () -> Void

    private var isChoicePrompt: Bool {
        request.kind == .choice && !request.options.isEmpty
    }

    private var hasNativePermissionOptions: Bool {
        request.kind == .permission && request.options.count > 1
    }

    private var headerIcon: String {
        if !request.isInteractive { return "exclamationmark.shield.fill" }
        return isChoicePrompt ? "questionmark.circle.fill" : "hand.raised.fill"
    }

    private var headerIconColor: Color {
        if !request.isInteractive { return Color(hex: 0xFF9F66) }
        return isChoicePrompt ? Color(hex: 0x7FE3FF) : Color(hex: 0xFFD066)
    }

    private var headerTitleColor: Color {
        if !request.isInteractive { return Color(hex: 0xFFD6B8) }
        return isChoicePrompt ? Color(hex: 0xC8F1FF) : Color(hex: 0xFFE6A8)
    }

    private var cardFill: Color {
        if !request.isInteractive { return Color(hex: 0x472315, opacity: 0.58) }
        return isChoicePrompt ? Color(hex: 0x12324A, opacity: 0.58) : Color(hex: 0x453210, opacity: 0.55)
    }

    private var cardStroke: Color {
        if !request.isInteractive { return Color(hex: 0xFF8C52, opacity: 0.68) }
        return isChoicePrompt ? Color(hex: 0x5CC8FF, opacity: 0.65) : Color(hex: 0xFFC738, opacity: 0.65)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: headerIcon)
                    .font(.system(size: 11))
                    .foregroundColor(headerIconColor)
                Text(request.title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(headerTitleColor)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pendingCount > 1 {
                    Text("還有 \(pendingCount - 1) 項")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundColor(headerTitleColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(cardStroke.opacity(0.32)))
                }
                if let tool = request.toolName, !tool.isEmpty {
                    Text(tool)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.86))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
            }

            Text(request.detail)
                .font(.system(size: 10.5, design: isChoicePrompt ? .default : .monospaced))
                .foregroundColor(.white.opacity(0.92))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.35)))

            if request.isInteractive {
                if isChoicePrompt {
                    choiceOptionsSection
                } else if hasNativePermissionOptions {
                    nativePermissionOptionsSection
                } else {
                    binaryPermissionSection
                }
            } else {
                nonInteractiveSection
            }
        }
        .padding(10)
        .glassBox(
            radius: 11,
            fill: cardFill,
            stroke: cardStroke,
            lineWidth: 1.0
        )
    }

    private var choiceOptionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(request.options) { option in
                Button(action: { onSelectOption(option) }) {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundColor(option.isDestructive ? Color(hex: 0xFFC2BA) : .white.opacity(0.95))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let desc = option.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.white.opacity(0.66))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if isSubmitting {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(option.isDestructive ? Color(hex: 0xFF8C7E) : Color(hex: 0x7FE3FF))
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassBox(
                        radius: 8,
                        fill: option.isDestructive
                            ? Color(hex: 0x732626, opacity: 0.45)
                            : Color(hex: 0x1B4D6E, opacity: 0.42),
                        stroke: option.isDestructive
                            ? Color(hex: 0xFF7A6B, opacity: 0.55)
                            : Color(hex: 0x7FE3FF, opacity: 0.48),
                        lineWidth: 0.85
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)
            }

            HStack {
                Spacer(minLength: 0)
                dismissButton
            }
        }
    }

    private var nativePermissionOptionsSection: some View {
        let firstNonDestructiveId = request.options.first(where: { !$0.isDestructive })?.id
        let useCompactRow = request.options.count <= 3
            && request.options.allSatisfy { ($0.description?.isEmpty ?? true) && $0.label.count <= 16 }

        return VStack(alignment: .leading, spacing: 6) {
            if useCompactRow {
                HStack(spacing: 6) {
                    ForEach(request.options) { option in
                        nativePermissionPillButton(
                            option,
                            isPrimaryAllow: option.id == firstNonDestructiveId
                        )
                    }
                    Spacer(minLength: 4)
                    dismissButton
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(request.options) { option in
                        nativePermissionRowButton(
                            option,
                            isPrimaryAllow: option.id == firstNonDestructiveId
                        )
                    }
                }
                HStack {
                    Spacer(minLength: 0)
                    dismissButton
                }
            }
        }
    }

    private func nativePermissionPillButton(_ option: ApprovalOption, isPrimaryAllow: Bool) -> some View {
        Button(action: { onSelectOption(option) }) {
            HStack(spacing: 4) {
                if isSubmitting {
                    ProgressView().controlSize(.mini).scaleEffect(0.6)
                } else {
                    Image(systemName: option.isDestructive ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                }
                Text(option.label)
                    .font(.system(size: 10, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundColor(isPrimaryAllow ? .black.opacity(0.90) : .white)
            .padding(.horizontal, 10).padding(.vertical, 5.5)
            .background(
                Capsule().fill(
                    option.isDestructive
                        ? Color(hex: 0xB83B3B, opacity: 0.85)
                        : (isPrimaryAllow ? Color(hex: 0x59E099) : Color(hex: 0x266B4E, opacity: 0.80))
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
        .help(option.description ?? option.label)
    }

    private func nativePermissionRowButton(_ option: ApprovalOption, isPrimaryAllow: Bool) -> some View {
        Button(action: { onSelectOption(option) }) {
            HStack(alignment: .center, spacing: 6) {
                if isSubmitting {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                } else {
                    Image(systemName: option.isDestructive ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundColor(
                            option.isDestructive
                                ? Color(hex: 0xFF9E94)
                                : (isPrimaryAllow ? Color(hex: 0x59E099) : Color(hex: 0x8AF5B8))
                        )
                }
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(option.label)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.95))
                    if let desc = option.description, !desc.isEmpty {
                        Text(desc)
                            .font(.system(size: 9.5))
                            .foregroundColor(.white.opacity(0.66))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassBox(
                radius: 8,
                fill: option.isDestructive
                    ? Color(hex: 0x8A2B2B, opacity: 0.50)
                    : (isPrimaryAllow ? Color(hex: 0x1F5E41, opacity: 0.65) : Color.white.opacity(0.08)),
                stroke: option.isDestructive
                    ? Color(hex: 0xFF7A6B, opacity: 0.55)
                    : (isPrimaryAllow ? Color(hex: 0x59E099, opacity: 0.68) : Color.white.opacity(0.18)),
                lineWidth: 0.85
            )
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
    }

    private var binaryPermissionSection: some View {
        HStack(spacing: 8) {
            Button(action: onAllow) {
                HStack(spacing: 4) {
                    if isSubmitting {
                        ProgressView().controlSize(.mini).scaleEffect(0.65)
                    } else {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 10.5))
                    }
                    Text("允許 (Allow)").font(.system(size: 10.5, weight: .bold))
                }
                .foregroundColor(.black.opacity(0.90))
                .padding(.horizontal, 12).padding(.vertical, 5.5)
                .background(Capsule().fill(Color(hex: 0x59E099)))
            }
            .buttonStyle(.plain)
            .disabled(isSubmitting)

            Button(action: onDeny) {
                HStack(spacing: 4) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10.5))
                    Text("拒絕 (Deny)").font(.system(size: 10.5, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 5.5)
                .background(Capsule().fill(Color(hex: 0xB83B3B, opacity: 0.85)))
            }
            .buttonStyle(.plain)
            .disabled(isSubmitting)

            Spacer(minLength: 4)
            dismissButton
        }
    }

    private var nonInteractiveSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("此回合已因權限不足結束，無法透過對話補同意；請忽略或調整上方權限模式後重試。")
                .font(.system(size: 9.5, design: .rounded))
                .foregroundColor(.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(action: onDismiss) {
                    HStack(spacing: 4) {
                        if isSubmitting {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        } else {
                            Image(systemName: "checkmark.circle").font(.system(size: 10.5))
                        }
                        Text("我知道了（忽略提示）").font(.system(size: 10.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 5.5)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                Spacer(minLength: 0)
            }
        }
    }

    private var dismissButton: some View {
        Button(action: onDismiss) {
            Text("忽略")
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .foregroundColor(.white.opacity(0.56))
                .padding(.horizontal, 7).padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
        .help("暫時隱藏此提示卡片（不鎖定下方輸入框）")
    }
}
