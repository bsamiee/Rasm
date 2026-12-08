import { Effect, Schema, SchemaIssue, SchemaTransformation } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Locale = Schema.instanceOf(Intl.Locale, {
    expected: Intl.Locale.name,
    toCodecJson: () =>
        Schema.link<Intl.Locale>()(
            Schema.String,
            SchemaTransformation.transformEffect({
                decode: (tag, options) => Effect.try({ try: () => new Intl.Locale(tag), catch: () => new SchemaIssue.InvalidValue({ expected: Intl.Locale.name }, tag, options) }),
                encode: (locale) => Effect.succeed(locale.toString()),
            }),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Locale };
