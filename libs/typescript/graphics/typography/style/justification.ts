import { Effect, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const LineAlignment = Schema.Literals(['start', 'center', 'end', 'justified']);
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end']) },
    Justified: {
        last: LineAlignment.annotate({ description: 'Last line alignment, justified filling the measure' }).pipe(Schema.withConstructorDefault(Effect.succeed('start'))),
        single: LineAlignment.annotate({ description: 'Alignment of a justified line holding one word' }).pipe(Schema.withConstructorDefault(Effect.succeed('justified'))),
    },
});
const Spacing = Schema.Struct(
    Record.map({ word: 1, letter: 0, glyph: 1 }, (value) => {
        const range = Schema.Struct(Struct.Record(['min', 'desired', 'max'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value))))).check(Schema.makeFilter(({ min, desired, max }) => min <= desired && desired <= max, { expected: 'min <= desired <= max' }));
        return range.pipe(Schema.withConstructorDefault(Effect.sync(() => range.make({}))));
    }),
);
const Rank = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Alignment, LineAlignment, Rank, Spacing };
