import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Function } from 'effect';
import { DrawFuncs, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = Parameters<typeof Path.fromCommands>[0] extends Iterable<infer C> ? C : never;

// --- [SERVICES] ------------------------------------------------------------------------

class Pen extends DrawFuncs {
    static readonly #record = (commands: unknown, command: Command) => {
        if (Array.isArray(commands)) {
            commands.push(command);
        }
    };

    constructor() {
        super();
        this.setMoveToFunc((x, y, commands) => Pen.#record(commands, Path.Command.Move({ to: Point.of(x, y) })));
        this.setLineToFunc((x, y, commands) => Pen.#record(commands, Path.Command.Line({ to: Point.of(x, y) })));
        this.setQuadraticToFunc((cx, cy, x, y, commands) => Pen.#record(commands, Path.Command.Quad({ control: Point.of(cx, cy), to: Point.of(x, y) })));
        this.setCubicToFunc((c1x, c1y, c2x, c2y, x, y, commands) => Pen.#record(commands, Path.Command.Cubic({ control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) })));
        this.setClosePathFunc((commands) => Pen.#record(commands, Path.Command.Close()));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const PEN = new Pen();
const OUTLINES = Function.memoize((font: Font) => {
    const units = font.face.upem * 2 ** Math.ceil(-Math.log2(Path.Tolerance.binary32(font.face.upem)));
    const scaled = font.subFont();
    scaled.setScale(units, units);
    const glyphs = new Map<number, Path>();
    return (glyph: number) =>
        glyphs.getOrInsertComputed(glyph, () => {
            const commands: Command[] = [];
            scaled.drawGlyph(glyph, PEN, commands);
            return Path.fromCommands(commands).map(({ x, y }) => Point.of(x / units, y / units));
        });
});
const Outline = {
    glyph: ({ font }: Pick<Face, 'font'>, glyph: number): Path => OUTLINES(font)(glyph),
    text: (shaped: ShapedText, face: Pick<Face, 'font'>): Path =>
        Path.concat(...Array.mapAccum(shaped.glyphs, Point.zero, (pen, placed) => [Point.add(pen, Point.of(placed.xAdvance, placed.yAdvance)), Outline.glyph(face, placed.glyph).map(({ x, y }) => Point.of(pen.x + placed.xOffset + x * shaped.size * placed.scale, pen.y + placed.yOffset + y * shaped.size))])[1]),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Outline };
