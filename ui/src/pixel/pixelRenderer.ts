import type {
  AgentState,
  AgentThemeId,
  AnimeCharacter,
  MinecraftHairstyle,
  MinecraftSkinTone,
  PetAvatar,
} from "../types";
import { AGENT_THEMES, HAIR_COLORS, hexAlpha, SKIN_PALETTES } from "./palettes";

type RectSpec = [dx: number, dy: number, w: number, h: number, color: string];

class PixelCanvas {
  private readonly ctx: CanvasRenderingContext2D;
  private readonly originX: number;
  private readonly originY: number;
  private readonly cell: number;

  constructor(ctx: CanvasRenderingContext2D, width: number, height: number) {
    this.ctx = ctx;
    this.cell = Math.floor(Math.min(width, height) / 16);
    this.originX = Math.floor((width - this.cell * 16) / 2);
    this.originY = Math.floor((height - this.cell * 16) / 2);
  }

  px(x: number, y: number, w: number, h: number, color: string): void {
    this.ctx.fillStyle = color;
    this.ctx.fillRect(
      this.originX + x * this.cell,
      this.originY + y * this.cell,
      w * this.cell,
      h * this.cell
    );
  }

  clippedPx(x: number, y: number, w: number, h: number, color: string): void {
    if (x < 0 || y < 0 || x + w > 16 || y + h > 16) return;
    this.px(x, y, w, h, color);
  }

  drawRects(rects: RectSpec[], ox: number, oy: number): void {
    for (const [dx, dy, w, h, color] of rects) {
      this.clippedPx(ox + dx, oy + dy, w, h, color);
    }
  }

  drawBlockEyes(
    headX: number,
    headY: number,
    iris: string,
    state: AgentState,
    tick: number,
    outline: string
  ): void {
    if (state === "working") {
      this.px(headX + 1, headY + 4, 1, 1, "#FFFFFF");
      this.px(headX + 2, headY + 4, 1, 1, iris);
      this.px(headX + 5, headY + 4, 1, 1, iris);
      this.px(headX + 6, headY + 4, 1, 1, "#FFFFFF");
    } else if (state === "waiting") {
      if (tick % 26 === 0) {
        this.px(headX + 1, headY + 4, 2, 1, outline);
        this.px(headX + 5, headY + 4, 2, 1, outline);
      } else if (Math.floor(tick / 10) % 2 === 0) {
        this.px(headX + 1, headY + 4, 1, 1, "#FFFFFF");
        this.px(headX + 2, headY + 4, 1, 1, iris);
        this.px(headX + 5, headY + 4, 1, 1, "#FFFFFF");
        this.px(headX + 6, headY + 4, 1, 1, iris);
      } else {
        this.px(headX + 1, headY + 4, 1, 1, iris);
        this.px(headX + 2, headY + 4, 1, 1, "#FFFFFF");
        this.px(headX + 5, headY + 4, 1, 1, iris);
        this.px(headX + 6, headY + 4, 1, 1, "#FFFFFF");
      }
    } else {
      this.px(headX + 1, headY + 4, 2, 1, outline);
      this.px(headX + 5, headY + 4, 2, 1, outline);
    }
  }

  drawMascotEyes(
    headX: number,
    headY: number,
    eyeY: number,
    state: AgentState,
    outline: string
  ): void {
    if (state === "idle") {
      this.px(headX + 1, headY + 4, 2, 1, outline);
      this.px(headX + 5, headY + 4, 2, 1, outline);
    } else {
      this.px(headX + 1, headY + eyeY, 2, 2, outline);
      this.px(headX + 5, headY + eyeY, 2, 2, outline);
      this.px(headX + 1, headY + eyeY, 1, 1, "#FFFFFF");
      this.px(headX + 5, headY + eyeY, 1, 1, "#FFFFFF");
    }
  }

  drawRadialGlow(
    cx: number,
    cy: number,
    rx: number,
    ry: number,
    hex: string,
    opacity: number
  ): void {
    const centerX = this.originX + cx * this.cell;
    const centerY = this.originY + cy * this.cell;
    const radius = Math.max(rx, ry) * this.cell;
    const grad = this.ctx.createRadialGradient(centerX, centerY, 1, centerX, centerY, radius);
    grad.addColorStop(0, hexAlpha(hex, Math.max(0, Math.min(1, opacity))));
    grad.addColorStop(1, hexAlpha(hex, 0));
    this.ctx.fillStyle = grad;
    this.ctx.beginPath();
    this.ctx.ellipse(centerX, centerY, rx * this.cell, ry * this.cell, 0, 0, Math.PI * 2);
    this.ctx.fill();
  }
}

function drawAnime(
  character: AnimeCharacter,
  canvas: PixelCanvas,
  themeId: AgentThemeId,
  state: AgentState,
  bodyDY: number,
  tick: number,
  outline: string
): string {
  const theme = AGENT_THEMES[themeId] ?? AGENT_THEMES.generic;
  const headX = 4;
  const headY = 4 + bodyDY;
  const shirtY = Math.min(13, 13 + Math.max(0, bodyDY));
  const fair = { s: "#FDE4D0", hi: "#FFF3E8", sh: "#E6BFAA" };
  const warm = { s: "#F0C29C", hi: "#FDE4D0", sh: "#CF9972" };
  const blush = hexAlpha("#FA9EB3", 0.65);
  const mouth = "#BA7569";

  const draw = (rects: RectSpec[]) => canvas.drawRects(rects, headX, headY);
  const collar = (primary: string, secondary: string, neck: string) => {
    canvas.px(3, shirtY, 10, 2, outline);
    canvas.px(4, shirtY, 8, 2, primary);
    canvas.px(6, shirtY, 4, 2, secondary);
    canvas.px(7, shirtY, 2, 1, neck);
    canvas.px(4, shirtY + 1, 1, 1, theme.accentColor);
  };
  const humanHead = (
    skin: { s: string; hi: string; sh: string },
    iris: string,
    eyes = true
  ) => {
    canvas.px(headX - 1, headY - 1, 10, 10, outline);
    draw([
      [0, 0, 8, 8, skin.s],
      [1, 2, 2, 1, skin.hi],
      [0, 7, 8, 1, skin.sh],
      [1, 5, 1, 1, blush],
      [6, 5, 1, 1, blush],
      [3, 6, 2, 1, mouth],
    ]);
    if (eyes) canvas.drawBlockEyes(headX, headY, iris, state, tick, outline);
  };
  const mascotHead = (fill: string, shade: string, hi?: RectSpec, eyeY = 3) => {
    canvas.px(headX - 1, headY - 1, 10, 10, outline);
    draw([
      [0, 0, 8, 8, fill],
      [0, 7, 8, 1, shade],
    ]);
    if (hi) draw([hi]);
    canvas.drawMascotEyes(headX, headY, eyeY, state, outline);
  };

  switch (character) {
    case "gojo": {
      collar("#212638", "#38425C", fair.sh);
      humanHead(fair, "#4DE6FF", false);
      const w = "#F2F7FF",
        sv = "#C7D6F0";
      draw([
        [-1, 3, 10, 2, "#1A1C29"],
        [1, 3, 6, 1, "#2B3042"],
        [0, -1, 8, 4, w],
        [1, -2, 2, 1, w],
        [4, -2, 2, 1, w],
        [7, -2, 1, 1, sv],
        [0, 1, 1, 2, sv],
        [7, 1, 1, 2, sv],
        [3, 0, 2, 1, sv],
      ]);
      if (state === "working") {
        const glow = tick % 4 < 2 ? "#73F5FF" : "#38C7FF";
        draw([
          [2, 4, 1, 1, glow],
          [5, 4, 1, 1, glow],
        ]);
      }
      return fair.s;
    }

    case "luffy": {
      collar("#D63333", "#FAD147", warm.sh);
      humanHead(warm, "#1F1F29");
      const bk = "#21242E",
        st = "#F5C94D",
        sh = "#D19E2E";
      draw([
        [1, 5, 1, 1, "#8F3D33"],
        [2, 6, 4, 1, "#FFFAF5"],
        [0, 1, 8, 1, bk],
        [0, 2, 2, 1, bk],
        [4, 2, 1, 1, bk],
        [6, 2, 2, 1, bk],
        [-1, 2, 1, 2, bk],
        [8, 2, 1, 2, bk],
        [1, -2, 6, 1, "#FFE685"],
        [0, -1, 8, 1, st],
        [0, 0, 8, 1, "#DB2B2E"],
        [-2, 1, 12, 1, st],
        [-2, 1, 2, 1, sh],
        [8, 1, 2, 1, sh],
      ]);
      return warm.s;
    }

    case "tanjiro": {
      canvas.px(3, shirtY, 10, 2, outline);
      for (let cx = 0; cx < 8; cx++) {
        const g = "#26B875",
          d = "#1C1F29";
        canvas.px(4 + cx, shirtY, 1, 1, cx % 2 === 0 ? g : d);
        canvas.px(4 + cx, shirtY + 1, 1, 1, cx % 2 === 0 ? d : g);
      }
      canvas.px(7, shirtY, 2, 1, fair.sh);
      humanHead(fair, "#942438");
      const hd = "#381A21",
        hr = "#8A2938";
      draw([
        [1, 2, 2, 1, "#BD2638"],
        [1, 3, 1, 1, "#9E1F30"],
        [0, 0, 8, 2, hd],
        [0, -1, 2, 1, hr],
        [3, -1, 2, 1, hd],
        [6, -1, 2, 1, hr],
        [3, 1, 2, 1, hr],
        [6, 2, 2, 1, hd],
        [-1, 1, 1, 2, hr],
        [8, 1, 1, 2, hd],
      ]);
      return fair.s;
    }

    case "nezuko": {
      collar("#F09EB8", "#802E3D", fair.sh);
      humanHead(fair, "#FA73AD");
      const bk = "#21212B",
        og = "#F27D33";
      draw([
        [2, 6, 4, 1, "#42C770"],
        [3, 6, 1, 1, "#80EB9E"],
        [1, 6, 1, 1, "#C7333D"],
        [6, 6, 1, 1, "#C7333D"],
        [2, 7, 4, 1, "#298F4D"],
        [0, 0, 8, 2, bk],
        [0, 2, 2, 1, bk],
        [6, 2, 2, 1, bk],
        [1, 0, 2, 1, "#FA8CBD"],
        [-1, 1, 1, 6, bk],
        [8, 1, 1, 6, bk],
        [-1, 7, 1, 3, og],
        [8, 7, 1, 3, og],
      ]);
      return fair.s;
    }

    case "naruto": {
      collar("#F5751F", "#262938", warm.sh);
      humanHead(warm, "#389EF5");
      const wk = "#9E6642",
        gd = "#FFD438",
        gh = "#FFF08C";
      draw([
        [0, 5, 1, 2, wk],
        [7, 5, 1, 2, wk],
        [0, 1, 8, 2, "#264075"],
        [2, 1, 4, 2, "#CCD9E8"],
        [3, 1, 2, 1, "#F0F7FF"],
        [0, 0, 8, 1, gd],
        [0, -1, 2, 1, gd],
        [2, -2, 2, 2, gh],
        [5, -2, 2, 2, gd],
        [7, -1, 1, 1, gh],
      ]);
      return warm.s;
    }

    case "miku": {
      collar("#C7CFDB", "#38D1C2", fair.sh);
      humanHead(fair, "#2ED1C7");
      const tl = "#38D1C2",
        th = "#85F5E6",
        ts = "#219E99",
        mg = "#FF4D8F";
      const b = state === "working" && tick % 4 < 2 ? -1 : 0;
      draw([
        [0, 0, 8, 3, tl],
        [3, 2, 1, 1, fair.s],
        [1, 0, 3, 1, th],
        [5, 0, 2, 1, th],
        [-1, 1, 1, 2, outline],
        [-1, 1, 1, 1, mg],
        [8, 1, 1, 2, outline],
        [8, 1, 1, 1, mg],
        [-2, 2 + b, 1, 8, tl],
        [-2, 2 + b, 1, 2, th],
        [-1, 3 + b, 1, 6, ts],
        [9, 2 + b, 1, 8, tl],
        [9, 2 + b, 1, 2, th],
        [8, 3 + b, 1, 6, ts],
      ]);
      return fair.s;
    }

    case "frieren": {
      collar("#F2F5FC", "#E6BD47", fair.sh);
      humanHead(fair, "#42B87A");
      const sv = "#EBF2FC",
        ss = "#BDCCE3";
      draw([
        [-2, 4, 2, 1, fair.s],
        [-2, 4, 1, 1, fair.hi],
        [8, 4, 2, 1, fair.s],
        [9, 4, 1, 1, fair.hi],
        [0, 0, 8, 2, sv],
        [0, 2, 3, 1, sv],
        [5, 2, 3, 1, sv],
        [0, 3, 1, 1, ss],
        [7, 3, 1, 1, ss],
        [-1, 1, 1, 3, sv],
        [8, 1, 1, 3, sv],
        [-1, 5, 1, 4, ss],
        [8, 5, 1, 4, ss],
      ]);
      return fair.s;
    }

    case "anya": {
      collar("#242430", "#F2C742", fair.sh);
      humanHead(fair, "#47C780");
      const pk = "#F5A1BF",
        ph = "#FFC7DB",
        ps = "#D67A9E",
        gd = "#FAD14D";
      draw([
        [0, 0, 8, 2, pk],
        [0, 2, 3, 1, pk],
        [5, 2, 3, 1, pk],
        [1, 0, 3, 1, ph],
        [-1, 1, 1, 5, pk],
        [8, 1, 1, 5, pk],
        [-1, 5, 1, 1, ps],
        [8, 5, 1, 1, ps],
        [0, -2, 2, 2, outline],
        [0, -1, 2, 1, gd],
        [6, -2, 2, 2, outline],
        [6, -1, 2, 1, gd],
      ]);
      return fair.s;
    }

    case "goku": {
      const ssj = state === "working";
      collar("#F56B1A", "#2957C7", warm.sh);
      humanHead(warm, ssj ? "#2EEBB8" : "#1A1C26");
      const hm = ssj ? "#FFE038" : "#1F212B";
      const hh = ssj ? "#FFF7AD" : "#404557";
      draw([
        [0, 0, 8, 2, hm],
        [0, 2, 2, 1, hm],
        [3, 2, 2, 1, hm],
        [6, 2, 2, 1, hm],
        [-1, -1, 2, 2, hm],
        [7, -1, 2, 2, hm],
        [1, -2, 2, 2, hh],
        [3, -3, 2, 3, hm],
        [4, -3, 1, 2, hh],
        [5, -2, 2, 2, hm],
      ]);
      return warm.s;
    }

    case "pikachu": {
      const y = "#FFD933",
        ys = "#E0AD1A";
      collar(y, ys, y);
      mascotHead(y, ys, [1, 1, 3, 1, "#FFF07A"]);
      const ck = state === "working" && tick % 3 === 0 ? "#FF753D" : "#F53833";
      draw([
        [0, -2, 2, 1, outline],
        [0, -1, 2, 1, y],
        [6, -2, 2, 1, outline],
        [6, -1, 2, 1, y],
        [3, 5, 2, 1, outline],
        [2, 6, 4, 1, "#8C3D29"],
        [0, 5, 2, 2, ck],
        [6, 5, 2, 2, ck],
      ]);
      return y;
    }

    case "chopper": {
      const fur = "#D6A370",
        fs = "#AD7A4D",
        ant = "#70472E";
      collar("#D13842", fs, fur);
      canvas.px(headX - 1, headY - 1, 10, 10, outline);
      draw([
        [0, 0, 8, 8, fur],
        [1, 2, 6, 4, "#EDC294"],
        [0, 7, 8, 1, fs],
        [3, 5, 2, 1, "#3385F5"],
        [3, 6, 2, 1, "#8A4738"],
        [-2, -1, 2, 1, ant],
        [-2, -2, 1, 1, ant],
        [8, -1, 2, 1, ant],
        [9, -2, 1, 1, ant],
        [0, -2, 8, 3, "#F06E9C"],
        [-1, 1, 10, 1, "#C74D7A"],
        [2, -2, 1, 1, "#FFFFFF"],
        [5, -2, 1, 1, "#FFFFFF"],
        [3, -1, 2, 1, "#FFFFFF"],
        [2, 0, 1, 1, "#FFFFFF"],
        [5, 0, 1, 1, "#FFFFFF"],
      ]);
      canvas.drawBlockEyes(headX, headY, outline, state, tick, outline);
      return fur;
    }

    case "pochita": {
      const og = "#FF7D29",
        os = "#D15714";
      collar(og, os, og);
      mascotHead(og, os, [1, 1, 6, 2, "#FFA85C"], 4);
      const rev = state === "working" && tick % 2 === 0;
      const bm = rev ? "#E0EDFA" : "#A6B5C9";
      const be = rev ? "#404757" : outline;
      draw([
        [0, -1, 2, 1, os],
        [6, -1, 2, 1, os],
        [3, 6, 2, 1, "#FFFFFF"],
        [3, 5, 2, 1, os],
        [2, -3, 1, 4, be],
        [5, -3, 1, 4, be],
        [3, -3, 2, 5, bm],
        [3, 1, 2, 1, "#4D5766"],
      ]);
      return og;
    }

    case "chiikawa": {
      const fur = "#FCFCFA",
        pk = "#FCADBF",
        poc = "#F58FAD",
        br = "#857573";
      collar(fur, poc, fur);
      canvas.px(9, shirtY, 2, 2, poc);
      draw([
        [0, -3, 2, 1, outline],
        [-1, -2, 3, 2, outline],
        [0, -2, 2, 2, fur],
        [6, -3, 2, 1, outline],
        [6, -2, 3, 2, outline],
        [6, -2, 2, 2, fur],
      ]);
      mascotHead(fur, "#E6E0DB");
      draw([
        [0, -1, 2, 1, fur],
        [6, -1, 2, 1, fur],
        [1, 2, 1, 1, br],
        [6, 2, 1, 1, br],
        [0, 5, 2, 1, pk],
        [6, 5, 2, 1, pk],
        [3, 5, 2, 1, outline],
      ]);
      if (state === "working" && tick % 2 === 0) {
        draw([[3, 6, 2, 1, "#F58594"]]);
      }
      return fur;
    }

    case "hachiware": {
      const fur = "#FCFCFF",
        sb = "#6EB8F2",
        db = "#478AD1",
        pk = "#FCADBF";
      collar(fur, sb, fur);
      draw([
        [0, -3, 2, 2, outline],
        [0, -2, 2, 2, sb],
        [0, -2, 1, 1, db],
        [6, -3, 2, 2, outline],
        [6, -2, 2, 2, sb],
        [7, -2, 1, 1, db],
      ]);
      mascotHead(fur, "#DEE8F5");
      draw([
        [0, 0, 3, 2, sb],
        [0, 2, 2, 1, sb],
        [5, 0, 3, 2, sb],
        [6, 2, 2, 1, sb],
        [0, 0, 1, 2, db],
        [7, 0, 1, 2, db],
        [0, 5, 1, 1, pk],
        [7, 5, 1, 1, pk],
        [3, 5, 2, 1, outline],
        [3, 6, 2, 1, "#F58F9E"],
      ]);
      return fur;
    }

    case "usagi": {
      const cr = "#FFEDA8",
        cs = "#EBCC75",
        ep = "#FAABB8",
        pc = "#FCA39E",
        br = "#946B3D";
      collar(cr, cs, cr);
      draw([
        [1, -4, 2, 1, outline],
        [0, -3, 3, 3, outline],
        [1, -3, 2, 3, cr],
        [1, -2, 1, 2, ep],
        [5, -4, 2, 1, outline],
        [5, -3, 3, 3, outline],
        [5, -3, 2, 3, cr],
        [6, -2, 1, 2, ep],
      ]);
      mascotHead(cr, cs, [1, 0, 6, 2, "#FFF7D1"]);
      draw([
        [1, -1, 2, 1, cr],
        [5, -1, 2, 1, cr],
        [1, 2, 2, 1, br],
        [5, 2, 2, 1, br],
        [0, 5, 2, 1, pc],
        [6, 5, 2, 1, pc],
      ]);
      if (state === "working") {
        draw([
          [2, 5, 4, 1, outline],
          [3, 6, 2, 1, "#F56B7A"],
        ]);
      } else {
        draw([
          [3, 5, 2, 1, outline],
          [3, 6, 2, 1, "#EB858A"],
        ]);
      }
      return cr;
    }
  }
}

function drawMinecraftFace(
  skinTone: MinecraftSkinTone,
  hairstyle: MinecraftHairstyle,
  themeId: AgentThemeId,
  canvas: PixelCanvas,
  faceState: AgentState,
  actualState: AgentState,
  bodyDY: number,
  tick: number,
  outline: string
): string {
  const s = SKIN_PALETTES[skinTone];
  const theme = AGENT_THEMES[themeId] ?? AGENT_THEMES.generic;
  const shirtY = Math.min(13, 13 + Math.max(0, bodyDY));
  canvas.px(3, shirtY, 10, 2, outline);
  canvas.px(4, shirtY, 8, 2, theme.bodyPrimary);
  canvas.px(4, shirtY, 2, 1, theme.bodyHighlight);
  canvas.px(10, shirtY + 1, 2, 1, theme.bodyShadow);
  canvas.px(7, shirtY, 2, 1, s.shade);

  const headX = 4;
  const headY = 4 + bodyDY;
  canvas.px(headX - 1, headY - 1, 10, 10, outline);
  canvas.drawRects(
    [
      [0, 0, 8, 8, s.base],
      [1, 2, 2, 1, s.highlight],
      [0, 3, 1, 1, s.highlight],
      [0, 6, 1, 2, s.shade],
      [7, 6, 1, 2, s.shade],
      [1, 7, 6, 1, s.shade],
      [1, 5, 1, 1, hexAlpha(s.cheek, 0.65)],
      [6, 5, 1, 1, hexAlpha(s.cheek, 0.65)],
      [3, 5, 2, 1, s.nose],
      [3, 6, 2, 1, s.mouth],
    ],
    headX,
    headY
  );

  canvas.drawBlockEyes(headX, headY, s.iris, faceState, tick, outline);
  drawHairstyle(hairstyle, canvas, headX, headY, outline, tick, actualState);
  return s.base;
}

function drawHairstyle(
  style: MinecraftHairstyle,
  canvas: PixelCanvas,
  headX: number,
  headY: number,
  outline: string,
  tick: number,
  state: AgentState
): void {
  const c = HAIR_COLORS[style];
  const m = c.primary;
  const hi = c.highlight;
  const sh = c.shadow;
  const ac = c.accent ?? c.highlight;
  const bounce = state === "working" && tick % 4 < 2 ? -1 : 0;

  let rects: RectSpec[];
  switch (style) {
    case "classicSteve":
      rects = [
        [0, 0, 8, 2, m],
        [0, 2, 1, 1, sh],
        [7, 2, 1, 1, sh],
        [1, 0, 2, 1, hi],
        [5, 0, 2, 1, hi],
        [0, 1, 1, 1, sh],
        [7, 1, 1, 1, sh],
      ];
      break;
    case "sideSwept":
      rects = [
        [0, 0, 8, 2, m],
        [0, 2, 5, 1, m],
        [0, 3, 2, 1, sh],
        [7, 2, 1, 2, sh],
        [1, 0, 4, 1, hi],
        [2, 1, 2, 1, hi],
        [-1, 1, 1, 3, sh],
      ];
      break;
    case "spikyPunk":
      rects = [
        [0, 0, 8, 2, m],
        [0, -1, 1, 1, m],
        [2, -1, 2, 1, m],
        [5, -1, 1, 1, m],
        [7, -1, 1, 1, m],
        [2, -1, 1, 1, ac],
        [5, -1, 1, 1, ac],
        [1, 0, 2, 1, hi],
        [0, 2, 1, 1, sh],
        [7, 2, 1, 1, sh],
      ];
      break;
    case "bobCut":
      rects = [
        [0, 0, 8, 2, m],
        [0, 2, 3, 1, m],
        [4, 2, 4, 1, m],
        [1, 0, 3, 1, hi],
        [5, 0, 2, 1, hi],
        [-1, 1, 1, 6, m],
        [8, 1, 1, 6, m],
        [-1, 6, 1, 1, sh],
        [8, 6, 1, 1, sh],
        [0, 3, 1, 2, sh],
        [7, 3, 1, 2, sh],
      ];
      break;
    case "twinTails":
      rects = [
        [0, 0, 8, 3, m],
        [2, 2, 1, 1, hi],
        [1, 0, 3, 1, hi],
        [5, 0, 2, 1, hi],
        [-1, 2, 1, 1, ac],
        [8, 2, 1, 1, ac],
        [-2, 3 + bounce, 1, 4, m],
        [-1, 3 + bounce, 1, 3, sh],
        [9, 3 + bounce, 1, 4, m],
        [8, 3 + bounce, 1, 3, sh],
        [-2, 3 + bounce, 1, 1, hi],
        [9, 3 + bounce, 1, 1, hi],
      ];
      break;
    case "fluffyCurly":
      rects = [
        [1, -2, 6, 1, m],
        [0, -1, 8, 3, m],
        [-1, 0, 1, 4, m],
        [8, 0, 1, 4, m],
        [0, 2, 2, 1, sh],
        [6, 2, 2, 1, sh],
        [2, -2, 1, 1, hi],
        [5, -2, 1, 1, hi],
        [1, -1, 1, 1, hi],
        [4, -1, 1, 1, hi],
        [6, 0, 1, 1, hi],
        [-1, 1, 1, 1, hi],
        [8, 2, 1, 1, sh],
      ];
      break;
    case "longStraight":
      rects = [
        [0, 0, 8, 2, m],
        [0, 2, 3, 1, m],
        [5, 2, 3, 1, m],
        [1, 0, 2, 1, hi],
        [5, 0, 2, 1, hi],
        [-1, 1, 1, 9, m],
        [8, 1, 1, 9, m],
        [-1, 2, 1, 2, hi],
        [8, 2, 1, 2, hi],
        [0, 3, 1, 5, sh],
        [7, 3, 1, 5, sh],
      ];
      break;
    case "headbandSport":
      rects = [
        [0, 0, 8, 2, m],
        [1, -1, 2, 1, hi],
        [4, -1, 2, 1, m],
        [6, -1, 1, 1, hi],
        [1, 0, 3, 1, hi],
        [0, 2, 9, 1, ac],
        [1, 2, 2, 1, "rgba(255,255,255,0.85)"],
      ];
      break;
    case "curtainMiddle":
      rects = [
        [0, 0, 8, 2, m],
        [0, 2, 3, 1, m],
        [5, 2, 3, 1, m],
        [0, 3, 2, 1, m],
        [6, 3, 2, 1, m],
        [0, 4, 1, 1, sh],
        [7, 4, 1, 1, sh],
        [1, 0, 2, 1, hi],
        [5, 0, 2, 1, hi],
        [1, 2, 1, 1, hi],
        [6, 2, 1, 1, hi],
      ];
      break;
    case "mintCrest":
      rects = [
        [0, 0, 8, 1, sh],
        [2, -1, 4, 3, m],
        [3, -1, 2, 2, ac],
        [2, 0, 1, 1, hi],
        [5, 0, 1, 1, hi],
        [3, 1, 2, 1, hexAlpha(ac, 0.85)],
        [0, 1, 1, 1, outline],
        [7, 1, 1, 1, outline],
      ];
      break;
  }
  canvas.drawRects(rects, headX, headY);
}

function drawGlowingLaptop(
  canvas: PixelCanvas,
  skinHand: string,
  tick: number,
  t: number,
  outline: string
): void {
  canvas.drawRadialGlow(8, 13, 5.5, 3.5, "#6BF0FF", 0.3 + 0.16 * Math.sin(t * 6.5));
  const screen = tick % 3 === 0 ? "#BDFBFF" : "#70E6FA";
  const codeOffset = tick % 3;
  canvas.px(4, 11, 8, 4, outline);
  canvas.px(5, 12, 6, 2, screen);
  canvas.px(6, 12, 2 + codeOffset, 1, "rgba(255,255,255,0.95)");
  canvas.px(6, 13, 3 - (codeOffset % 2), 1, "#2473A6");
  canvas.px(3, 14, 10, 1, "#BDC7D9");
  canvas.px(3, tick % 2 === 0 ? 13 : 14, 1, 1, skinHand);
  canvas.px(12, tick % 2 === 1 ? 13 : 14, 1, 1, skinHand);
  if (tick % 6 < 3) {
    canvas.px(8 + (tick % 2 === 0 ? -1 : 0), 10 - (tick % 6), 1, 1, "#FFF07A");
  }
}

function drawQuestionBubble(canvas: PixelCanvas, tick: number, outline: string): void {
  const y0 = Math.floor(tick / 3) % 2 === 0 ? 0 : 1;
  const q = "#C75714";
  canvas.px(11, y0, 4, 1, outline);
  canvas.px(10, y0 + 1, 1, 3, outline);
  canvas.px(15, y0 + 1, 1, 3, outline);
  canvas.px(11, y0 + 4, 4, 1, outline);
  canvas.px(11, y0 + 1, 4, 3, "#FFF0AD");
  canvas.px(11, y0 + 5, 1, 1, outline);
  canvas.px(12, y0 + 1, 2, 1, q);
  canvas.px(13, y0 + 2, 1, 1, q);
  canvas.px(12, y0 + 3, 1, 1, q);
}

function drawSleepingZzz(canvas: PixelCanvas, t: number): void {
  for (const phase of [(t % 2.4) / 2.4, ((t + 1.2) % 2.4) / 2.4]) {
    const opacity = Math.sin(phase * Math.PI) * 0.95;
    if (opacity <= 0.08) continue;
    const zx = 11 + Math.round(phase * 2.0);
    const zy = 4 - Math.round(phase * 4.0);
    if (zy >= 0 && zx + 2 < 16) {
      const c = hexAlpha("#DBEDFF", opacity);
      canvas.px(zx, zy, 3, 1, c);
      canvas.px(zx + 1, zy + 1, 1, 1, c);
      canvas.px(zx, zy + 2, 3, 1, c);
    }
  }
}

function drawUnreadMessageBadge(
  canvas: PixelCanvas,
  tick: number,
  t: number,
  outline: string
): void {
  const y0 = Math.floor(tick / 3) % 2 === 0 ? 0 : 1;
  const coral = "#FF475C";
  canvas.drawRadialGlow(12.5, y0 + 2.5, 4, 4, coral, 0.28 + 0.18 * Math.sin(t * 5.0));
  canvas.px(11, y0, 4, 1, outline);
  canvas.px(10, y0 + 1, 1, 4, outline);
  canvas.px(15, y0 + 1, 1, 4, outline);
  canvas.px(11, y0 + 5, 4, 1, outline);
  canvas.px(11, y0 + 1, 4, 4, coral);
  canvas.px(10, y0 + 5, 1, 1, outline);
  canvas.px(12, y0 + 1, 2, 2, "#FFFFFF");
  canvas.px(12, y0 + 4, 2, 1, "#FFFFFF");
}

export function renderPixelBuddyFrame(
  ctx: CanvasRenderingContext2D,
  width: number,
  height: number,
  opts: {
    theme: AgentThemeId;
    avatar: PetAvatar;
    state: AgentState;
    hasUnread: boolean;
    t: number;
  }
): number {
  ctx.clearRect(0, 0, width, height);
  const { theme, avatar, state, hasUnread, t } = opts;
  const tick = Math.floor(t * 8.0);
  const swayX = state === "waiting" ? Math.sin(t * 3.0) * 2.2 : 0;
  const faceState: AgentState = state === "idle" && hasUnread ? "waiting" : state;

  const canvas = new PixelCanvas(ctx, width, height);
  const outline = "#1F1C26";
  const bodyDY =
    state === "working"
      ? tick % 4 < 2
        ? 0
        : -1
      : state === "waiting"
      ? tick % 12 === 0
        ? -1
        : 0
      : hasUnread
      ? tick % 10 === 0
        ? -1
        : 0
      : Math.floor(t * 0.85) % 2 === 0
      ? 1
      : 0;

  canvas.px(3, 15, 10, 1, "rgba(0,0,0,0.26)");

  let handColor: string;
  if (avatar.kind === "anime") {
    handColor = drawAnime(avatar.character, canvas, theme, faceState, bodyDY, tick, outline);
  } else {
    handColor = drawMinecraftFace(
      avatar.skinTone,
      avatar.hairstyle,
      theme,
      canvas,
      faceState,
      state,
      bodyDY,
      tick,
      outline
    );
  }

  if (state === "working") {
    drawGlowingLaptop(canvas, handColor, tick, t, outline);
  } else if (state === "waiting") {
    drawQuestionBubble(canvas, tick, outline);
  } else if (hasUnread) {
    drawUnreadMessageBadge(canvas, tick, t, outline);
  } else {
    drawSleepingZzz(canvas, t);
  }

  return swayX;
}
