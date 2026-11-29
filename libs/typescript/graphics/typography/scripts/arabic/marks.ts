import { Array, Effect, Option, Schema, Struct } from 'effect';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [MODELS] --------------------------------------------------------------------------

const MarkOffsets = Schema.Struct(Struct.Record(['x', 'y'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Diacritic mark offset in em, x right and y away from the base, below-base marks moving down' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const offsetMarks = (glyphs: ShapedText['glyphs'], { marks }: { readonly marks: typeof MarkOffsets.Type }): ShapedText['glyphs'] => {
    const bases = glyphs.filter((glyph) => glyph.class !== 'MARK').toSorted((left, right) => right.cluster - left.cluster);
    const center = ({ yOffset, extents }: Pick<ShapedText['glyphs'][number], 'yOffset' | 'extents'>) => Option.map(extents, ({ yBearing, height }) => yOffset + yBearing + height / 2);
    const below = (glyph: ShapedText['glyphs'][number]) => Option.exists(Option.all([center(glyph), Array.findFirst(bases, ({ cluster }) => cluster <= glyph.cluster).pipe(Option.flatMap(center))]), ([own, base]) => own < base);
    return glyphs.map((glyph) => (glyph.class === 'MARK' ? { ...glyph, xOffset: glyph.xOffset + marks.x, yOffset: glyph.yOffset + (below(glyph) ? -marks.y : marks.y) } : glyph));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { MarkOffsets, offsetMarks };
