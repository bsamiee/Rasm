import { Array, Effect, type Option, Order, Schema, SchemaIssue, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Locale extends Schema.Opaque<Locale>()(
    Schema.instanceOf(Intl.Locale, {
        expected: Intl.Locale.name,
        toCodecJson: () =>
            Schema.link<Intl.Locale>()(Schema.String, SchemaTransformation.transformEffect({ decode: (tag, options) => Effect.try({ try: () => new Intl.Locale(tag), catch: () => new SchemaIssue.InvalidValue({ expected: Intl.Locale.name }, tag, options) }), encode: (locale) => Effect.succeed(locale.toString()) })),
    }),
) {
    static readonly match = (requested: Iterable<Intl.Locale>, available: readonly Intl.Locale[]): Option.Option<Intl.Locale> => {
        const held = Array.sortWith(available, ({ region }) => region !== undefined, Order.Boolean);
        return Array.findFirst(requested, (wanted) => Array.findFirst(likenesses, (likeness) => Array.findFirst(held, (locale) => likeness(locale) === likeness(wanted))));
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const likenesses: readonly ((locale: Intl.Locale) => string)[] = [
    ({ baseName }) => baseName,
    (locale) => locale.maximize().baseName,
    (locale) => {
        const { language, script } = locale.maximize();
        return `${language}-${script}`;
    },
    ({ language }) => language,
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { Locale };
