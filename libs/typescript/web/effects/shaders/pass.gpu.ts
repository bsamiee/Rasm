import { Effect, Schema, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Pass = Schema.Struct({
    fragment: Schema.String,
    scale: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    resolution: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    steps: Schema.Union([Schema.Finite, Schema.Literal('halving')]).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    rate: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    initial: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).pipe(Schema.withConstructorDefault(Effect.succeed(Tuple.make(0, 0, 0, 0)))),
    hasMipmaps: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pass };
