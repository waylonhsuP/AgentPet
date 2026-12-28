import SwiftUI
import AgentPetCore

extension PetColor {
    var swiftUIColor: Color { Color(red: r, green: g, blue: b) }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }
}

/// Crisp 16×16 logical pixel grid wrapper over SwiftUI `GraphicsContext`.
struct PixelCanvas {
    let context: GraphicsContext
    let originX: Double
    let originY: Double
    let cell: Double

    func px(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1, color: Color) {
        let rect = CGRect(x: originX + Double(x) * cell, y: originY + Double(y) * cell, width: Double(w) * cell, height: Double(h) * cell)
        context.fill(Path(rect), with: .color(color))
    }

    func clippedPx(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1, color: Color) {
        guard x >= 0, y >= 0, x + w <= 16, y + h <= 16 else { return }
        px(x, y, w, h, color: color)
    }

    func drawRects(_ rects: [(Int, Int, Int, Int, Color)], originX ox: Int, originY oy: Int) {
        for (dx, dy, w, h, c) in rects { clippedPx(ox + dx, oy + dy, w, h, color: c) }
    }

    /// Shared classic 2×1 Minecraft / anime block eyes with working, curious-waiting blink, and sleeping states.
    func drawBlockEyes(headX: Int, headY: Int, iris: Color, state: AgentState, tick: Int, outline: Color) {
        switch state {
        case .working:
            px(headX + 1, headY + 4, color: .white); px(headX + 2, headY + 4, color: iris)
            px(headX + 5, headY + 4, color: iris);   px(headX + 6, headY + 4, color: .white)
        case .waiting:
            if tick % 26 == 0 {
                px(headX + 1, headY + 4, 2, 1, color: outline); px(headX + 5, headY + 4, 2, 1, color: outline)
            } else if (tick / 10) % 2 == 0 {
                px(headX + 1, headY + 4, color: .white); px(headX + 2, headY + 4, color: iris)
                px(headX + 5, headY + 4, color: .white); px(headX + 6, headY + 4, color: iris)
            } else {
                px(headX + 1, headY + 4, color: iris);   px(headX + 2, headY + 4, color: .white)
                px(headX + 5, headY + 4, color: iris);   px(headX + 6, headY + 4, color: .white)
            }
        case .idle:
            px(headX + 1, headY + 4, 2, 1, color: outline); px(headX + 5, headY + 4, 2, 1, color: outline)
        }
    }

    /// Shared shiny 2×2 mascot eyes (Pikachu, Pochita, Chiikawa, Hachiware, Usagi).
    func drawMascotEyes(headX: Int, headY: Int, eyeY: Int = 3, state: AgentState, outline: Color) {
        if state == .idle {
            px(headX + 1, headY + 4, 2, 1, color: outline); px(headX + 5, headY + 4, 2, 1, color: outline)
        } else {
            px(headX + 1, headY + eyeY, 2, 2, color: outline); px(headX + 5, headY + eyeY, 2, 2, color: outline)
            px(headX + 1, headY + eyeY, color: .white);        px(headX + 5, headY + eyeY, color: .white)
        }
    }

    func drawRadialGlow(cx: Double, cy: Double, rx: Double, ry: Double, color: Color, opacity: Double) {
        let center = CGPoint(x: originX + cx * cell, y: originY + cy * cell)
        let rect = CGRect(x: center.x - rx * cell, y: center.y - ry * cell, width: rx * 2 * cell, height: ry * 2 * cell)
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(Gradient(colors: [color.opacity(opacity), color.opacity(0)]), center: center, startRadius: 1, endRadius: max(rx, ry) * cell)
        )
    }
}

/// Self-drawn Minecraft-style 8×8 pixel head supporting 50 randomized Minecraft faces
/// and 15 iconic anime characters with animations for `working` / `waiting` / `idle`.
struct PixelBuddyView: View {
    let theme: AgentTheme
    let avatar: PetAvatar
    let state: AgentState
    var hasUnread: Bool = false
    let seed: Int

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate + Double(seed % 7) * 0.37
            let tick = Int(floor(t * 8.0))
            let swayX: CGFloat = state == .waiting ? CGFloat(sin(t * 3.0) * 2.2) : 0
            let faceState: AgentState = (state == .idle && hasUnread) ? .waiting : state

            Canvas { context, size in
                let cell = floor(min(size.width, size.height) / 16.0)
                let canvas = PixelCanvas(
                    context: context,
                    originX: floor((size.width - cell * 16.0) / 2.0),
                    originY: floor((size.height - cell * 16.0) / 2.0),
                    cell: cell
                )
                let outline = Color(hex: 0x1F1C26)
                let bodyDY: Int = switch state {
                case .working: (tick % 4 < 2) ? 0 : -1
                case .waiting: (tick % 12 == 0) ? -1 : 0
                case .idle: hasUnread ? ((tick % 10 == 0) ? -1 : 0) : ((Int(floor(t * 0.85)) % 2 == 0) ? 1 : 0)
                }

                canvas.px(3, 15, 10, 1, color: Color.black.opacity(0.26))

                let handColor: Color
                switch avatar {
                case .anime(let character):
                    handColor = AnimePixelRenderer.draw(character: character, on: canvas, theme: theme, state: faceState, bodyDY: bodyDY, tick: tick, outline: outline)
                case .minecraft(let mc):
                    handColor = drawMinecraftFace(mc, on: canvas, faceState: faceState, bodyDY: bodyDY, tick: tick, outline: outline)
                }

                switch state {
                case .working: drawGlowingLaptop(on: canvas, skinHand: handColor, tick: tick, t: t, outline: outline)
                case .waiting: drawQuestionBubble(on: canvas, tick: tick, outline: outline)
                case .idle:
                    if hasUnread { drawUnreadMessageBadge(on: canvas, tick: tick, t: t, outline: outline) }
                    else { drawSleepingZzz(on: canvas, t: t) }
                }
            }
            .offset(x: swayX)
        }
        .frame(width: 64, height: 64)
    }

    private func drawMinecraftFace(_ mc: MinecraftAvatar, on canvas: PixelCanvas, faceState: AgentState, bodyDY: Int, tick: Int, outline: Color) -> Color {
        let s = mc.skinTone.palette
        let base = s.base.swiftUIColor, hi = s.highlight.swiftUIColor, sh = s.shade.swiftUIColor
        let shirtY = min(13, 13 + max(0, bodyDY))
        canvas.px(3, shirtY, 10, 2, color: outline)
        canvas.px(4, shirtY, 8, 2, color: theme.bodyPrimary.swiftUIColor)
        canvas.px(4, shirtY, 2, 1, color: theme.bodyHighlight.swiftUIColor)
        canvas.px(10, shirtY + 1, 2, 1, color: theme.bodyShadow.swiftUIColor)
        canvas.px(7, shirtY, 2, 1, color: sh)

        let headX = 4, headY = 4 + bodyDY
        canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
        canvas.drawRects([
            (0, 0, 8, 8, base), (1, 2, 2, 1, hi), (0, 3, 1, 1, hi),
            (0, 6, 1, 2, sh), (7, 6, 1, 2, sh), (1, 7, 6, 1, sh),
            (1, 5, 1, 1, s.cheek.swiftUIColor.opacity(0.65)), (6, 5, 1, 1, s.cheek.swiftUIColor.opacity(0.65)),
            (3, 5, 2, 1, s.nose.swiftUIColor), (3, 6, 2, 1, s.mouth.swiftUIColor)
        ], originX: headX, originY: headY)

        canvas.drawBlockEyes(headX: headX, headY: headY, iris: s.iris.swiftUIColor, state: faceState, tick: tick, outline: outline)
        drawHairstyle(mc.hairstyle, on: canvas, headX: headX, headY: headY, outline: outline, tick: tick)
        return base
    }

    private func drawHairstyle(_ style: MinecraftHairstyle, on canvas: PixelCanvas, headX: Int, headY: Int, outline: Color, tick: Int) {
        let c = style.colors
        let m = c.primary.swiftUIColor, hi = c.highlight.swiftUIColor, sh = c.shadow.swiftUIColor, ac = (c.accent ?? c.highlight).swiftUIColor
        let bounce = (state == .working && tick % 4 < 2) ? -1 : 0

        let rects: [(Int, Int, Int, Int, Color)] = switch style {
        case .classicSteve:
            [(0,0,8,2,m), (0,2,1,1,sh), (7,2,1,1,sh), (1,0,2,1,hi), (5,0,2,1,hi), (0,1,1,1,sh), (7,1,1,1,sh)]
        case .sideSwept:
            [(0,0,8,2,m), (0,2,5,1,m), (0,3,2,1,sh), (7,2,1,2,sh), (1,0,4,1,hi), (2,1,2,1,hi), (-1,1,1,3,sh)]
        case .spikyPunk:
            [(0,0,8,2,m), (0,-1,1,1,m), (2,-1,2,1,m), (5,-1,1,1,m), (7,-1,1,1,m), (2,-1,1,1,ac), (5,-1,1,1,ac), (1,0,2,1,hi), (0,2,1,1,sh), (7,2,1,1,sh)]
        case .bobCut:
            [(0,0,8,2,m), (0,2,3,1,m), (4,2,4,1,m), (1,0,3,1,hi), (5,0,2,1,hi), (-1,1,1,6,m), (8,1,1,6,m), (-1,6,1,1,sh), (8,6,1,1,sh), (0,3,1,2,sh), (7,3,1,2,sh)]
        case .twinTails:
            [(0,0,8,3,m), (2,2,1,1,hi), (1,0,3,1,hi), (5,0,2,1,hi), (-1,2,1,1,ac), (8,2,1,1,ac),
             (-2,3+bounce,1,4,m), (-1,3+bounce,1,3,sh), (9,3+bounce,1,4,m), (8,3+bounce,1,3,sh), (-2,3+bounce,1,1,hi), (9,3+bounce,1,1,hi)]
        case .fluffyCurly:
            [(1,-2,6,1,m), (0,-1,8,3,m), (-1,0,1,4,m), (8,0,1,4,m), (0,2,2,1,sh), (6,2,2,1,sh),
             (2,-2,1,1,hi), (5,-2,1,1,hi), (1,-1,1,1,hi), (4,-1,1,1,hi), (6,0,1,1,hi), (-1,1,1,1,hi), (8,2,1,1,sh)]
        case .longStraight:
            [(0,0,8,2,m), (0,2,3,1,m), (5,2,3,1,m), (1,0,2,1,hi), (5,0,2,1,hi), (-1,1,1,9,m), (8,1,1,9,m), (-1,2,1,2,hi), (8,2,1,2,hi), (0,3,1,5,sh), (7,3,1,5,sh)]
        case .headbandSport:
            [(0,0,8,2,m), (1,-1,2,1,hi), (4,-1,2,1,m), (6,-1,1,1,hi), (1,0,3,1,hi), (0,2,9,1,ac), (1,2,2,1,Color.white.opacity(0.85))]
        case .curtainMiddle:
            [(0,0,8,2,m), (0,2,3,1,m), (5,2,3,1,m), (0,3,2,1,m), (6,3,2,1,m), (0,4,1,1,sh), (7,4,1,1,sh), (1,0,2,1,hi), (5,0,2,1,hi), (1,2,1,1,hi), (6,2,1,1,hi)]
        case .mintCrest:
            [(0,0,8,1,sh), (2,-1,4,3,m), (3,-1,2,2,ac), (2,0,1,1,hi), (5,0,1,1,hi), (3,1,2,1,ac.opacity(0.85)), (0,1,1,1,outline), (7,1,1,1,outline)]
        }
        canvas.drawRects(rects, originX: headX, originY: headY)
    }

    private func drawGlowingLaptop(on canvas: PixelCanvas, skinHand: Color, tick: Int, t: TimeInterval, outline: Color) {
        canvas.drawRadialGlow(cx: 8, cy: 13, rx: 5.5, ry: 3.5, color: Color(hex: 0x6BF0FF), opacity: 0.30 + 0.16 * sin(t * 6.5))
        let screen = (tick % 3 == 0) ? Color(hex: 0xBDFBFF) : Color(hex: 0x70E6FA)
        let codeOffset = tick % 3
        canvas.px(4, 11, 8, 4, color: outline)
        canvas.px(5, 12, 6, 2, color: screen)
        canvas.px(6, 12, 2 + codeOffset, 1, color: Color.white.opacity(0.95))
        canvas.px(6, 13, 3 - (codeOffset % 2), 1, color: Color(hex: 0x2473A6))
        canvas.px(3, 14, 10, 1, color: Color(hex: 0xBDC7D9))
        canvas.px(3, (tick % 2 == 0) ? 13 : 14, color: skinHand)
        canvas.px(12, (tick % 2 == 1) ? 13 : 14, color: skinHand)
        if tick % 6 < 3 { canvas.px(8 + (tick % 2 == 0 ? -1 : 0), 10 - (tick % 6), color: Color(hex: 0xFFF07A)) }
    }

    private func drawQuestionBubble(on canvas: PixelCanvas, tick: Int, outline: Color) {
        let y0 = ((tick / 3) % 2 == 0) ? 0 : 1
        let q = Color(hex: 0xC75714)
        canvas.px(11, y0, 4, 1, color: outline); canvas.px(10, y0 + 1, 1, 3, color: outline)
        canvas.px(15, y0 + 1, 1, 3, color: outline); canvas.px(11, y0 + 4, 4, 1, color: outline)
        canvas.px(11, y0 + 1, 4, 3, color: Color(hex: 0xFFF0AD)); canvas.px(11, y0 + 5, color: outline)
        canvas.px(12, y0 + 1, 2, 1, color: q); canvas.px(13, y0 + 2, color: q); canvas.px(12, y0 + 3, color: q)
    }

    private func drawSleepingZzz(on canvas: PixelCanvas, t: TimeInterval) {
        for phase in [t.truncatingRemainder(dividingBy: 2.4) / 2.4, (t + 1.2).truncatingRemainder(dividingBy: 2.4) / 2.4] {
            let opacity = sin(phase * .pi) * 0.95
            guard opacity > 0.08 else { continue }
            let zx = 11 + Int(round(phase * 2.0)), zy = 4 - Int(round(phase * 4.0))
            if zy >= 0 && zx + 2 < 16 {
                let c = Color(hex: 0xDBEDFF, opacity: opacity)
                canvas.px(zx, zy, 3, 1, color: c); canvas.px(zx + 1, zy + 1, color: c); canvas.px(zx, zy + 2, 3, 1, color: c)
            }
        }
    }

    private func drawUnreadMessageBadge(on canvas: PixelCanvas, tick: Int, t: TimeInterval, outline: Color) {
        let y0 = ((tick / 3) % 2 == 0) ? 0 : 1
        let coral = Color(hex: 0xFF475C)
        canvas.drawRadialGlow(cx: 12.5, cy: Double(y0) + 2.5, rx: 4, ry: 4, color: coral, opacity: 0.28 + 0.18 * sin(t * 5.0))
        canvas.px(11, y0, 4, 1, color: outline); canvas.px(10, y0 + 1, 1, 4, color: outline)
        canvas.px(15, y0 + 1, 1, 4, color: outline); canvas.px(11, y0 + 5, 4, 1, color: outline)
        canvas.px(11, y0 + 1, 4, 4, color: coral); canvas.px(10, y0 + 5, color: outline)
        canvas.px(12, y0 + 1, 2, 2, color: .white); canvas.px(12, y0 + 4, 2, 1, color: .white)
    }
}
