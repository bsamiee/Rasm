import { Effect, Schema, Struct } from 'effect';
import { Elongation } from '#/scripts/arabic/elongation';
import { MarkOffsets } from '#/scripts/arabic/marks';

// --- [MODELS] --------------------------------------------------------------------------

const ArabicStyle = {
    fields: {
        kashida: Elongation.pipe(Schema.withConstructorDefault(Effect.sync(() => Elongation.cases.None.make({})))),
        marks: MarkOffsets.pipe(Schema.withConstructorDefault(Effect.sync(() => MarkOffsets.make({})))),
    },
    partial: { kashida: Elongation, marks: Schema.Struct(Struct.map(MarkOffsets.fields, Schema.optionalKey)) },
    merge: (style: { readonly kashida: typeof Elongation.Type; readonly marks: typeof MarkOffsets.Type }, change: { readonly kashida?: typeof Elongation.Type; readonly marks?: Partial<typeof MarkOffsets.Type> }) => ({
        kashida: change.kashida ?? style.kashida,
        marks: { ...style.marks, ...change.marks },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ArabicStyle };
