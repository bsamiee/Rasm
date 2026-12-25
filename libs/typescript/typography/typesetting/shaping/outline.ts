import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Function, MutableHashMap, Option, Record } from 'effect';
import type { SvgPathCommand } from 'harfbuzzjs';
import type { Font } from 'harfbuzzjs/font';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [OPERATIONS] ----------------------------------------------------------------------

const COMMANDS: Record.ReadonlyRecord<string, (values: SvgPathCommand['values']) => ReturnType<(typeof Path.Command)['Move' | 'Line' | 'Quadratic' | 'Cubic' | 'Close']>> = {
    M: (values) => Path.Command.Move({ to: Point.fromTuple(values) }),
    L: (values) => Path.Command.Line({ to: Point.fromTuple(values) }),
    Q: (values) => Path.Command.Quadratic({ control: Point.fromTuple(values), to: Point.fromTuple(values.slice(2)) }),
    C: (values) => Path.Command.Cubic({ control1: Point.fromTuple(values), control2: Point.fromTuple(values.slice(2)), to: Point.fromTuple(values.slice(4)) }),
    Z: () => Path.Command.Close(),
};
const outlines = Function.memoize((font: Font) => {
    const units = font.face.upem * 2 ** Math.ceil(-Math.log2(Path.Tolerance.binary32(font.face.upem)));
    const scaled = font.subFont();
    scaled.setScale(units, units);
    const glyphs = MutableHashMap.empty<number, Path>();
    return (glyph: number) =>
        MutableHashMap.get(glyphs, glyph).pipe(
            Option.getOrElse(() => {
                const path = Path.fromCommands(Array.getSomes(scaled.glyphToJson(glyph).map(({ type, values }) => Option.map(Record.get(COMMANDS, type), (command) => command(values))))).map(({ x, y }) => Point.of(x / units, y / units));
                MutableHashMap.set(glyphs, glyph, path);
                return path;
            }),
        );
});
const Outline = {
    glyph: ({ font }: Pick<Face, 'font'>, glyph: number): Path => outlines(font)(glyph),
    text: (glyphs: ReturnType<ShapedText['placed']>, size: number, face: Pick<Face, 'font'>): Path =>
        Path.make({ contours: glyphs.flatMap((placed) => Outline.glyph(face, placed.glyph).map(({ x, y }) => Point.of(placed.pen.x + placed.xOffset + x * size * placed.scale.x, placed.pen.y + placed.yOffset + y * size * placed.scale.y)).contours) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Outline };
