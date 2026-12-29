import SwiftUI
import AgentPetCore

struct StructuredApprovalCard: View {
    let request: ApprovalRequest
    let pendingCount: Int
    let isSubmitting: Bool
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: request.isInteractive ? "hand.raised.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 11))
                    .foregroundColor(request.isInteractive ? Color(hex: 0xFFD066) : Color(hex: 0xFF9F66))
                Text(request.title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(request.isInteractive ? Color(hex: 0xFFE6A8) : Color(hex: 0xFFD6B8))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pendingCount > 1 {
                    Text("還有 \(pendingCount - 1) 項")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundColor(Color(hex: 0xFFE6A8))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(hex: 0xFFC738, opacity: 0.24)))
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
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.90))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.35)))

            if request.isInteractive {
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

                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("此回合已因權限不足結束，無法透過對話補同意；請關閉提示並調整上方權限模式後重試。")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundColor(.white.opacity(0.76))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button(action: onDeny) {
                            HStack(spacing: 4) {
                                if isSubmitting {
                                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                                } else {
                                    Image(systemName: "checkmark.circle").font(.system(size: 10.5))
                                }
                                Text("我知道了（關閉提示）").font(.system(size: 10.5, weight: .bold))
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
        }
        .padding(10)
        .glassBox(
            radius: 11,
            fill: request.isInteractive ? Color(hex: 0x453210, opacity: 0.55) : Color(hex: 0x472315, opacity: 0.58),
            stroke: request.isInteractive ? Color(hex: 0xFFC738, opacity: 0.65) : Color(hex: 0xFF8C52, opacity: 0.68),
            lineWidth: 1.0
        )
    }
}
