import { Array, Data, Function, Number, Option, Record, Result, Struct } from 'effect';
import type { Font, MathGlyphPart, MathGlyphVariant } from 'harfbuzzjs';
import { Direction, MathConstant, MathKernCorner } from 'harfbuzzjs/constants';
import type { Face } from '#/font/face';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = {
    horizontal: {
        direction: Direction.LTR,
        extent(font: Font, glyph: number) {
            return { start: 0, size: font.glyphHAdvance(glyph) };
        },
    },
    vertical: {
        direction: Direction.TTB,
        extent(font: Font, glyph: number) {
            return Option.match(Option.fromUndefinedOr(font.glyphExtents(glyph)), { onNone: () => ({ start: 0, size: 0 }), onSome: ({ yBearing, height }) => ({ start: yBearing + height, size: -height }) });
        },
    },
} as const satisfies Record.ReadonlyRecord<string, { readonly direction: Direction; extent(font: Font, glyph: number): { readonly start: number; readonly size: number } }>;

// --- [MODELS] --------------------------------------------------------------------------

class MathTable extends Data.Class<{ readonly face: Face; readonly constants: Record.ReadonlyRecord<keyof typeof MathConstant, number> }> {
    static readonly of = (face: Face) => Option.liftPredicate(face, ({ font }) => font.face.hasMath()).pipe(Option.map((math) => new MathTable({ face: math, constants: Record.map(MathConstant, (constant, name) => math.font.mathConstant(constant) / (name.includes('PERCENT') ? 1 : math.unitsPerEm)) })));

    italicCorrection(glyph: number) {
        return this.face.em(this.face.font.mathItalicsCorrection(glyph));
    }
    topAccent(glyph: number) {
        return this.face.em(this.face.font.mathTopAccentAttachment(glyph));
    }
    kern(glyph: number, corner: keyof typeof MathKernCorner, height: number) {
        return this.face.em(this.face.font.mathKerning(glyph, MathKernCorner[corner], Math.round(height * this.face.unitsPerEm)));
    }
    stretch(glyph: number, axis: keyof typeof AXES, size: number) {
        const { face } = this;
        const target = size * face.unitsPerEm;
        const single = ({ glyph: variant, advance }: MathGlyphVariant) => ({ glyphs: [{ glyph: variant, offset: 0 }], advance: face.em(advance), italicCorrection: this.italicCorrection(variant) });
        const candidates = Array.prepend(face.font.mathVariants(glyph, AXES[axis].direction), { glyph, advance: AXES[axis].extent(face.font, glyph).size });
        return Array.findFirst(candidates, ({ advance }) => advance >= target).pipe(
            Option.map(single),
            Option.orElse(() => this.#assemble(glyph, axis, target)),
            Option.getOrElse(() => single(Array.lastNonEmpty(candidates))),
        );
    }
    #assemble(glyph: number, axis: keyof typeof AXES, target: number) {
        const { face } = this;
        const overlap = face.font.mathMinConnectorOverlap(AXES[axis].direction);
        const { italicsCorrection, parts } = face.font.mathAssembly(glyph, AXES[axis].direction);
        const [extenders, fixed] = Array.partition(parts, (part) => (part.extender ? Result.succeed(part) : Result.fail(part)));
        return Option.liftPredicate(fullAdvance(extenders) - overlap * extenders.length, Number.isGreaterThan(0)).pipe(
            Option.map((growth) => Math.max(0, Math.ceil((target - fullAdvance(fixed) + overlap * (fixed.length - 1)) / growth))),
            Option.map((repeats) => parts.flatMap((part) => globalThis.Array.from({ length: part.extender ? repeats : 1 }, Function.constant(part)))),
            Option.map((placed) => ({ placed, meeting: Array.window(placed, 2).map(([before, after]) => Math.min(before.endConnectorLength, after.startConnectorLength)) })),
            Option.filter(({ placed, meeting }) => Array.isReadonlyArrayNonEmpty(placed) && meeting.every(Number.isGreaterThanOrEqualTo(overlap))),
            Option.map(({ placed, meeting }) => {
                const solved = Array.match(meeting, { onEmpty: () => overlap, onNonEmpty: (lengths) => Math.min((fullAdvance(placed) - target) / lengths.length, ...lengths) });
                return {
                    glyphs: Array.mapAccum(placed, 0, (edge, part) => [edge + part.fullAdvance - solved, { glyph: part.glyph, offset: face.em(edge - AXES[axis].extent(face.font, part.glyph).start) }] as const)[1],
                    advance: face.em(fullAdvance(placed) - solved * meeting.length),
                    italicCorrection: face.em(italicsCorrection),
                };
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fullAdvance = (parts: readonly MathGlyphPart[]) => Number.sumAll(parts.map(Struct.get('fullAdvance')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MathTable };
