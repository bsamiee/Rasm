import { Array, Effect, flow, Order, Schema, Struct } from 'effect';
import { Line } from '#/composition/line';
import { TextStyle } from '#/text/style';

// --- [MODELS] --------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
class Verse extends Schema.Class<Verse, { readonly brand: unique symbol }>('Verse')({
    width: Schema.Finite,
    hemistichs: Schema.NonEmptyArray(Schema.Struct({ line: Line, row: Schema.Int, indents: Schema.Struct(Struct.Record(['start', 'end'], Schema.Finite)) })),
}) {
    static readonly Setting = Schema.TaggedUnion({
        Columns: { gap: Length },
        Staggered: { indent: Length, sides: Schema.NonEmptyArray(Schema.Literals(['start', 'center', 'end'])).pipe(Schema.withConstructorDefault(Effect.succeed(['start', 'end'] as const))) },
    });
    static readonly of = (hemistichs: Array.NonEmptyReadonlyArray<Parameters<typeof Line.of>[0]>, measure: number) => {
        const widest = Array.max(Array.map(hemistichs, Line.natural), Order.Number);
        const alignment = TextStyle.fields.alignment.schema.cases.Justified.make({});
        const justified = Array.map(hemistichs, (runs) => Array.map(runs, (run) => ({ ...run, settings: TextStyle.make({ ...run.settings, alignment }) })));
        return flow(
            Verse.Setting.match({
                Columns: ({ gap }) => {
                    const fitted = Math.min(widest, (measure - gap) / 2);
                    const margin = (measure - 2 * fitted - gap) / 2;
                    return { width: fitted, at: (index: number) => ({ row: Math.floor(index / 2), indents: index % 2 === 0 ? { start: margin, end: measure - margin - fitted } : { start: margin + fitted + gap, end: margin } }) };
                },
                Staggered: ({ indent, sides }) => {
                    const fitted = Math.min(widest, measure - (sides.every((side) => side === 'center') ? 0 : indent));
                    const far = measure - fitted - indent;
                    const indents = { start: { start: indent, end: far }, center: { start: (measure - fitted) / 2, end: (measure - fitted) / 2 }, end: { start: far, end: indent } };
                    return { width: fitted, at: (index: number) => ({ row: index, indents: indents[Array.getUnsafe(sides, index % sides.length)] }) };
                },
            }),
            ({ width, at }) => Verse.make({ width, hemistichs: Array.map(justified, (runs, index) => ({ line: Line.of(runs, width), ...at(index) })) }),
        );
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Verse };
