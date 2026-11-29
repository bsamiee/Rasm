import { Effect, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const LineAlignment = Schema.Literals(['start', 'center', 'end', 'justified']).annotate({ description: 'Line alignment, justified filling the measure' });
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end']) },
    Justified: {
        last: LineAlignment.annotate({ description: 'Last line alignment, justified forcing it to the measure' }).pipe(Schema.withConstructorDefault(Effect.succeed('start'))),
        single: LineAlignment.annotate({ description: 'Alignment of a justified line holding one word' }).pipe(Schema.withConstructorDefault(Effect.succeed('justified'))),
    },
}).annotate({ description: 'Paragraph alignment, Justified filling every line but the last' });
const Spacing = Schema.Struct(
    Record.map(
        {
            word: { value: 1, description: 'Ratios of space advance' },
            letter: { value: 0, description: 'Ratios of space advance added between letters' },
            glyph: { value: 1, description: 'Ratios of glyph width, a wdth instance where the face varies it' },
        },
        ({ value, description }) => {
            const range = Schema.Struct(Struct.Record(['min', 'desired', 'max'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value)))))
                .check(Schema.makeFilter(({ min, desired, max }) => min <= desired && desired <= max, { description: 'min <= desired <= max' }))
                .annotate({ description });
            return range.pipe(Schema.withConstructorDefault(Effect.sync(() => range.make({}))));
        },
    ),
);
const Rank = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Alignment, LineAlignment, Rank, Spacing };
