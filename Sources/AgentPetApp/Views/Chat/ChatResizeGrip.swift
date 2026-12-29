import SwiftUI
import AppKit

struct ChatResizeGrip: View {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 13, y: 5)); p.addLine(to: CGPoint(x: 5, y: 13))
                p.move(to: CGPoint(x: 13, y: 9)); p.addLine(to: CGPoint(x: 9, y: 13))
                p.move(to: CGPoint(x: 13, y: 12.5)); p.addLine(to: CGPoint(x: 12.5, y: 13))
            }
            .stroke(Color.white.opacity(isHovered ? 0.65 : 0.28), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            WindowResizeHandleOverlay(onResizeFinished: onResizeFinished, onResetSize: onResetSize)
        }
        .frame(width: 16, height: 16)
        .onHover { isHovered = $0 }
        .help("拖曳邊緣或右下角調整大小（雙擊恢復預設大小）")
    }
}

private struct WindowResizeHandleOverlay: NSViewRepresentable {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void

    func makeNSView(context: Context) -> ResizeDragNSView {
        let v = ResizeDragNSView()
        v.onResizeFinished = onResizeFinished; v.onResetSize = onResetSize
        return v
    }

    func updateNSView(_ nsView: ResizeDragNSView, context: Context) {
        nsView.onResizeFinished = onResizeFinished; nsView.onResetSize = onResetSize
    }

    final class ResizeDragNSView: NSView {
        var onResizeFinished: ((NSSize) -> Void)?
        var onResetSize: (() -> Void)?
        private var startMouse: NSPoint = .zero
        private var startFrame: NSRect = .zero
        private var isDragging = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { isDragging = false; onResetSize?(); return }
            guard let window else { return }
            isDragging = true; startMouse = NSEvent.mouseLocation; startFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let window else { return }
            let cur = NSEvent.mouseLocation
            let w = min(max(startFrame.width + (cur.x - startMouse.x), window.minSize.width), window.maxSize.width)
            let h = min(max(startFrame.height + (startMouse.y - cur.y), window.minSize.height), window.maxSize.height)
            window.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - h, width: w, height: h), display: true)
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            if let window { onResizeFinished?(window.frame.size) }
        }
    }
}
