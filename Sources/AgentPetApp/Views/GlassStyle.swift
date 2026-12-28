import AppKit
import SwiftUI

extension NSApplication {
    func activateCompat() {
        if #available(macOS 14.0, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

/// Shared borderless, transparent, always-on-top `NSPanel` base for all AgentPet floating windows.
class FloatingGlassPanel: NSPanel {
    var onEscape: (() -> Void)?
    private let allowsKeyFocus: Bool

    init(
        size: NSSize,
        levelOffset: Int = 0,
        resizable: Bool = false,
        canFocus: Bool = false,
        ignoresMouse: Bool = false,
        hasShadow: Bool = true,
        movable: Bool = true
    ) {
        self.allowsKeyFocus = canFocus
        var mask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        if resizable { mask.insert(.resizable) }
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: mask, backing: .buffered, defer: false)

        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + levelOffset)
        collectionBehavior = canFocus ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        self.hasShadow = hasShadow
        hidesOnDeactivate = false
        isMovableByWindowBackground = movable
        ignoresMouseEvents = ignoresMouse
        acceptsMouseMovedEvents = !ignoresMouse
        animationBehavior = canFocus ? .utilityWindow : .none
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onEscape?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if allowsKeyFocus {
            if performStandardEditKeyEquivalent(with: event) { return true }
            if event.type == .keyDown,
               event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "w" {
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Computes a clamped screen frame anchored above (or flipped below) `anchorRect`, or centered if `nil`.
    static func anchoredFrame(
        size: NSSize,
        relativeTo anchorRect: NSRect?,
        margin: CGFloat = 12,
        gap: CGFloat = 12
    ) -> NSRect {
        let screen = anchorRect.flatMap { r in NSScreen.screens.first { $0.frame.intersects(r) } } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let effSize = NSSize(
            width: min(size.width, max(200, visible.width - margin * 2)),
            height: min(size.height, max(72, visible.height - margin * 2))
        )

        var x: CGFloat
        var y: CGFloat
        if let anchorRect, anchorRect.width > 0 {
            x = anchorRect.midX - effSize.width / 2
            y = anchorRect.maxY + gap
            if y + effSize.height > visible.maxY - margin {
                y = max(visible.minY + margin, anchorRect.minY - effSize.height - gap)
            }
        } else {
            x = visible.midX - effSize.width / 2
            y = visible.midY - effSize.height / 2
        }
        x = min(max(x, visible.minX + margin), visible.maxX - effSize.width - margin)
        y = min(max(y, visible.minY + margin), visible.maxY - effSize.height - margin)
        return NSRect(origin: NSPoint(x: x, y: y), size: effSize)
    }
}

/// Lightweight closure-backed `NSMenuItem` running on `@MainActor`.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, isChecked: Bool = false, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
        self.state = isChecked ? .on : .off
        self.isEnabled = enabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() { handler() }
}

// MARK: - Shared Dark-Glass SwiftUI Surface Helpers

extension View {
    func glassBox(
        radius: CGFloat = 10,
        fill: Color = Color.white.opacity(0.06),
        stroke: Color = Color.white.opacity(0.14),
        lineWidth: CGFloat = 0.9
    ) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(fill)
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(stroke, lineWidth: lineWidth))
        )
    }

    func glassPill(
        fill: Color = Color.white.opacity(0.08),
        stroke: Color = Color.white.opacity(0.14),
        lineWidth: CGFloat = 0.8
    ) -> some View {
        background(
            Capsule().fill(fill).overlay(Capsule().strokeBorder(stroke, lineWidth: lineWidth))
        )
    }

    func glassWindowChrome(stroke: Color = Color.white.opacity(0.18), opacity: Double = 0.95) -> some View {
        background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.09, green: 0.10, blue: 0.14).opacity(opacity))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(stroke, lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct GlassCloseButton: View {
    let helpText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.72))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}
