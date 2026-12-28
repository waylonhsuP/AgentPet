import SwiftUI
import AgentPetCore

/// Renders 15 iconic anime & Chiikawa characters in crisp Minecraft 8×8 pixel-head style.
/// Returns the hand color used for the typing-on-laptop animation.
enum AnimePixelRenderer {
    static func draw(
        character: AnimeCharacter,
        on canvas: PixelCanvas,
        theme: AgentTheme,
        state: AgentState,
        bodyDY: Int,
        tick: Int,
        outline: Color
    ) -> Color {
        let headX = 4, headY = 4 + bodyDY
        let shirtY = min(13, 13 + max(0, bodyDY))
        let fair = (s: Color(hex: 0xFDE4D0), hi: Color(hex: 0xFFF3E8), sh: Color(hex: 0xE6BFAA))
        let warm = (s: Color(hex: 0xF0C29C), hi: Color(hex: 0xFDE4D0), sh: Color(hex: 0xCF9972))
        let blush = Color(hex: 0xFA9EB3, opacity: 0.65)
        let mouth = Color(hex: 0xBA7569)

        func draw(_ rects: [(Int, Int, Int, Int, Color)]) {
            canvas.drawRects(rects, originX: headX, originY: headY)
        }
        func collar(_ primary: Color, _ secondary: Color, neck: Color) {
            canvas.px(3, shirtY, 10, 2, color: outline)
            canvas.px(4, shirtY, 8, 2, color: primary)
            canvas.px(6, shirtY, 4, 2, color: secondary)
            canvas.px(7, shirtY, 2, 1, color: neck)
            canvas.px(4, shirtY + 1, color: theme.accentColor.swiftUIColor)
        }
        func humanHead(_ skin: (s: Color, hi: Color, sh: Color), iris: Color, eyes: Bool = true) {
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            draw([(0,0,8,8,skin.s), (1,2,2,1,skin.hi), (0,7,8,1,skin.sh), (1,5,1,1,blush), (6,5,1,1,blush), (3,6,2,1,mouth)])
            if eyes { canvas.drawBlockEyes(headX: headX, headY: headY, iris: iris, state: state, tick: tick, outline: outline) }
        }
        func mascotHead(fill: Color, shade: Color, hi: (Int, Int, Int, Int, Color)? = nil, eyeY: Int = 3) {
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            draw([(0,0,8,8,fill), (0,7,8,1,shade)])
            if let hi { draw([hi]) }
            canvas.drawMascotEyes(headX: headX, headY: headY, eyeY: eyeY, state: state, outline: outline)
        }

        switch character {
        case .gojo:
            collar(Color(hex: 0x212638), Color(hex: 0x38425C), neck: fair.sh)
            humanHead(fair, iris: Color(hex: 0x4DE6FF), eyes: false)
            let w = Color(hex: 0xF2F7FF), sv = Color(hex: 0xC7D6F0)
            draw([(-1,3,10,2,Color(hex: 0x1A1C29)), (1,3,6,1,Color(hex: 0x2B3042)),
                  (0,-1,8,4,w), (1,-2,2,1,w), (4,-2,2,1,w), (7,-2,1,1,sv), (0,1,1,2,sv), (7,1,1,2,sv), (3,0,2,1,sv)])
            if state == .working {
                let glow = (tick % 4 < 2) ? Color(hex: 0x73F5FF) : Color(hex: 0x38C7FF)
                draw([(2,4,1,1,glow), (5,4,1,1,glow)])
            }
            return fair.s

        case .luffy:
            collar(Color(hex: 0xD63333), Color(hex: 0xFAD147), neck: warm.sh)
            humanHead(warm, iris: Color(hex: 0x1F1F29))
            let bk = Color(hex: 0x21242E), st = Color(hex: 0xF5C94D), sh = Color(hex: 0xD19E2E)
            draw([(1,5,1,1,Color(hex: 0x8F3D33)), (2,6,4,1,Color(hex: 0xFFFAF5)),
                  (0,1,8,1,bk), (0,2,2,1,bk), (4,2,1,1,bk), (6,2,2,1,bk), (-1,2,1,2,bk), (8,2,1,2,bk),
                  (1,-2,6,1,Color(hex: 0xFFE685)), (0,-1,8,1,st), (0,0,8,1,Color(hex: 0xDB2B2E)),
                  (-2,1,12,1,st), (-2,1,2,1,sh), (8,1,2,1,sh)])
            return warm.s

        case .tanjiro:
            canvas.px(3, shirtY, 10, 2, color: outline)
            for cx in 0..<8 {
                let g = Color(hex: 0x26B875), d = Color(hex: 0x1C1F29)
                canvas.px(4 + cx, shirtY, color: cx % 2 == 0 ? g : d)
                canvas.px(4 + cx, shirtY + 1, color: cx % 2 == 0 ? d : g)
            }
            canvas.px(7, shirtY, 2, 1, color: fair.sh)
            humanHead(fair, iris: Color(hex: 0x942438))
            let hd = Color(hex: 0x381A21), hr = Color(hex: 0x8A2938)
            draw([(1,2,2,1,Color(hex: 0xBD2638)), (1,3,1,1,Color(hex: 0x9E1F30)),
                  (0,0,8,2,hd), (0,-1,2,1,hr), (3,-1,2,1,hd), (6,-1,2,1,hr), (3,1,2,1,hr), (6,2,2,1,hd), (-1,1,1,2,hr), (8,1,1,2,hd)])
            return fair.s

        case .nezuko:
            collar(Color(hex: 0xF09EB8), Color(hex: 0x802E3D), neck: fair.sh)
            humanHead(fair, iris: Color(hex: 0xFA73AD))
            let bk = Color(hex: 0x21212B), og = Color(hex: 0xF27D33)
            draw([(2,6,4,1,Color(hex: 0x42C770)), (3,6,1,1,Color(hex: 0x80EB9E)), (1,6,1,1,Color(hex: 0xC7333D)), (6,6,1,1,Color(hex: 0xC7333D)),
                  (2,7,4,1,Color(hex: 0x298F4D)), (0,0,8,2,bk), (0,2,2,1,bk), (6,2,2,1,bk), (1,0,2,1,Color(hex: 0xFA8CBD)),
                  (-1,1,1,6,bk), (8,1,1,6,bk), (-1,7,1,3,og), (8,7,1,3,og)])
            return fair.s

        case .naruto:
            collar(Color(hex: 0xF5751F), Color(hex: 0x262938), neck: warm.sh)
            humanHead(warm, iris: Color(hex: 0x389EF5))
            let wk = Color(hex: 0x9E6642), gd = Color(hex: 0xFFD438), gh = Color(hex: 0xFFF08C)
            draw([(0,5,1,2,wk), (7,5,1,2,wk), (0,1,8,2,Color(hex: 0x264075)), (2,1,4,2,Color(hex: 0xCCD9E8)), (3,1,2,1,Color(hex: 0xF0F7FF)),
                  (0,0,8,1,gd), (0,-1,2,1,gd), (2,-2,2,2,gh), (5,-2,2,2,gd), (7,-1,1,1,gh)])
            return warm.s

        case .miku:
            collar(Color(hex: 0xC7CFDB), Color(hex: 0x38D1C2), neck: fair.sh)
            humanHead(fair, iris: Color(hex: 0x2ED1C7))
            let tl = Color(hex: 0x38D1C2), th = Color(hex: 0x85F5E6), ts = Color(hex: 0x219E99), mg = Color(hex: 0xFF4D8F)
            let b = (state == .working && tick % 4 < 2) ? -1 : 0
            draw([(0,0,8,3,tl), (3,2,1,1,fair.s), (1,0,3,1,th), (5,0,2,1,th),
                  (-1,1,1,2,outline), (-1,1,1,1,mg), (8,1,1,2,outline), (8,1,1,1,mg),
                  (-2,2+b,1,8,tl), (-2,2+b,1,2,th), (-1,3+b,1,6,ts), (9,2+b,1,8,tl), (9,2+b,1,2,th), (8,3+b,1,6,ts)])
            return fair.s

        case .frieren:
            collar(Color(hex: 0xF2F5FC), Color(hex: 0xE6BD47), neck: fair.sh)
            humanHead(fair, iris: Color(hex: 0x42B87A))
            let sv = Color(hex: 0xEBF2FC), ss = Color(hex: 0xBDCCE3)
            draw([(-2,4,2,1,fair.s), (-2,4,1,1,fair.hi), (8,4,2,1,fair.s), (9,4,1,1,fair.hi),
                  (0,0,8,2,sv), (0,2,3,1,sv), (5,2,3,1,sv), (0,3,1,1,ss), (7,3,1,1,ss),
                  (-1,1,1,3,sv), (8,1,1,3,sv), (-1,5,1,4,ss), (8,5,1,4,ss)])
            return fair.s

        case .anya:
            collar(Color(hex: 0x242430), Color(hex: 0xF2C742), neck: fair.sh)
            humanHead(fair, iris: Color(hex: 0x47C780))
            let pk = Color(hex: 0xF5A1BF), ph = Color(hex: 0xFFC7DB), ps = Color(hex: 0xD67A9E), gd = Color(hex: 0xFAD14D)
            draw([(0,0,8,2,pk), (0,2,3,1,pk), (5,2,3,1,pk), (1,0,3,1,ph), (-1,1,1,5,pk), (8,1,1,5,pk), (-1,5,1,1,ps), (8,5,1,1,ps),
                  (0,-2,2,2,outline), (0,-1,2,1,gd), (6,-2,2,2,outline), (6,-1,2,1,gd)])
            return fair.s

        case .goku:
            let ssj = (state == .working)
            collar(Color(hex: 0xF56B1A), Color(hex: 0x2957C7), neck: warm.sh)
            humanHead(warm, iris: ssj ? Color(hex: 0x2EEBB8) : Color(hex: 0x1A1C26))
            let hm = ssj ? Color(hex: 0xFFE038) : Color(hex: 0x1F212B)
            let hh = ssj ? Color(hex: 0xFFF7AD) : Color(hex: 0x404557)
            draw([(0,0,8,2,hm), (0,2,2,1,hm), (3,2,2,1,hm), (6,2,2,1,hm), (-1,-1,2,2,hm), (7,-1,2,2,hm),
                  (1,-2,2,2,hh), (3,-3,2,3,hm), (4,-3,1,2,hh), (5,-2,2,2,hm)])
            return warm.s

        case .pikachu:
            let y = Color(hex: 0xFFD933), ys = Color(hex: 0xE0AD1A)
            collar(y, ys, neck: y)
            mascotHead(fill: y, shade: ys, hi: (1,1,3,1,Color(hex: 0xFFF07A)))
            let ck = (state == .working && tick % 3 == 0) ? Color(hex: 0xFF753D) : Color(hex: 0xF53833)
            draw([(0,-2,2,1,outline), (0,-1,2,1,y), (6,-2,2,1,outline), (6,-1,2,1,y),
                  (3,5,2,1,outline), (2,6,4,1,Color(hex: 0x8C3D29)), (0,5,2,2,ck), (6,5,2,2,ck)])
            return y

        case .chopper:
            let fur = Color(hex: 0xD6A370), fs = Color(hex: 0xAD7A4D), ant = Color(hex: 0x70472E)
            collar(Color(hex: 0xD13842), fs, neck: fur)
            canvas.px(headX - 1, headY - 1, 10, 10, color: outline)
            draw([(0,0,8,8,fur), (1,2,6,4,Color(hex: 0xEDC294)), (0,7,8,1,fs),
                  (3,5,2,1,Color(hex: 0x3385F5)), (3,6,2,1,Color(hex: 0x8A4738)),
                  (-2,-1,2,1,ant), (-2,-2,1,1,ant), (8,-1,2,1,ant), (9,-2,1,1,ant),
                  (0,-2,8,3,Color(hex: 0xF06E9C)), (-1,1,10,1,Color(hex: 0xC74D7A)),
                  (2,-2,1,1,.white), (5,-2,1,1,.white), (3,-1,2,1,.white), (2,0,1,1,.white), (5,0,1,1,.white)])
            canvas.drawBlockEyes(headX: headX, headY: headY, iris: outline, state: state, tick: tick, outline: outline)
            return fur

        case .pochita:
            let og = Color(hex: 0xFF7D29), os = Color(hex: 0xD15714)
            collar(og, os, neck: og)
            mascotHead(fill: og, shade: os, hi: (1,1,6,2,Color(hex: 0xFFA85C)), eyeY: 4)
            let rev = (state == .working && tick % 2 == 0)
            let bm = rev ? Color(hex: 0xE0EDFA) : Color(hex: 0xA6B5C9), be = rev ? Color(hex: 0x404757) : outline
            draw([(0,-1,2,1,os), (6,-1,2,1,os), (3,6,2,1,.white), (3,5,2,1,os),
                  (2,-3,1,4,be), (5,-3,1,4,be), (3,-3,2,5,bm), (3,1,2,1,Color(hex: 0x4D5766))])
            return og

        case .chiikawa:
            let fur = Color(hex: 0xFCFCFA), pk = Color(hex: 0xFCADBF), poc = Color(hex: 0xF58FAD), br = Color(hex: 0x857573)
            collar(fur, poc, neck: fur)
            canvas.px(9, shirtY, 2, 2, color: poc)
            draw([(0,-3,2,1,outline), (-1,-2,3,2,outline), (0,-2,2,2,fur), (6,-3,2,1,outline), (6,-2,3,2,outline), (6,-2,2,2,fur)])
            mascotHead(fill: fur, shade: Color(hex: 0xE6E0DB))
            draw([(0,-1,2,1,fur), (6,-1,2,1,fur), (1,2,1,1,br), (6,2,1,1,br), (0,5,2,1,pk), (6,5,2,1,pk), (3,5,2,1,outline)])
            if state == .working && tick % 2 == 0 { draw([(3,6,2,1,Color(hex: 0xF58594))]) }
            return fur

        case .hachiware:
            let fur = Color(hex: 0xFCFCFF), sb = Color(hex: 0x6EB8F2), db = Color(hex: 0x478AD1), pk = Color(hex: 0xFCADBF)
            collar(fur, sb, neck: fur)
            draw([(0,-3,2,2,outline), (0,-2,2,2,sb), (0,-2,1,1,db), (6,-3,2,2,outline), (6,-2,2,2,sb), (7,-2,1,1,db)])
            mascotHead(fill: fur, shade: Color(hex: 0xDEE8F5))
            draw([(0,0,3,2,sb), (0,2,2,1,sb), (5,0,3,2,sb), (6,2,2,1,sb), (0,0,1,2,db), (7,0,1,2,db),
                  (0,5,1,1,pk), (7,5,1,1,pk), (3,5,2,1,outline), (3,6,2,1,Color(hex: 0xF58F9E))])
            return fur

        case .usagi:
            let cr = Color(hex: 0xFFEDA8), cs = Color(hex: 0xEBCC75), ep = Color(hex: 0xFAABB8), pc = Color(hex: 0xFCA39E), br = Color(hex: 0x946B3D)
            collar(cr, cs, neck: cr)
            draw([(1,-4,2,1,outline), (0,-3,3,3,outline), (1,-3,2,3,cr), (1,-2,1,2,ep),
                  (5,-4,2,1,outline), (5,-3,3,3,outline), (5,-3,2,3,cr), (6,-2,1,2,ep)])
            mascotHead(fill: cr, shade: cs, hi: (1,0,6,2,Color(hex: 0xFFF7D1)))
            draw([(1,-1,2,1,cr), (5,-1,2,1,cr), (1,2,2,1,br), (5,2,2,1,br), (0,5,2,1,pc), (6,5,2,1,pc)])
            if state == .working {
                draw([(2,5,4,1,outline), (3,6,2,1,Color(hex: 0xF56B7A))])
            } else {
                draw([(3,5,2,1,outline), (3,6,2,1,Color(hex: 0xEB858A))])
            }
            return cr
        }
    }
}
