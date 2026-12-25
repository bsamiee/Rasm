import { type Effect, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withDefault =
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(value: Effect.Effect<S['Type']>) =>
    (schema: S) =>
        schema.pipe(Schema.withDecodingDefaultTypeKey<S>(value), Schema.withConstructorDefault<Schema.withDecodingDefaultTypeKey<S>>(value));

// --- [EXPORTS] -------------------------------------------------------------------------

export { withDefault };
