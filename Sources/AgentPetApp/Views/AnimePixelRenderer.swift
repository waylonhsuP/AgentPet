import SwiftUI
import AgentPetCore

/// Renders 12 iconic anime characters in crisp Minecraft 8×8 head + 3D accessory style
/// on the shared 16×16 `PixelCanvas`.
enum AnimePixelRenderer {
    /// Returns the hand color used for the typing hands when `.working`.
    static func draw(
        character: AnimeCharacter,
        on canvas: PixelCanvas,
        theme: AgentTheme,
        state: AgentState,
        bodyDY: Int,
        tick: Int,
        outline: Color
    ) -> Color {
        let headX = 4
        let headY = 4 + bodyDY
        let shirtY = min(13, 13 + max(0, bodyDY))

        func h(_ dx: Int, _ dy: Int, _ w: Int = 1, _ hCount: Int = 1, color: Color) {
            let x = headX + dx
            let y = headY + dy
            guard x >= 0, y >= 0, x + w <= 16, y + hCount <= 16 else { return }
            canvas.px(x, y, w, hCount, color: color)
        }

        // Standard anime fair skin helper
        let fairSkin = Color(red: 0.99, green: 0.88, blue: 0.79)
        let fairHi = Color(red: 1.0, green: 0.94, blue: 0.88)
        let fairShade = Color(red: 0.90, green: 0.74, blue: 0.63)
        let warmSkin = Color(red: 0.93, green: 0.74, blue: 0.58)
        let warmShade = Color(red: 0.80, green: 0.59, blue: 0.44)
        let blush = Color(red: 0.97, green: 0.65, blue: 0.68).opacity(0.68)

        func drawHumanBase(skin: Color, hi: Color, shade: Color, iris: Color, drawEyes: Bool = true) {
            // Head cube outline + base skin
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: skin)
            h(1, 2, 2, 1, color: hi)
            h(0, 6, 1, 2, color: shade)
            h(7, 6, 1, 2, color: shade)
            h(1, 7, 6, 1, color: shade)
            h(1, 5, 1, 1, color: blush)
            h(6, 5, 1, 1, color: blush)
            h(3, 5, 2, 1, color: shade)
            h(3, 6, 2, 1, color: Color(red: 0.76, green: 0.48, blue: 0.42))

            if drawEyes {
                drawAnimeEyes(on: canvas, headX: headX, headY: headY, iris: iris, state: state, tick: tick, outline: outline)
            }
        }

        func drawCollar(primary: Color, secondary: Color, neck: Color) {
            canvas.px(3, shirtY, 10, 2, color: outline)
            canvas.px(4, shirtY, 8, 2, color: primary)
            canvas.px(4, shirtY, 2, 1, color: secondary)
            canvas.px(10, shirtY + 1, 2, 1, color: secondary)
            canvas.px(7, shirtY, 2, 1, color: neck)
            // Tiny CLI color pin on bottom-left corner of collar so Claude vs agy stays recognizable
            canvas.px(4, shirtY + 1, 1, 1, color: theme.accentColor.swiftUIColor)
        }

        switch character {
        case .gojo:
            // Gojo Satoru: snowy spiky white hair + black blindfold (glows Six Eyes cyan when working!)
            drawCollar(primary: Color(red: 0.13, green: 0.15, blue: 0.22), secondary: Color(red: 0.22, green: 0.26, blue: 0.36), neck: fairShade)
            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.30, green: 0.90, blue: 1.0), drawEyes: false)

            // Iconic black blindfold across hy = 3..4
            let blindfold = Color(red: 0.10, green: 0.11, blue: 0.16)
            h(-1, 3, 10, 2, color: blindfold)
            h(1, 3, 6, 1, color: Color(red: 0.17, green: 0.19, blue: 0.26))
            // Six Eyes ice-blue glint peeking while actively working!
            if state == .working {
                let glow = (tick % 4 < 2) ? Color(red: 0.45, green: 0.96, blue: 1.0) : Color(red: 0.22, green: 0.78, blue: 1.0)
                h(2, 4, 1, 1, color: glow)
                h(5, 4, 1, 1, color: glow)
            }

            // Spiky snow-white hair towering upward
            let whiteHair = Color(red: 0.95, green: 0.97, blue: 1.0)
            let silverShade = Color(red: 0.78, green: 0.84, blue: 0.94)
            h(0, 0, 8, 3, color: whiteHair)
            h(0, -1, 8, 1, color: whiteHair)
            h(1, -2, 2, 1, color: whiteHair)
            h(4, -2, 2, 1, color: whiteHair)
            h(7, -2, 1, 1, color: silverShade)
            h(0, 1, 1, 2, color: silverShade)
            h(7, 1, 1, 2, color: silverShade)
            h(3, 0, 2, 1, color: silverShade)
            return fairSkin

        case .luffy:
            // Monkey D. Luffy: golden straw hat + crimson band + black messy hair + scar under eye
            drawCollar(primary: Color(red: 0.84, green: 0.20, blue: 0.20), secondary: Color(red: 0.98, green: 0.82, blue: 0.28), neck: warmShade)
            drawHumanBase(skin: warmSkin, hi: fairSkin, shade: warmShade, iris: Color(red: 0.12, green: 0.12, blue: 0.16))

            // Iconic scar under left eye + wide grin
            h(1, 5, 1, 1, color: Color(red: 0.56, green: 0.24, blue: 0.20))
            h(2, 6, 4, 1, color: Color(red: 1.0, green: 0.98, blue: 0.96))

            // Messy black hair under straw hat
            let blackHair = Color(red: 0.13, green: 0.14, blue: 0.18)
            h(0, 1, 8, 1, color: blackHair)
            h(0, 2, 2, 1, color: blackHair)
            h(4, 2, 1, 1, color: blackHair)
            h(6, 2, 2, 1, color: blackHair)
            h(-1, 2, 1, 2, color: blackHair)
            h(8, 2, 1, 2, color: blackHair)

            // Wide straw hat + bright red ribbon
            let straw = Color(red: 0.96, green: 0.79, blue: 0.30)
            let strawHi = Color(red: 1.0, green: 0.90, blue: 0.52)
            let strawShade = Color(red: 0.82, green: 0.62, blue: 0.18)
            let redRibbon = Color(red: 0.86, green: 0.17, blue: 0.18)
            h(1, -2, 6, 1, color: strawHi)
            h(0, -1, 8, 1, color: straw)
            h(0, 0, 8, 1, color: redRibbon)
            h(-2, 1, 12, 1, color: straw)
            h(-2, 1, 2, 1, color: strawShade)
            h(8, 1, 2, 1, color: strawShade)
            return warmSkin

        case .tanjiro:
            // Tanjiro Kamado: green-and-black checkered haori + burgundy spiky hair + crimson forehead scar
            canvas.px(3, shirtY, 10, 2, color: outline)
            for cx in 0..<8 {
                let topGreen = (cx % 2 == 0)
                let green = Color(red: 0.15, green: 0.72, blue: 0.46)
                let dark = Color(red: 0.11, green: 0.12, blue: 0.16)
                canvas.px(4 + cx, shirtY, 1, 1, color: topGreen ? green : dark)
                canvas.px(4 + cx, shirtY + 1, 1, 1, color: topGreen ? dark : green)
            }
            canvas.px(7, shirtY, 2, 1, color: fairShade)

            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.58, green: 0.14, blue: 0.22))

            // Iconic burgundy forehead scar on upper-left
            h(1, 2, 2, 1, color: Color(red: 0.74, green: 0.15, blue: 0.22))
            h(1, 3, 1, 1, color: Color(red: 0.62, green: 0.12, blue: 0.19))

            // Dark crimson-brown spiky hair
            let hairDark = Color(red: 0.22, green: 0.10, blue: 0.13)
            let hairRed = Color(red: 0.54, green: 0.16, blue: 0.22)
            h(0, 0, 8, 2, color: hairDark)
            h(0, -1, 2, 1, color: hairRed)
            h(3, -1, 2, 1, color: hairDark)
            h(6, -1, 2, 1, color: hairRed)
            h(3, 1, 2, 1, color: hairRed)
            h(6, 2, 2, 1, color: hairDark)
            h(-1, 1, 1, 2, color: hairRed)
            h(8, 1, 1, 2, color: hairDark)
            return fairSkin

        case .nezuko:
            // Nezuko Kamado: black hair with orange flame tips + pink ribbon + pink eyes + green bamboo muzzle
            drawCollar(primary: Color(red: 0.94, green: 0.62, blue: 0.72), secondary: Color(red: 0.50, green: 0.18, blue: 0.24), neck: fairShade)
            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.98, green: 0.45, blue: 0.68))

            // Iconic green bamboo muzzle across mouth
            let bamboo = Color(red: 0.26, green: 0.78, blue: 0.44)
            let bambooShade = Color(red: 0.16, green: 0.56, blue: 0.30)
            h(2, 6, 4, 1, color: bamboo)
            h(3, 6, 1, 1, color: Color(red: 0.50, green: 0.92, blue: 0.62))
            h(1, 6, 1, 1, color: Color(red: 0.78, green: 0.20, blue: 0.24))
            h(6, 6, 1, 1, color: Color(red: 0.78, green: 0.20, blue: 0.24))
            h(2, 7, 4, 1, color: bambooShade)

            // Long black hair with orange tips + pink ribbon
            let black = Color(red: 0.13, green: 0.13, blue: 0.17)
            let orangeTip = Color(red: 0.95, green: 0.49, blue: 0.20)
            h(0, 0, 8, 2, color: black)
            h(0, 2, 2, 1, color: black)
            h(6, 2, 2, 1, color: black)
            h(1, 0, 2, 1, color: Color(red: 0.98, green: 0.55, blue: 0.74)) // pink ribbon
            h(-1, 1, 1, 6, color: black)
            h(8, 1, 1, 6, color: black)
            h(-1, 7, 1, 3, color: orangeTip)
            h(8, 7, 1, 3, color: orangeTip)
            return fairSkin

        case .naruto:
            // Naruto Uzumaki: golden spiky hair + Konoha silver headband + whiskers + orange collar
            drawCollar(primary: Color(red: 0.96, green: 0.46, blue: 0.12), secondary: Color(red: 0.15, green: 0.16, blue: 0.22), neck: warmShade)
            drawHumanBase(skin: warmSkin, hi: fairSkin, shade: warmShade, iris: Color(red: 0.22, green: 0.62, blue: 0.96))

            // Whisker marks on cheeks
            let whisker = Color(red: 0.62, green: 0.40, blue: 0.26)
            h(0, 5, 1, 1, color: whisker)
            h(7, 5, 1, 1, color: whisker)
            h(0, 6, 1, 1, color: whisker)
            h(7, 6, 1, 1, color: whisker)

            // Konoha navy headband + metallic silver forehead plate
            let navy = Color(red: 0.15, green: 0.25, blue: 0.46)
            let metal = Color(red: 0.80, green: 0.85, blue: 0.91)
            h(0, 1, 8, 2, color: navy)
            h(2, 1, 4, 2, color: metal)
            h(3, 1, 2, 1, color: Color(red: 0.94, green: 0.97, blue: 1.0))

            // Spiky golden hair bursting above headband
            let gold = Color(red: 1.0, green: 0.83, blue: 0.22)
            let goldHi = Color(red: 1.0, green: 0.94, blue: 0.55)
            h(0, 0, 8, 1, color: gold)
            h(0, -1, 2, 1, color: gold)
            h(2, -2, 2, 2, color: goldHi)
            h(5, -2, 2, 2, color: gold)
            h(7, -1, 1, 1, color: goldHi)
            return warmSkin

        case .miku:
            // Hatsune Miku: turquoise twin-tails + magenta hair ties + cyan eyes
            drawCollar(primary: Color(red: 0.78, green: 0.81, blue: 0.86), secondary: Color(red: 0.22, green: 0.82, blue: 0.76), neck: fairShade)
            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.18, green: 0.82, blue: 0.78))

            let teal = Color(red: 0.22, green: 0.82, blue: 0.76)
            let tealHi = Color(red: 0.52, green: 0.96, blue: 0.90)
            let tealShade = Color(red: 0.13, green: 0.62, blue: 0.60)
            let magenta = Color(red: 1.0, green: 0.30, blue: 0.56)
            let tailBounce = (state == .working && tick % 4 < 2) ? -1 : 0

            h(0, 0, 8, 2, color: teal)
            h(0, 2, 8, 1, color: teal)
            h(3, 2, 1, 1, color: fairSkin)
            h(1, 0, 3, 1, color: tealHi)
            h(5, 0, 2, 1, color: tealHi)
            // Square black & magenta hair ties
            h(-1, 1, 1, 2, color: outline)
            h(-1, 1, 1, 1, color: magenta)
            h(8, 1, 1, 2, color: outline)
            h(8, 1, 1, 1, color: magenta)
            // Long turquoise twin-tails
            h(-2, 2 + tailBounce, 1, 8, color: teal)
            h(-2, 2 + tailBounce, 1, 2, color: tealHi)
            h(-1, 3 + tailBounce, 1, 6, color: tealShade)
            h(9, 2 + tailBounce, 1, 8, color: teal)
            h(9, 2 + tailBounce, 1, 2, color: tealHi)
            h(8, 3 + tailBounce, 1, 6, color: tealShade)
            return fairSkin

        case .frieren:
            // Frieren: silvery-white twin-tails + pointy elf ears + emerald eyes + white/gold robe
            drawCollar(primary: Color(red: 0.95, green: 0.96, blue: 0.99), secondary: Color(red: 0.90, green: 0.74, blue: 0.28), neck: fairShade)
            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.26, green: 0.72, blue: 0.48))

            // Pointy elf ears protruding left and right
            h(-2, 4, 2, 1, color: fairSkin)
            h(-2, 4, 1, 1, color: fairHi)
            h(8, 4, 2, 1, color: fairSkin)
            h(9, 4, 1, 1, color: fairHi)

            // Silvery-white middle-parted hair + twin-tails
            let silver = Color(red: 0.92, green: 0.95, blue: 0.99)
            let silverShade = Color(red: 0.74, green: 0.80, blue: 0.89)
            h(0, 0, 8, 2, color: silver)
            h(0, 2, 3, 1, color: silver)
            h(5, 2, 3, 1, color: silver)
            h(0, 3, 1, 1, color: silverShade)
            h(7, 3, 1, 1, color: silverShade)
            // Side twin-tails below the elf ears
            h(-1, 1, 1, 3, color: silver)
            h(8, 1, 1, 3, color: silver)
            h(-1, 5, 1, 4, color: silverShade)
            h(8, 5, 1, 4, color: silverShade)
            return fairSkin

        case .anya:
            // Anya Forger: sakura-pink bob + iconic black/gold cone hair ornaments + bright green eyes
            drawCollar(primary: Color(red: 0.14, green: 0.14, blue: 0.19), secondary: Color(red: 0.95, green: 0.78, blue: 0.26), neck: fairShade)
            drawHumanBase(skin: fairSkin, hi: fairHi, shade: fairShade, iris: Color(red: 0.28, green: 0.78, blue: 0.50))

            let pink = Color(red: 0.96, green: 0.63, blue: 0.75)
            let pinkHi = Color(red: 1.0, green: 0.78, blue: 0.86)
            let pinkShade = Color(red: 0.84, green: 0.48, blue: 0.62)
            let gold = Color(red: 0.98, green: 0.82, blue: 0.30)

            // Pink bob hair
            h(0, 0, 8, 2, color: pink)
            h(0, 2, 3, 1, color: pink)
            h(5, 2, 3, 1, color: pink)
            h(1, 0, 3, 1, color: pinkHi)
            h(-1, 1, 1, 5, color: pink)
            h(8, 1, 1, 5, color: pink)
            h(-1, 5, 1, 1, color: pinkShade)
            h(8, 5, 1, 1, color: pinkShade)

            // Iconic black-and-gold cone ornaments on top corners
            h(0, -2, 2, 2, color: outline)
            h(0, -1, 2, 1, color: gold)
            h(6, -2, 2, 2, color: outline)
            h(6, -1, 2, 1, color: gold)
            return fairSkin

        case .goku:
            // Son Goku: transforms into SUPER SAIYAN (golden hair + teal eyes) while `.working`!
            let superSaiyan = (state == .working)
            drawCollar(primary: Color(red: 0.96, green: 0.42, blue: 0.10), secondary: Color(red: 0.16, green: 0.34, blue: 0.78), neck: warmShade)
            let eyeColor = superSaiyan ? Color(red: 0.18, green: 0.92, blue: 0.72) : Color(red: 0.10, green: 0.11, blue: 0.15)
            drawHumanBase(skin: warmSkin, hi: fairSkin, shade: warmShade, iris: eyeColor)

            let hairMain = superSaiyan ? Color(red: 1.0, green: 0.88, blue: 0.22) : Color(red: 0.12, green: 0.13, blue: 0.17)
            let hairHi = superSaiyan ? Color(red: 1.0, green: 0.97, blue: 0.68) : Color(red: 0.25, green: 0.27, blue: 0.34)

            // Iconic tall dramatic spiky Goku hair
            h(0, 0, 8, 2, color: hairMain)
            h(0, 2, 2, 1, color: hairMain)
            h(6, 2, 2, 1, color: hairMain)
            h(3, 2, 2, 1, color: hairMain)
            h(-1, -1, 2, 2, color: hairMain)
            h(7, -1, 2, 2, color: hairMain)
            h(1, -2, 2, 2, color: hairHi)
            h(3, -3, 2, 3, color: hairMain)
            h(4, -3, 1, 2, color: hairHi)
            h(5, -2, 2, 2, color: hairMain)
            return warmSkin

        case .pikachu:
            // Pikachu: bright electric yellow block head + black-tipped ears + red electric cheeks!
            let yellow = Color(red: 1.0, green: 0.85, blue: 0.20)
            let yellowHi = Color(red: 1.0, green: 0.94, blue: 0.48)
            let yellowShade = Color(red: 0.88, green: 0.68, blue: 0.10)
            drawCollar(primary: yellow, secondary: yellowShade, neck: yellow)

            // Head cube
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: yellow)
            h(1, 1, 3, 1, color: yellowHi)
            h(0, 7, 8, 1, color: yellowShade)

            // Tall pointy ears with iconic black tips
            h(0, -2, 2, 1, color: outline)
            h(0, -1, 2, 1, color: yellow)
            h(6, -2, 2, 1, color: outline)
            h(6, -1, 2, 1, color: yellow)

            // Shiny black eyes (or sleeping eyelids)
            if state == .idle {
                h(1, 4, 2, 1, color: outline)
                h(5, 4, 2, 1, color: outline)
            } else {
                h(1, 3, 2, 2, color: outline)
                h(5, 3, 2, 2, color: outline)
                h(1, 3, 1, 1, color: .white)
                h(5, 3, 1, 1, color: .white)
            }

            // Tiny nose + cute smile
            h(3, 5, 2, 1, color: outline)
            h(2, 6, 4, 1, color: Color(red: 0.55, green: 0.24, blue: 0.16))

            // Iconic bright red electric cheeks (spark bright when working!)
            let cheekColor = (state == .working && tick % 3 == 0)
                ? Color(red: 1.0, green: 0.46, blue: 0.24)
                : Color(red: 0.96, green: 0.22, blue: 0.20)
            h(0, 5, 2, 2, color: cheekColor)
            h(6, 5, 2, 2, color: cheekColor)
            return yellow

        case .chopper:
            // Tony Tony Chopper: pink X hat + brown reindeer antlers + tan fur + iconic blue nose!
            let fur = Color(red: 0.84, green: 0.64, blue: 0.44)
            let furHi = Color(red: 0.93, green: 0.76, blue: 0.58)
            let furShade = Color(red: 0.68, green: 0.48, blue: 0.30)
            drawCollar(primary: Color(red: 0.82, green: 0.22, blue: 0.26), secondary: furShade, neck: fur)

            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: fur)
            h(1, 2, 6, 4, color: furHi)
            h(0, 7, 8, 1, color: furShade)

            // Eyes
            drawAnimeEyes(on: canvas, headX: headX, headY: headY, iris: outline, state: state, tick: tick, outline: outline)

            // Iconic bright blue reindeer nose + cute mouth
            h(3, 5, 2, 1, color: Color(red: 0.20, green: 0.52, blue: 0.96))
            h(3, 6, 2, 1, color: Color(red: 0.54, green: 0.28, blue: 0.22))

            // Brown antlers sticking out on both sides of the hat
            let antler = Color(red: 0.44, green: 0.28, blue: 0.18)
            h(-2, -1, 2, 1, color: antler)
            h(-2, -2, 1, 1, color: antler)
            h(8, -1, 2, 1, color: antler)
            h(9, -2, 1, 1, color: antler)

            // Bright pink top hat + crisp white X
            let hatPink = Color(red: 0.94, green: 0.43, blue: 0.61)
            let hatShade = Color(red: 0.78, green: 0.30, blue: 0.48)
            h(0, -2, 8, 3, color: hatPink)
            h(-1, 1, 10, 1, color: hatShade)
            // White X cross on front of hat
            h(2, -2, 1, 1, color: .white)
            h(5, -2, 1, 1, color: .white)
            h(3, -1, 2, 1, color: .white)
            h(2, 0, 1, 1, color: .white)
            h(5, 0, 1, 1, color: .white)
            return fur

        case .pochita:
            // Pochita (Chainsaw Man): adorable bright orange block puppy + metallic forehead chainsaw!
            let orange = Color(red: 1.0, green: 0.49, blue: 0.16)
            let orangeHi = Color(red: 1.0, green: 0.66, blue: 0.36)
            let orangeShade = Color(red: 0.82, green: 0.34, blue: 0.08)
            drawCollar(primary: orange, secondary: orangeShade, neck: orange)

            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: orange)
            h(1, 1, 6, 2, color: orangeHi)
            h(0, 7, 8, 1, color: orangeShade)

            // Cute little dog ears on top-left and top-right
            h(0, -1, 2, 1, color: orangeShade)
            h(6, -1, 2, 1, color: orangeShade)

            // Shiny adorable puppy eyes
            if state == .idle {
                h(1, 4, 2, 1, color: outline)
                h(5, 4, 2, 1, color: outline)
            } else {
                h(1, 4, 2, 2, color: outline)
                h(5, 4, 2, 2, color: outline)
                h(1, 4, 1, 1, color: .white)
                h(5, 4, 1, 1, color: .white)
            }

            // Cute ':3' puppy mouth
            h(3, 6, 2, 1, color: .white)
            h(3, 5, 2, 1, color: orangeShade)

            // Iconic metallic silver chainsaw blade sticking straight up from forehead!
            let rev = (state == .working && tick % 2 == 0)
            let bladeMetal = rev ? Color(red: 0.88, green: 0.93, blue: 0.98) : Color(red: 0.65, green: 0.71, blue: 0.79)
            let bladeEdge = rev ? Color(red: 0.25, green: 0.28, blue: 0.34) : outline
            h(2, -3, 1, 4, color: bladeEdge)
            h(5, -3, 1, 4, color: bladeEdge)
            h(3, -3, 2, 5, color: bladeMetal)
            h(3, 1, 2, 1, color: Color(red: 0.30, green: 0.34, blue: 0.40))
            return orange

        case .chiikawa:
            // Chiikawa (吉伊卡哇): chubby snow-white critter, tiny rounded ears, rosy cheeks & pink bear pochette!
            let fur = Color(red: 0.99, green: 0.99, blue: 0.98)
            let furShade = Color(red: 0.90, green: 0.88, blue: 0.86)
            let pinkCheek = Color(red: 0.99, green: 0.68, blue: 0.75)
            let pochette = Color(red: 0.96, green: 0.56, blue: 0.68)
            drawCollar(primary: fur, secondary: pochette, neck: fur)
            // Signature diagonal pink pochette bag detail on collar
            canvas.px(9, shirtY, 2, 2, color: pochette)

            // Cute tiny rounded white ears on top corners with crisp dark outline cap
            h(0, -3, 2, 1, color: outline)
            h(-1, -2, 3, 2, color: outline)
            h(0, -2, 2, 2, color: fur)
            h(6, -3, 2, 1, color: outline)
            h(6, -2, 3, 2, color: outline)
            h(6, -2, 2, 2, color: fur)

            // Round chubby white head
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: fur)
            h(0, 7, 8, 1, color: furShade)
            // Connect ears cleanly into head
            h(0, -1, 2, 1, color: fur)
            h(6, -1, 2, 1, color: fur)

            // Tiny soft eyebrows
            h(1, 2, 1, 1, color: Color(red: 0.52, green: 0.46, blue: 0.45))
            h(6, 2, 1, 1, color: Color(red: 0.52, green: 0.46, blue: 0.45))

            // Big glossy round eyes (closed when idle)
            if state == .idle {
                h(1, 4, 2, 1, color: outline)
                h(5, 4, 2, 1, color: outline)
            } else {
                h(1, 3, 2, 2, color: outline)
                h(5, 3, 2, 2, color: outline)
                h(1, 3, 1, 1, color: .white)
                h(5, 3, 1, 1, color: .white)
            }

            // Soft sakura pink cheeks + tiny `w` smile
            h(0, 5, 2, 1, color: pinkCheek)
            h(6, 5, 2, 1, color: pinkCheek)
            h(3, 5, 2, 1, color: outline)
            if state == .working && tick % 2 == 0 {
                // Excited tiny open mouth while working!
                h(3, 6, 2, 1, color: Color(red: 0.96, green: 0.52, blue: 0.58))
            }
            return fur

        case .hachiware:
            // Hachiware (小八貓): snow-white cat with iconic sky-blue `八` parted bangs & blue cat ears!
            let fur = Color(red: 0.99, green: 0.99, blue: 1.0)
            let furShade = Color(red: 0.87, green: 0.91, blue: 0.96)
            let skyBlue = Color(red: 0.43, green: 0.72, blue: 0.95)
            let deepBlue = Color(red: 0.28, green: 0.54, blue: 0.82)
            let pinkCheek = Color(red: 0.99, green: 0.68, blue: 0.75)
            drawCollar(primary: fur, secondary: skyBlue, neck: fur)

            // Pointy sky-blue cat ears
            h(0, -3, 2, 2, color: outline)
            h(0, -2, 2, 2, color: skyBlue)
            h(0, -2, 1, 1, color: deepBlue)
            h(6, -3, 2, 2, color: outline)
            h(6, -2, 2, 2, color: skyBlue)
            h(7, -2, 1, 1, color: deepBlue)

            // Head base
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: fur)
            h(0, 7, 8, 1, color: furShade)

            // Iconic sky-blue `八` parted forehead bangs (leaving crisp white V in center!)
            h(0, 0, 3, 2, color: skyBlue)
            h(0, 2, 2, 1, color: skyBlue)
            h(5, 0, 3, 2, color: skyBlue)
            h(6, 2, 2, 1, color: skyBlue)
            h(0, 0, 1, 2, color: deepBlue)
            h(7, 0, 1, 2, color: deepBlue)

            // Expressive shiny cat eyes
            if state == .idle {
                h(1, 4, 2, 1, color: outline)
                h(5, 4, 2, 1, color: outline)
            } else {
                h(1, 3, 2, 2, color: outline)
                h(5, 3, 2, 2, color: outline)
                h(1, 3, 1, 1, color: .white)
                h(5, 3, 1, 1, color: .white)
            }

            // Rosy cheeks + cheerful `:3` cat mouth
            h(0, 5, 1, 1, color: pinkCheek)
            h(7, 5, 1, 1, color: pinkCheek)
            h(3, 5, 2, 1, color: outline)
            h(3, 6, 2, 1, color: Color(red: 0.96, green: 0.56, blue: 0.62))
            return fur

        case .usagi:
            // Usagi (烏薩奇): creamy-yellow chaotic bunny with tall upright pink-lined ears & Yaha! grin!
            let cream = Color(red: 1.0, green: 0.93, blue: 0.66)
            let creamHi = Color(red: 1.0, green: 0.97, blue: 0.82)
            let creamShade = Color(red: 0.92, green: 0.80, blue: 0.46)
            let earPink = Color(red: 0.98, green: 0.67, blue: 0.72)
            let peachCheek = Color(red: 0.99, green: 0.64, blue: 0.62)
            drawCollar(primary: cream, secondary: creamShade, neck: cream)

            // Iconic tall upright bunny ears with pastel pink inner ears and crisp outline cap!
            h(1, -4, 2, 1, color: outline)
            h(0, -3, 3, 3, color: outline)
            h(1, -3, 2, 3, color: cream)
            h(1, -2, 1, 2, color: earPink)
            h(5, -4, 2, 1, color: outline)
            h(5, -3, 3, 3, color: outline)
            h(5, -3, 2, 3, color: cream)
            h(6, -2, 1, 2, color: earPink)

            // Chubby cream-yellow bunny head
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            h(0, 0, 8, 8, color: cream)
            h(1, 0, 6, 2, color: creamHi)
            h(0, 7, 8, 1, color: creamShade)
            // Seamless ear base into head
            h(1, -1, 2, 1, color: cream)
            h(5, -1, 2, 1, color: cream)

            // Mischievous tiny eyebrows
            h(1, 2, 2, 1, color: Color(red: 0.58, green: 0.42, blue: 0.24))
            h(5, 2, 2, 1, color: Color(red: 0.58, green: 0.42, blue: 0.24))

            // High-energy shiny eyes (closed when idle)
            if state == .idle {
                h(1, 4, 2, 1, color: outline)
                h(5, 4, 2, 1, color: outline)
            } else {
                h(1, 3, 2, 2, color: outline)
                h(5, 3, 2, 2, color: outline)
                h(1, 3, 1, 1, color: .white)
                h(5, 3, 1, 1, color: .white)
            }

            // Bright peachy cheeks + energetic Usagi grin (`呀哈!` open mouth when working!)
            h(0, 5, 2, 1, color: peachCheek)
            h(6, 5, 2, 1, color: peachCheek)
            if state == .working {
                h(2, 5, 4, 1, color: outline)
                h(3, 6, 2, 1, color: Color(red: 0.96, green: 0.42, blue: 0.48))
            } else {
                h(3, 5, 2, 1, color: outline)
                h(3, 6, 2, 1, color: Color(red: 0.92, green: 0.52, blue: 0.54))
            }
            return cream
        }
    }

    private static func drawAnimeEyes(
        on canvas: PixelCanvas,
        headX: Int,
        headY: Int,
        iris: Color,
        state: AgentState,
        tick: Int,
        outline: Color
    ) {
        switch state {
        case .working:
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
            canvas.px(headX + 1, headY + 4, 2, 1, color: outline)
            canvas.px(headX + 5, headY + 4, 2, 1, color: outline)
        }
    }
}
