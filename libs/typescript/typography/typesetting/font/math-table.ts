import { Direction } from '@rasm/harfbuzz/buffer';
import { MathConstant, MathKern } from '@rasm/harfbuzz/types';
import { Array, Data, Function, Number, Option, Order, Record, Result, Struct } from 'effect';
import type { FontInstance } from '#/font/instance';

// --- [VALUES] --------------------------------------------------------------------------

const BLANK = { xBearing: 0, yBearing: 0, width: 0, height: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

class MathTable extends Data.Class<{ readonly font: FontInstance; readonly constants: Record.ReadonlyRecord<keyof typeof MathConstant, number> }> {
    static readonly of = (font: FontInstance) =>
        Option.liftPredicate(font, ({ face }) => face.handle.hasMath()).pipe(
            Option.map((math) => {
                const constants = Record.map(MathConstant, (constant) => math.font.mathConstant(constant));
                return new MathTable({
                    font: math,
                    constants: {
                        ...Record.map(constants, (units) => math.fromPosition(units)),
                        SCRIPT_PERCENT_SCALE_DOWN: constants.SCRIPT_PERCENT_SCALE_DOWN / 100 || 0.71,
                        SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: constants.SCRIPT_SCRIPT_PERCENT_SCALE_DOWN / 100 || 0.5041,
                        RADICAL_DEGREE_BOTTOM_RAISE_PERCENT: constants.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT / 100,
                    },
                });
            }),
        );

    italicCorrection(glyph: number) {
        return this.font.fromPosition(this.font.font.mathItalicsCorrection(glyph));
    }

    topAccent(glyph: number) {
        return this.font.fromPosition(this.font.font.mathTopAccentAttachment(glyph));
    }

    kern(glyph: number, corner: keyof typeof MathKern, height: number) {
        return this.font.fromPosition(this.font.font.mathKerning(glyph, MathKern[corner], Number.clamp(Math.floor(this.font.toPosition(height)), { minimum: -(2 ** 31), maximum: 2 ** 31 - 1 })));
    }

    stretch(glyph: number, axis: 'horizontal' | 'vertical', size: number) {
        const { font } = this;
        const direction = { horizontal: Direction.LTR, vertical: Direction.BTT }[axis];
        const target = font.toPosition(size);
        const ink = (glyphId: number) => font.font.glyphExtents(glyphId) ?? BLANK;
        const measureGlyphs = (glyphs: Array.NonEmptyReadonlyArray<{ readonly glyph: number; readonly offset: number }>, extent: number, italicCorrection: number) => {
            const boxes = Array.map(glyphs, ({ glyph: glyphId, offset }) => {
                const { yBearing, height } = ink(glyphId);
                const top = { horizontal: 0, vertical: offset }[axis] + yBearing;
                return { top, bottom: -top - height, width: font.font.glyphHAdvance(glyphId) };
            });
            const widest = Record.map({ width: 'width', ascent: 'top', descent: 'bottom' } as const, (key) => font.fromPosition(Array.max(Array.map(boxes, Struct.get(key)), Order.Number)));
            return { glyphs: glyphs.map((part) => ({ glyph: part.glyph, offset: font.fromPosition(part.offset) })), advance: { horizontal: font.fromPosition(extent), vertical: widest.width }[axis], ascent: widest.ascent, descent: widest.descent, italicCorrection: font.fromPosition(italicCorrection) };
        };
        const single = (glyphId: number) => measureGlyphs([{ glyph: glyphId, offset: 0 }], font.font.glyphHAdvance(glyphId), font.font.mathItalicsCorrection(glyphId));
        const base = { horizontal: font.font.glyphHAdvance(glyph), vertical: -ink(glyph).height }[axis];
        const candidates = Array.prepend(font.font.mathVariants(glyph, direction), { glyph, advance: base });
        return Array.findFirst(candidates, ({ advance }) => advance >= target).pipe(
            Option.map((variant) => single(variant.glyph)),
            Option.orElse(() =>
                Option.gen(function* () {
                    const least = font.font.mathMinConnectorOverlap(direction);
                    const { italicsCorrection, parts } = font.font.mathAssembly(glyph, direction);
                    const [extenders, fixed] = Array.partition(parts, ({ extender, fullAdvance }) => (extender ? Result.succeed(fullAdvance) : Result.fail(fullAdvance)));
                    const growth = yield* Option.liftPredicate(Number.sumAll(extenders) - least * extenders.length, Number.isGreaterThan(0));
                    const connectors = parts.flatMap((part, index) => [...(part.extender || index > 0 ? [part.startConnectorLength] : []), ...(part.extender || index < parts.length - 1 ? [part.endConnectorLength] : [])]);
                    const joint = yield* Option.liftPredicate(Number.ReducerMin.combineAll(connectors), Number.isGreaterThanOrEqualTo(least));
                    const repeats = Number.clamp(Math.ceil((target - Number.sumAll(fixed) + least * (fixed.length - 1)) / growth), { minimum: 0, maximum: Math.floor((2 ** 15 - fixed.length) / extenders.length) });
                    const sequence = yield* Option.liftPredicate(
                        parts.flatMap((part) => globalThis.Array.from({ length: part.extender ? repeats : 1 }, Function.constant(part))),
                        Array.isArrayNonEmpty,
                    );
                    const full = Number.sumAll(fixed) + repeats * Number.sumAll(extenders);
                    const overlap = Number.clamp((full - target) / Math.max(1, sequence.length - 1), { minimum: least, maximum: joint });
                    const [, glyphs] = Array.mapAccum(sequence, 0, (edge, part) => {
                        const { yBearing, height } = ink(part.glyph);
                        return [edge + part.fullAdvance - overlap, { glyph: part.glyph, offset: edge - { horizontal: 0, vertical: yBearing + height }[axis] }] as const;
                    });
                    return measureGlyphs(glyphs, full - overlap * (sequence.length - 1), italicsCorrection);
                }),
            ),
            Option.getOrElse(() => single(Array.lastNonEmpty(candidates).glyph)),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MathTable };
