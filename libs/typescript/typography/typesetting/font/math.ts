import { Array, Data, Function, Number, Option, Order, Record, Result, Struct } from 'effect';
import type { GlyphExtents } from 'harfbuzzjs';
import { Direction } from 'harfbuzzjs/engine/buffer';
import { MathConstant, MathKernCorner } from 'harfbuzzjs/font';
import type { Face } from '#/font/face';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = {
    horizontal: { direction: Direction.LTR, reach: ({ advance }) => advance, start: Function.constant(0), lift: Function.constant(0), advance: ({ size }) => size },
    vertical: { direction: Direction.BTT, reach: ({ ink }) => -ink.height, start: ({ yBearing, height }) => yBearing + height, lift: Function.identity, advance: ({ widest }) => widest },
} as const satisfies Record.ReadonlyRecord<string, { readonly direction: Direction; reach(base: { readonly ink: GlyphExtents; readonly advance: number }): number; start(ink: GlyphExtents): number; lift(offset: number): number; advance(extent: Record<'size' | 'widest', number>): number }>;

// --- [TYPES] ---------------------------------------------------------------------------

class MathTable extends Data.Class<{ readonly face: Face; readonly constants: Record.ReadonlyRecord<keyof typeof MathConstant, number> }> {
    static readonly of = (face: Face) =>
        Option.liftPredicate(face, ({ font }) => font.face.hasMath()).pipe(
            Option.map((math) => {
                const stated = Record.map(MathConstant, (constant) => math.font.mathConstant(constant));
                return new MathTable({
                    face: math,
                    constants: {
                        ...Record.map(stated, (units) => units / math.unitsPerEm),
                        SCRIPT_PERCENT_SCALE_DOWN: stated.SCRIPT_PERCENT_SCALE_DOWN / 100 || 0.71,
                        SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: stated.SCRIPT_SCRIPT_PERCENT_SCALE_DOWN / 100 || 0.5041,
                        RADICAL_DEGREE_BOTTOM_RAISE_PERCENT: stated.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT / 100,
                    },
                });
            }),
        );

    italicCorrection(glyph: number) {
        return this.face.em(this.face.font.mathItalicsCorrection(glyph));
    }
    topAccent(glyph: number) {
        return this.face.em(this.face.font.mathTopAccentAttachment(glyph));
    }
    kern(glyph: number, corner: keyof typeof MathKernCorner, height: number) {
        return this.face.em(this.face.font.mathKerning(glyph, MathKernCorner[corner], Number.clamp(Math.floor(height * this.face.unitsPerEm), { minimum: -(2 ** 31), maximum: 2 ** 31 - 1 })));
    }
    stretch(glyph: number, axis: keyof typeof AXES, size: number) {
        const { face } = this;
        const { direction, reach, start, lift, advance } = AXES[axis];
        const target = size * face.unitsPerEm;
        const ink = (held: number): GlyphExtents => face.font.glyphExtents(held) ?? { xBearing: 0, yBearing: 0, width: 0, height: 0 };
        const stretched = (glyphs: Array.NonEmptyReadonlyArray<{ readonly glyph: number; readonly offset: number }>, extent: number, italicCorrection: number) => {
            const boxes = Array.map(glyphs, ({ glyph: held, offset }) => {
                const { yBearing, height } = ink(held);
                return { top: lift(offset) + yBearing, bottom: lift(offset) + yBearing + height, width: face.font.glyphHAdvance(held) };
            });
            return {
                glyphs: glyphs.map((placed) => ({ glyph: placed.glyph, offset: face.em(placed.offset) })),
                advance: face.em(advance({ size: extent, widest: Array.max(Array.map(boxes, Struct.get('width')), Order.Number) })),
                ascent: face.em(Array.max(Array.map(boxes, Struct.get('top')), Order.Number)),
                descent: face.em(Number.subtract(0, Array.min(Array.map(boxes, Struct.get('bottom')), Order.Number))),
                italicCorrection: face.em(italicCorrection),
            };
        };
        const single = (held: number) => stretched([{ glyph: held, offset: 0 }], face.font.glyphHAdvance(held), face.font.mathItalicsCorrection(held));
        const candidates = Array.prepend(face.font.mathVariants(glyph, direction), { glyph, advance: reach({ ink: ink(glyph), advance: face.font.glyphHAdvance(glyph) }) });
        return Array.findFirst(candidates, ({ advance: measure }) => measure >= target).pipe(
            Option.map(({ glyph: held }) => single(held)),
            Option.orElse(() =>
                Option.gen(function* () {
                    const least = face.font.mathMinConnectorOverlap(direction);
                    const { italicsCorrection, parts } = face.font.mathAssembly(glyph, direction);
                    const [extenders, fixed] = Array.partition(parts, ({ extender, fullAdvance }) => (extender ? Result.succeed(fullAdvance) : Result.fail(fullAdvance)));
                    const growth = yield* Option.liftPredicate(Number.sumAll(extenders) - least * extenders.length, Number.isGreaterThan(0));
                    const connectors = parts.flatMap((part, index) => [...(part.extender || index > 0 ? [part.startConnectorLength] : []), ...(part.extender || index < parts.length - 1 ? [part.endConnectorLength] : [])]);
                    const joint = yield* Option.liftPredicate(connectors, Array.isArrayNonEmpty).pipe(Option.map(Array.min(Order.Number)), Option.filter(Number.isGreaterThanOrEqualTo(least)));
                    const repeats = Number.clamp(Math.ceil((target - Number.sumAll(fixed) + least * (fixed.length - 1)) / growth), { minimum: 0, maximum: Math.floor((2 ** 15 - fixed.length) / extenders.length) });
                    const sequence = parts.flatMap((part) => globalThis.Array.from({ length: part.extender ? repeats : 1 }, Function.constant(part)));
                    const placed = yield* Option.liftPredicate(sequence, Array.isArrayNonEmpty);
                    const full = Number.sumAll(fixed) + repeats * Number.sumAll(extenders);
                    const overlap = Number.clamp((full - target) / Math.max(1, placed.length - 1), { minimum: least, maximum: joint });
                    const [, glyphs] = Array.mapAccum(placed, 0, (edge, part) => [edge + part.fullAdvance - overlap, { glyph: part.glyph, offset: edge - start(ink(part.glyph)) }] as const);
                    return stretched(glyphs, full - overlap * (placed.length - 1), italicsCorrection);
                }),
            ),
            Option.getOrElse(() => single(Array.lastNonEmpty(candidates).glyph)),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MathTable };
