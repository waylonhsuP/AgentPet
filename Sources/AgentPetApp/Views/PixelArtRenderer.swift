import SwiftUI
import AgentPetCore

extension PetColor {
    var swiftUIColor: Color {
        Color(red: r, green: g, blue: b)
    }
}

/// Helper wrapping SwiftUI `GraphicsContext` on a crisp 16×16 logical pixel grid.
struct PixelCanvas {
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

/// Self-drawn Minecraft-style 8×8 pixel head supporting 50 randomized Minecraft faces
/// and 12 iconic anime characters with animations for `working` / `waiting` / `idle`.
struct PixelBuddyView: View {
    let theme: AgentTheme
    let avatar: PetAvatar
    let state: AgentState
    var hasUnread: Bool = false
    let seed: Int

    var body: some View {
        // 12 fps gives a crisp retro pixel-art rhythm while keeping CPU usage negligible.
        TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate + Double(seed % 7) * 0.37
            let tick = Int(floor(t * 8.0))
            let swayX: CGFloat = state == .waiting ? CGFloat(sin(t * 3.0) * 2.2) : 0
            // Idle agents with unread messages stay awake instead of closing eyes to sleep.
            let faceState: AgentState = (state == .idle && hasUnread) ? .waiting : state

            Canvas { context, size in
                let grid = 16.0
                let cell = floor(min(size.width, size.height) / grid)
                let originX = floor((size.width - cell * grid) / 2.0)
                let originY = floor((size.height - cell * grid) / 2.0)
                let canvas = PixelCanvas(context: context, originX: originX, originY: originY, cell: cell)

                let outline = Color(red: 0.12, green: 0.11, blue: 0.15)

                // Vertical animation offset in logical pixels
                let bodyDY: Int
                switch state {
                case .working:
                    bodyDY = (tick % 4 < 2) ? 0 : -1
                case .waiting:
                    bodyDY = (tick % 12 == 0) ? -1 : 0
                case .idle:
                    if hasUnread {
                        // Subtle eager hop to catch your eye when there's an unread reply
                        bodyDY = (tick % 10 == 0) ? -1 : 0
                    } else {
                        bodyDY = (Int(floor(t * 0.85)) % 2 == 0) ? 1 : 0
                    }
                }

                // 1. Soft ground shadow
                canvas.px(3, 15, 10, 1, color: Color.black.opacity(0.26))

                // 2. Render either an iconic anime character or a randomized 10×5 Minecraft head
                let typingHandColor: Color
                switch avatar {
                case .anime(let character):
                    typingHandColor = AnimePixelRenderer.draw(
                        character: character,
                        on: canvas,
                        theme: theme,
                        state: faceState,
                        bodyDY: bodyDY,
                        tick: tick,
                        outline: outline
                    )

                case .minecraft(let mcAvatar):
                    typingHandColor = drawMinecraftFace(
                        mcAvatar,
                        on: canvas,
                        faceState: faceState,
                        bodyDY: bodyDY,
                        tick: tick,
                        outline: outline
                    )
                }

                // 3. State-specific props & animated effects
                switch state {
                case .working:
                    drawGlowingLaptop(
                        on: canvas,
                        skinHand: typingHandColor,
                        tick: tick,
                        t: t,
                        outline: outline
                    )
                case .waiting:
                    drawQuestionBubble(on: canvas, tick: tick, outline: outline)
                case .idle:
                    if hasUnread {
                        drawUnreadMessageBadge(on: canvas, tick: tick, t: t, outline: outline)
                    } else {
                        drawSleepingZzz(on: canvas, t: t)
                    }
                }
            }
            .offset(x: swayX)
        }
        .frame(width: 64, height: 64)
    }

    private func drawMinecraftFace(
        _ mcAvatar: MinecraftAvatar,
        on canvas: PixelCanvas,
        faceState: AgentState,
        bodyDY: Int,
        tick: Int,
        outline: Color
    ) -> Color {
        let skin = mcAvatar.skinTone.palette
        let skinBase = skin.base.swiftUIColor
        let skinHi = skin.highlight.swiftUIColor
        let skinShade = skin.shade.swiftUIColor
        let skinNose = skin.nose.swiftUIColor
        let skinMouth = skin.mouth.swiftUIColor
        let skinCheek = skin.cheek.swiftUIColor
        let irisColor = skin.iris.swiftUIColor

        // Cute Minecraft shoulders/shirt colored by CLI theme (Claude coral vs agy indigo)
        let shirtY = min(13, 13 + max(0, bodyDY))
        canvas.px(3, shirtY, 10, 2, color: outline)
        canvas.px(4, shirtY, 8, 2, color: theme.bodyPrimary.swiftUIColor)
        canvas.px(4, shirtY, 2, 1, color: theme.bodyHighlight.swiftUIColor)
        canvas.px(10, shirtY + 1, 2, 1, color: theme.bodyShadow.swiftUIColor)
        canvas.px(7, shirtY, 2, 1, color: skinShade)

        // Minecraft 8×8 head block
        let headX = 4
        let headY = 4 + bodyDY
        canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
        canvas.px(headX, headY, 8, 8, color: skinBase)

        // Subtle block-pixel skin shading
        canvas.px(headX + 1, headY + 2, 2, 1, color: skinHi)
        canvas.px(headX, headY + 3, 1, 1, color: skinHi)
        canvas.px(headX, headY + 6, 1, 2, color: skinShade)
        canvas.px(headX + 7, headY + 6, 1, 2, color: skinShade)
        canvas.px(headX + 1, headY + 7, 6, 1, color: skinShade)

        // Soft cheeks, 2px nose, 2px mouth
        canvas.px(headX + 1, headY + 5, 1, 1, color: skinCheek.opacity(0.65))
        canvas.px(headX + 6, headY + 5, 1, 1, color: skinCheek.opacity(0.65))
        canvas.px(headX + 3, headY + 5, 2, 1, color: skinNose)
        canvas.px(headX + 3, headY + 6, 2, 1, color: skinMouth)

        // Classic Minecraft 2×1 eyes
        drawMinecraftEyes(
            on: canvas,
            headX: headX,
            headY: headY,
            iris: irisColor,
            faceState: faceState,
            outline: outline,
            tick: tick
        )

        // Hair layer (10 distinct hairstyles)
        drawHairstyle(
            mcAvatar.hairstyle,
            on: canvas,
            headX: headX,
            headY: headY,
            outline: outline,
            tick: tick
        )

        return skinBase
    }

    // MARK: - Minecraft Eyes

    private func drawMinecraftEyes(
        on canvas: PixelCanvas,
        headX: Int,
        headY: Int,
        iris: Color,
        faceState: AgentState,
        outline: Color,
        tick: Int
    ) {
        switch faceState {
        case .working:
            // Classic Minecraft Steve/Alex 2×1 eyes: outer sclera white + inner colored iris
            canvas.px(headX + 1, headY + 4, 1, 1, color: .white)
            canvas.px(headX + 2, headY + 4, 1, 1, color: iris)
            canvas.px(headX + 5, headY + 4, 1, 1, color: iris)
            canvas.px(headX + 6, headY + 4, 1, 1, color: .white)

        case .waiting:
            let isBlinking = (tick % 26) == 0
            if isBlinking {
                canvas.px(headX + 1, headY + 4, 2, 1, color: outline)
                canvas.px(headX + 5, headY + 4, 2, 1, color: outline)
            } else {
                // Slightly curious sideways glance on alternating beats
                let lookRight = (tick / 10) % 2 == 0
                if lookRight {
                    canvas.px(headX + 1, headY + 4, 1, 1, color: .white)
                    canvas.px(headX + 2, headY + 4, 1, 1, color: iris)
                    canvas.px(headX + 5, headY + 4, 1, 1, color: .white)
                    canvas.px(headX + 6, headY + 4, 1, 1, color: iris)
                } else {
                    canvas.px(headX + 1, headY + 4, 1, 1, color: iris)
                    canvas.px(headX + 2, headY + 4, 1, 1, color: .white)
                    canvas.px(headX + 5, headY + 4, 1, 1, color: iris)
                    canvas.px(headX + 6, headY + 4, 1, 1, color: .white)
                }
            }

        case .idle:
            // Peaceful closed sleeping eyelids
            canvas.px(headX + 1, headY + 4, 2, 1, color: outline)
            canvas.px(headX + 5, headY + 4, 2, 1, color: outline)
        }
    }

    // MARK: - 10 Minecraft Hairstyles

    private func drawHairstyle(
        _ style: MinecraftHairstyle,
        on canvas: PixelCanvas,
        headX: Int,
        headY: Int,
        outline: Color,
        tick: Int
    ) {
        let colors = style.colors
        let main = colors.primary.swiftUIColor
        let hi = colors.highlight.swiftUIColor
        let sh = colors.shadow.swiftUIColor
        let accent = (colors.accent ?? colors.highlight).swiftUIColor

        func h(_ dx: Int, _ dy: Int, _ w: Int = 1, _ hCount: Int = 1, color: Color) {
            let x = headX + dx
            let y = headY + dy
            guard x >= 0, y >= 0, x + w <= 16, y + hCount <= 16 else { return }
            canvas.px(x, y, w, hCount, color: color)
        }

        switch style {
        case .classicSteve:
            // Classic Minecraft Steve flat hairline + sideburns
            h(0, 0, 8, 2, color: main)
            h(0, 2, 1, 1, color: sh)
            h(7, 2, 1, 1, color: sh)
            h(1, 0, 2, 1, color: hi)
            h(5, 0, 2, 1, color: hi)
            h(0, 1, 1, 1, color: sh)
            h(7, 1, 1, 1, color: sh)

        case .sideSwept:
            // Blonde diagonal side-swept bangs
            h(0, 0, 8, 2, color: main)
            h(0, 2, 5, 1, color: main)
            h(0, 3, 2, 1, color: sh)
            h(7, 2, 1, 2, color: sh)
            h(1, 0, 4, 1, color: hi)
            h(2, 1, 2, 1, color: hi)
            // Soft outer side lock
            h(-1, 1, 1, 3, color: sh)

        case .spikyPunk:
            // Jagged punk spikes poking above the head cube
            h(0, 0, 8, 2, color: main)
            h(0, -1, 1, 1, color: main)
            h(2, -1, 2, 1, color: main)
            h(5, -1, 1, 1, color: main)
            h(7, -1, 1, 1, color: main)
            // Vibrant crimson spike tips
            h(2, -1, 1, 1, color: accent)
            h(5, -1, 1, 1, color: accent)
            h(1, 0, 2, 1, color: hi)
            h(0, 2, 1, 1, color: sh)
            h(7, 2, 1, 1, color: sh)

        case .bobCut:
            // Thick rounded bob framing both cheeks
            h(0, 0, 8, 2, color: main)
            h(0, 2, 3, 1, color: main)
            h(4, 2, 4, 1, color: main)
            h(1, 0, 3, 1, color: hi)
            h(5, 0, 2, 1, color: hi)
            // Face-framing side hair (outer + inner edges)
            h(-1, 1, 1, 6, color: main)
            h(8, 1, 1, 6, color: main)
            h(-1, 6, 1, 1, color: sh)
            h(8, 6, 1, 1, color: sh)
            h(0, 3, 1, 2, color: sh)
            h(7, 3, 1, 2, color: sh)

        case .twinTails:
            // Cute pink bangs + bouncing twin pigtails on both sides
            let tailBounce = (state == .working && tick % 4 < 2) ? -1 : 0
            h(0, 0, 8, 2, color: main)
            h(0, 2, 8, 1, color: main)
            h(2, 2, 1, 1, color: hi)
            h(1, 0, 3, 1, color: hi)
            h(5, 0, 2, 1, color: hi)
            // Yellow hair ties
            h(-1, 2, 1, 1, color: accent)
            h(8, 2, 1, 1, color: accent)
            // Twin tails hanging outside head
            h(-2, 3 + tailBounce, 1, 4, color: main)
            h(-1, 3 + tailBounce, 1, 3, color: sh)
            h(9, 3 + tailBounce, 1, 4, color: main)
            h(8, 3 + tailBounce, 1, 3, color: sh)
            h(-2, 3 + tailBounce, 1, 1, color: hi)
            h(9, 3 + tailBounce, 1, 1, color: hi)

        case .fluffyCurly:
            // Big puffy curly crown extending above & around the upper head
            h(1, -2, 6, 1, color: main)
            h(0, -1, 8, 1, color: main)
            h(0, 0, 8, 2, color: main)
            h(-1, 0, 1, 4, color: main)
            h(8, 0, 1, 4, color: main)
            h(0, 2, 2, 1, color: sh)
            h(6, 2, 2, 1, color: sh)
            // Checkered curl highlights
            h(2, -2, 1, 1, color: hi)
            h(5, -2, 1, 1, color: hi)
            h(1, -1, 1, 1, color: hi)
            h(4, -1, 1, 1, color: hi)
            h(6, 0, 1, 1, color: hi)
            h(-1, 1, 1, 1, color: hi)
            h(8, 2, 1, 1, color: sh)

        case .longStraight:
            // Sleek midnight-blue long straight hair flowing down to shoulders
            h(0, 0, 8, 2, color: main)
            h(0, 2, 3, 1, color: main)
            h(5, 2, 3, 1, color: main)
            h(1, 0, 2, 1, color: hi)
            h(5, 0, 2, 1, color: hi)
            // Long straight outer strands
            h(-1, 1, 1, 9, color: main)
            h(8, 1, 1, 9, color: main)
            h(-1, 2, 1, 2, color: hi)
            h(8, 2, 1, 2, color: hi)
            h(0, 3, 1, 5, color: sh)
            h(7, 3, 1, 5, color: sh)

        case .headbandSport:
            // Silver tousled top hair + bold crimson headband
            h(0, 0, 8, 2, color: main)
            h(1, -1, 2, 1, color: hi)
            h(4, -1, 2, 1, color: main)
            h(6, -1, 1, 1, color: hi)
            h(1, 0, 3, 1, color: hi)
            // Vibrant sports headband across hy = 2
            h(0, 2, 8, 1, color: accent)
            h(1, 2, 2, 1, color: Color.white.opacity(0.85))
            // Headband tail pixels on right
            h(8, 2, 1, 1, color: accent)

        case .curtainMiddle:
            // Soft middle-parted curtain bangs
            h(0, 0, 8, 2, color: main)
            h(0, 2, 3, 1, color: main)
            h(5, 2, 3, 1, color: main)
            h(0, 3, 2, 1, color: main)
            h(6, 3, 2, 1, color: main)
            h(0, 4, 1, 1, color: sh)
            h(7, 4, 1, 1, color: sh)
            h(1, 0, 2, 1, color: hi)
            h(5, 0, 2, 1, color: hi)
            h(1, 2, 1, 1, color: hi)
            h(6, 2, 1, 1, color: hi)

        case .mintCrest:
            // Shaved dark sides + elevated mint-streaked mohawk/crest
            h(0, 0, 8, 1, color: sh)
            h(2, -1, 4, 3, color: main)
            h(3, -1, 2, 2, color: accent)
            h(2, 0, 1, 1, color: hi)
            h(5, 0, 1, 1, color: hi)
            h(3, 1, 2, 1, color: accent.opacity(0.85))
            h(0, 1, 1, 1, color: outline)
            h(7, 1, 1, 1, color: outline)
        }
    }

    // MARK: - State Props & Animations

    private func drawGlowingLaptop(
        on canvas: PixelCanvas,
        skinHand: Color,
        tick: Int,
        t: TimeInterval,
        outline: Color
    ) {
        // Soft pulsing glow radiating from the mini laptop screen
        let pulse = 0.30 + 0.16 * sin(t * 6.5)
        let glowCenter = CGPoint(x: canvas.originX + 8.0 * canvas.cell, y: canvas.originY + 13.0 * canvas.cell)
        let glowRect = CGRect(
            x: glowCenter.x - 5.5 * canvas.cell,
            y: glowCenter.y - 3.5 * canvas.cell,
            width: 11.0 * canvas.cell,
            height: 7.0 * canvas.cell
        )
        let glowColor = Color(red: 0.42, green: 0.94, blue: 1.0)
        canvas.context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [glowColor.opacity(pulse), glowColor.opacity(0.0)]),
                center: glowCenter,
                startRadius: 1,
                endRadius: 5.5 * canvas.cell
            )
        )

        // Mini Minecraft-style laptop lid + glowing screen
        let screenBright = (tick % 3 == 0)
            ? Color(red: 0.74, green: 0.98, blue: 1.0)
            : Color(red: 0.44, green: 0.90, blue: 0.98)

        canvas.px(4, 11, 8, 4, color: outline)
        canvas.px(5, 12, 6, 2, color: screenBright)

        // Animated code lines flashing on the mini screen
        let codeOffset = tick % 3
        canvas.px(6, 12, 2 + codeOffset, 1, color: Color.white.opacity(0.95))
        canvas.px(6, 13, 3 - (codeOffset % 2), 1, color: Color(red: 0.14, green: 0.45, blue: 0.65))

        // Metallic laptop base
        canvas.px(3, 14, 10, 1, color: Color(red: 0.74, green: 0.78, blue: 0.85))

        // Tiny pixel hands rapidly typing alternating left / right
        let leftHandY = (tick % 2 == 0) ? 13 : 14
        let rightHandY = (tick % 2 == 1) ? 13 : 14
        canvas.px(3, leftHandY, 1, 1, color: skinHand)
        canvas.px(12, rightHandY, 1, 1, color: skinHand)

        // Rising mini spark pixel
        let sparkPhase = tick % 6
        if sparkPhase < 3 {
            canvas.px(
                8 + (sparkPhase % 2 == 0 ? -1 : 0),
                10 - sparkPhase,
                1,
                1,
                color: Color(red: 1.0, green: 0.94, blue: 0.48)
            )
        }
    }

    private func drawQuestionBubble(on canvas: PixelCanvas, tick: Int, outline: Color) {
        let bob = ((tick / 3) % 2 == 0) ? 0 : 1
        let y0 = bob

        let bubbleFill = Color(red: 1.0, green: 0.94, blue: 0.68)
        let questionColor = Color(red: 0.78, green: 0.34, blue: 0.08)

        // Crisp pixel speech bubble at top-right of head
        canvas.px(11, y0, 4, 1, color: outline)
        canvas.px(10, y0 + 1, 1, 3, color: outline)
        canvas.px(15, y0 + 1, 1, 3, color: outline)
        canvas.px(11, y0 + 4, 4, 1, color: outline)
        canvas.px(11, y0 + 1, 4, 3, color: bubbleFill)
        canvas.px(11, y0 + 5, 1, 1, color: outline)

        // Bold pixel '?' glyph inside bubble
        canvas.px(12, y0 + 1, 2, 1, color: questionColor)
        canvas.px(13, y0 + 2, 1, 1, color: questionColor)
        canvas.px(12, y0 + 3, 1, 1, color: questionColor)
    }

    private func drawSleepingZzz(on canvas: PixelCanvas, t: TimeInterval) {
        let phase1 = t.truncatingRemainder(dividingBy: 2.4) / 2.4
        let phase2 = (t + 1.2).truncatingRemainder(dividingBy: 2.4) / 2.4

        for phase in [phase1, phase2] {
            let opacity = sin(phase * .pi) * 0.95
            guard opacity > 0.08 else { continue }

            let zx = 11 + Int(round(phase * 2.0))
            let zy = 4 - Int(round(phase * 4.0))
            let color = Color(red: 0.86, green: 0.93, blue: 1.0).opacity(opacity)

            if zy >= 0 && zx + 2 < 16 {
                canvas.px(zx, zy, 3, 1, color: color)
                canvas.px(zx + 1, zy + 1, 1, 1, color: color)
                canvas.px(zx, zy + 2, 3, 1, color: color)
            }
        }
    }

    private func drawUnreadMessageBadge(
        on canvas: PixelCanvas,
        tick: Int,
        t: TimeInterval,
        outline: Color
    ) {
        let bob = ((tick / 3) % 2 == 0) ? 0 : 1
        let y0 = bob

        // Soft pulsing coral glow behind the unread notification bubble
        let pulse = 0.28 + 0.18 * sin(t * 5.0)
        let glowCenter = CGPoint(
            x: canvas.originX + 12.5 * canvas.cell,
            y: canvas.originY + (Double(y0) + 2.5) * canvas.cell
        )
        let glowRect = CGRect(
            x: glowCenter.x - 4.0 * canvas.cell,
            y: glowCenter.y - 4.0 * canvas.cell,
            width: 8.0 * canvas.cell,
            height: 8.0 * canvas.cell
        )
        let coral = Color(red: 1.0, green: 0.28, blue: 0.36)
        canvas.context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [coral.opacity(pulse), coral.opacity(0.0)]),
                center: glowCenter,
                startRadius: 1,
                endRadius: 4.0 * canvas.cell
            )
        )

        // Crisp coral-red pixel notification bubble at top-right of head
        canvas.px(11, y0, 4, 1, color: outline)
        canvas.px(10, y0 + 1, 1, 4, color: outline)
        canvas.px(15, y0 + 1, 1, 4, color: outline)
        canvas.px(11, y0 + 5, 4, 1, color: outline)
        canvas.px(11, y0 + 1, 4, 4, color: coral)
        // Tiny speech tail pointing toward character
        canvas.px(10, y0 + 5, 1, 1, color: outline)

        // Bold white pixel '!' exclamation glyph inside bubble
        canvas.px(12, y0 + 1, 2, 2, color: .white)
        canvas.px(12, y0 + 4, 2, 1, color: .white)
    }
}
