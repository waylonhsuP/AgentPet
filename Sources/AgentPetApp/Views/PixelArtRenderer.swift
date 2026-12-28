import SwiftUI
import AgentPetCore

extension RGBColor {
    var swiftUIColor: Color {
        Color(red: r, green: g, blue: b)
    }
}

/// Helper wrapping SwiftUI `GraphicsContext` on a crisp 20x20 logical pixel grid.
private struct PixelCanvas {
    let context: GraphicsContext
    let originX: Double
    let originY: Double
    let cell: Double

    func px(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1, color: Color) {
        let rect = CGRect(
            x: originX + Double(x) * cell,
            y: originY + Double(y) * cell,
            width: Double(w) * cell,
            height: Double(h) * cell
        )
        context.fill(Path(rect), with: .color(color))
    }
}

/// Self-drawn chubby pixel-art character with distinct CLI themes and animations
/// for `working`, `waiting`, and `idle` states.
struct PixelBuddyView: View {
    let theme: AgentTheme
    let state: AgentState
    let seed: Int

    var body: some View {
        // 12 fps gives a crisp retro pixel-art rhythm while keeping CPU usage negligible.
        TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate + Double(seed % 7) * 0.37
            let tick = Int(floor(t * 8.0))
            let swayX: CGFloat = state == .waiting ? CGFloat(sin(t * 3.2) * 2.2) : 0

            Canvas { context, size in
                let grid = 20.0
                let cell = floor(min(size.width, size.height) / grid)
                let originX = floor((size.width - cell * grid) / 2.0)
                let originY = floor((size.height - cell * grid) / 2.0)
                let canvas = PixelCanvas(context: context, originX: originX, originY: originY, cell: cell)

                // 1. Soft ground shadow
                canvas.px(5, 18, 10, 1, color: Color.black.opacity(0.28))
                canvas.px(6, 19, 8, 1, color: Color.black.opacity(0.16))

                // Vertical animation offset in logical pixels
                let bodyDY: Int
                switch state {
                case .working:
                    bodyDY = (tick % 4 < 2) ? 0 : -1
                case .waiting:
                    bodyDY = (tick % 12 == 0) ? -1 : 0
                case .idle:
                    bodyDY = (Int(floor(t * 0.85)) % 2 == 0) ? 1 : 0
                }

                // 2. Top accessory (Claude sprout vs agy anti-gravity halo vs generic antenna)
                drawAccessory(on: canvas, dy: bodyDY, tick: tick)

                // 3. Chubby rounded body silhouette
                let outline = theme.outlineColor.swiftUIColor
                let primary = theme.bodyPrimary.swiftUIColor
                let highlight = theme.bodyHighlight.swiftUIColor
                let shadow = theme.bodyShadow.swiftUIColor
                let belly = theme.bellyColor.swiftUIColor
                let cheek = theme.cheekColor.swiftUIColor

                // Outline
                canvas.px(7, 6 + bodyDY, 6, 1, color: outline)
                canvas.px(5, 7 + bodyDY, 2, 1, color: outline)
                canvas.px(13, 7 + bodyDY, 2, 1, color: outline)
                canvas.px(4, 8 + bodyDY, 1, 7, color: outline)
                canvas.px(15, 8 + bodyDY, 1, 7, color: outline)
                canvas.px(5, 15 + bodyDY, 1, 2, color: outline)
                canvas.px(14, 15 + bodyDY, 1, 2, color: outline)
                canvas.px(6, 17 + bodyDY, 8, 1, color: outline)

                // Main fill
                canvas.px(7, 7 + bodyDY, 6, 1, color: primary)
                canvas.px(5, 8 + bodyDY, 10, 7, color: primary)
                canvas.px(6, 15 + bodyDY, 8, 2, color: primary)

                // Top-left glossy highlight
                canvas.px(7, 7 + bodyDY, 4, 1, color: highlight)
                canvas.px(6, 8 + bodyDY, 3, 1, color: highlight)
                canvas.px(6, 9 + bodyDY, 1, 1, color: highlight)

                // Bottom rim shadow
                canvas.px(6, 16 + bodyDY, 8, 1, color: shadow)
                canvas.px(14, 13 + bodyDY, 1, 2, color: shadow)

                // Cute rounded belly patch
                canvas.px(7, 13 + bodyDY, 6, 3, color: belly)
                canvas.px(8, 12 + bodyDY, 4, 1, color: belly)

                // Rosy / glowing cheeks
                canvas.px(6, 11 + bodyDY, 1, 1, color: cheek)
                canvas.px(13, 11 + bodyDY, 1, 1, color: cheek)

                // Little stubby feet
                let leftFootLift = (state == .working && tick % 2 == 0) ? -1 : 0
                let rightFootLift = (state == .working && tick % 2 == 1) ? -1 : 0
                canvas.px(6, 17 + bodyDY + leftFootLift, 2, 1, color: outline)
                canvas.px(12, 17 + bodyDY + rightFootLift, 2, 1, color: outline)

                // 4. Eyes (expression changes by state)
                drawEyes(on: canvas, dy: bodyDY, tick: tick, outline: outline)

                // 5. State-specific props & animated effects
                switch state {
                case .working:
                    drawGlowingLaptop(on: canvas, tick: tick, t: t, outline: outline)
                case .waiting:
                    drawQuestionBubble(on: canvas, tick: tick, outline: outline)
                case .idle:
                    drawSleepingZzz(on: canvas, t: t)
                }
            }
            .offset(x: swayX)
        }
        .frame(width: 56, height: 56)
    }

    // MARK: - Sub-parts

    private func drawAccessory(on canvas: PixelCanvas, dy: Int, tick: Int) {
        let accent = theme.accentColor.swiftUIColor
        let outline = theme.outlineColor.swiftUIColor

        switch theme.accessory {
        case .sprout:
            // Cute warm Claude sparkle / sprout on top of the head
            let shimmer = (state == .working && tick % 4 < 2) ? Color.white : accent
            canvas.px(9, 4 + dy, 2, 2, color: outline)
            canvas.px(9, 3 + dy, 2, 1, color: shimmer)
            canvas.px(8, 4 + dy, 1, 1, color: accent)
            canvas.px(11, 4 + dy, 1, 1, color: accent)

        case .halo:
            // Floating antigravity halo above agy's head
            let hoverOffset = (tick / 3) % 2 == 0 ? 0 : -1
            let y = 3 + dy + hoverOffset
            canvas.px(7, y, 6, 1, color: accent)
            canvas.px(8, y, 4, 1, color: Color.white.opacity(0.85))
            if state == .working {
                // Orbiting sparkle pixel while working
                let orbitX = 6 + (tick % 8)
                canvas.px(orbitX, max(1, y - 1), 1, 1, color: accent)
            }

        case .antenna:
            canvas.px(9, 4 + dy, 2, 2, color: outline)
            canvas.px(9, 3 + dy, 2, 1, color: accent)
        }
    }

    private func drawEyes(on canvas: PixelCanvas, dy: Int, tick: Int, outline: Color) {
        switch state {
        case .working:
            // Focused bright pixel eyes looking slightly down toward the laptop
            canvas.px(7, 10 + dy, 2, 2, color: outline)
            canvas.px(11, 10 + dy, 2, 2, color: outline)
            canvas.px(7, 10 + dy, 1, 1, color: .white)
            canvas.px(11, 10 + dy, 1, 1, color: .white)

        case .waiting:
            // Curious blinking eyes
            let isBlinking = (tick % 26) == 0
            if isBlinking {
                canvas.px(7, 11 + dy, 2, 1, color: outline)
                canvas.px(11, 11 + dy, 2, 1, color: outline)
            } else {
                canvas.px(7, 9 + dy, 2, 2, color: outline)
                canvas.px(11, 9 + dy, 2, 2, color: outline)
                canvas.px(8, 9 + dy, 1, 1, color: .white)
                canvas.px(12, 9 + dy, 1, 1, color: .white)
            }

        case .idle:
            // Peaceful closed sleeping eyes (`- -`)
            canvas.px(6, 10 + dy, 3, 1, color: outline)
            canvas.px(11, 10 + dy, 3, 1, color: outline)
        }
    }

    private func drawGlowingLaptop(on canvas: PixelCanvas, tick: Int, t: TimeInterval, outline: Color) {
        // Soft pulsing glow radiating from the mini laptop screen
        let pulse = 0.28 + 0.16 * sin(t * 6.5)
        let glowCenter = CGPoint(x: canvas.originX + 10.0 * canvas.cell, y: canvas.originY + 15.0 * canvas.cell)
        let glowRect = CGRect(
            x: glowCenter.x - 6.5 * canvas.cell,
            y: glowCenter.y - 4.5 * canvas.cell,
            width: 13.0 * canvas.cell,
            height: 9.0 * canvas.cell
        )
        let glowColor = Color(red: 0.42, green: 0.92, blue: 1.0)
        canvas.context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [glowColor.opacity(pulse), glowColor.opacity(0.0)]),
                center: glowCenter,
                startRadius: 1,
                endRadius: 6.5 * canvas.cell
            )
        )

        // Mini laptop casing + glowing screen
        let screenBright = (tick % 3 == 0)
            ? Color(red: 0.72, green: 0.98, blue: 1.0)
            : Color(red: 0.44, green: 0.89, blue: 0.98)

        canvas.px(5, 13, 10, 5, color: outline)
        canvas.px(6, 14, 8, 3, color: screenBright)

        // Animated code lines flashing on the mini screen
        let codeOffset = tick % 3
        canvas.px(7, 14, 2 + codeOffset, 1, color: Color.white.opacity(0.95))
        canvas.px(7, 16, 4 - (codeOffset % 2), 1, color: Color(red: 0.14, green: 0.45, blue: 0.65))

        // Keyboard base lip
        canvas.px(4, 17, 12, 1, color: Color(red: 0.72, green: 0.75, blue: 0.82))

        // Tiny paws rapidly typing alternating left / right
        let leftPawY = (tick % 2 == 0) ? 15 : 16
        let rightPawY = (tick % 2 == 1) ? 15 : 16
        canvas.px(4, leftPawY, 2, 1, color: theme.bodyHighlight.swiftUIColor)
        canvas.px(14, rightPawY, 2, 1, color: theme.bodyHighlight.swiftUIColor)

        // Rising mini spark pixel
        let sparkPhase = tick % 6
        if sparkPhase < 4 {
            canvas.px(
                10 + (sparkPhase % 2 == 0 ? -1 : 1),
                12 - sparkPhase,
                1,
                1,
                color: Color(red: 1.0, green: 0.93, blue: 0.48)
            )
        }
    }

    private func drawQuestionBubble(on canvas: PixelCanvas, tick: Int, outline: Color) {
        let bob = ((tick / 3) % 2 == 0) ? 0 : -1
        let y0 = max(0, 1 + bob)

        let bubbleFill = Color(red: 1.0, green: 0.94, blue: 0.68)
        let questionColor = Color(red: 0.78, green: 0.34, blue: 0.08)

        // Crisp pixel speech bubble at top-right of head
        canvas.px(13, y0, 5, 1, color: outline)
        canvas.px(12, y0 + 1, 1, 4, color: outline)
        canvas.px(18, y0 + 1, 1, 4, color: outline)
        canvas.px(13, y0 + 5, 5, 1, color: outline)
        canvas.px(13, y0 + 1, 5, 4, color: bubbleFill)
        // Little speech bubble tail
        canvas.px(13, y0 + 6, 1, 1, color: outline)

        // Pixel '?' glyph inside bubble
        canvas.px(14, y0 + 1, 3, 1, color: questionColor)
        canvas.px(16, y0 + 2, 1, 1, color: questionColor)
        canvas.px(15, y0 + 2, 1, 1, color: questionColor)
        canvas.px(15, y0 + 4, 1, 1, color: questionColor)
    }

    private func drawSleepingZzz(on canvas: PixelCanvas, t: TimeInterval) {
        // Two staggered floating 'z' glyphs drifting gently up-right
        let phase1 = t.truncatingRemainder(dividingBy: 2.4) / 2.4
        let phase2 = (t + 1.2).truncatingRemainder(dividingBy: 2.4) / 2.4

        for phase in [phase1, phase2] {
            let opacity = sin(phase * .pi) * 0.95
            guard opacity > 0.08 else { continue }

            let zx = 13 + Int(round(phase * 3.0))
            let zy = 6 - Int(round(phase * 5.0))
            let color = Color(red: 0.86, green: 0.93, blue: 1.0).opacity(opacity)

            // Mini 3x3 pixel 'z'
            if zy >= 0 && zx + 2 < 20 {
                canvas.px(zx, zy, 3, 1, color: color)
                canvas.px(zx + 1, zy + 1, 1, 1, color: color)
                canvas.px(zx, zy + 2, 3, 1, color: color)
            }
        }
    }
}
