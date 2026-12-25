import { Effect, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const defaultField = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: NoInfer<S['Encoded'] & S['~type.make.in']>) => {
    const fallback = Effect.succeed(value);
    return schema.pipe(Schema.withDecodingDefaultKey(fallback), Schema.withConstructorDefault(fallback));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defaultField };
