import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Number, Option, Order, Schema, Struct } from 'effect';
import { Line } from '#/composition/line';
import { Paragraph } from '#/composition/paragraph';
import { ParagraphStyle } from '#/style/paragraph';
import { TextDirection } from '#/text/direction';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDES = { start: 0, center: 0.5, end: 1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Verse extends Schema.Class<Verse, { readonly brand: unique symbol }>('Verse')({
    width: Box.Extent,
    hemistichs: Schema.NonEmptyArray(Schema.Struct({ line: Line, row: Schema.Natural, indents: Schema.Struct(Struct.Record(['start', 'end'], Schema.Finite)) })),
}) {
    static readonly Setting = Schema.TaggedUnion({
        Columns: { gap: Box.Extent },
        Staggered: { indent: Box.Extent, sides: Schema.NonEmptyArray(Schema.Literals(Struct.keys(SIDES))).pipe(Schema.withConstructorDefault(Effect.succeed(['start', 'end'] as const))) },
    });
    static readonly of = (hemistichs: Array.NonEmptyReadonlyArray<Paragraph>, measure: number, settings: Array.NonEmptyReadonlyArray<typeof Verse.Setting.Type>) => {
        const widest = Array.max(
            Array.map(hemistichs, (hemistich) => hemistich.measure(Infinity).width),
            Order.Number,
        );
        const layouts = Array.map(
            settings,
            Verse.Setting.match({
                Columns: ({ gap }) => ({ across: 2, gap, sides: Array.of('center' as const), bound: (measure - gap) / 2 }),
                Staggered: ({ indent, sides }) => {
                    const fractions = Array.sort(Array.dedupe(Array.map(sides, (side) => SIDES[side])), Order.Number);
                    return { across: 1, gap: 0, sides, bound: Array.reduce(Array.window(fractions, 2), measure, (bound, [low, high]) => Math.min(bound, measure - indent / (high - low))) };
                },
            }),
        );
        const { across, gap, sides, bound } = Option.getOrElse(
            Array.findFirst(layouts, (layout) => widest <= layout.bound),
            () => Array.lastNonEmpty(layouts),
        );
        const width = Number.clamp(bound, { minimum: 0, maximum: widest });
        const direction = Array.headNonEmpty(hemistichs).bidi.base();
        const alignment = ParagraphStyle.fields.alignment.schema.cases.Justified.make({ last: 'justified' });
        return Verse.make({
            width,
            hemistichs: Array.map(hemistichs, (hemistich, index) => {
                const row = Math.floor(index / across);
                const held = Math.min(across, hemistichs.length - across * row);
                const inset = SIDES[Array.getUnsafe(sides, row % sides.length)] * (measure - held * width - (held - 1) * gap) + (index % across) * (width + gap);
                const [start, end] = TextDirection.toVisual(hemistich.bidi.base(), ...TextDirection.toVisual(direction, inset, measure - inset - width));
                const restyled = new Paragraph({ ...hemistich, style: ParagraphStyle.make({ ...hemistich.style, alignment, indent: { first: 0, start, end } }) });
                return { line: Array.headNonEmpty(restyled.lines([hemistich.source.length], measure)), row, indents: { start, end } };
            }),
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Verse };
