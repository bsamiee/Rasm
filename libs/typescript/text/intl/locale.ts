import { Array, Effect, type Option, Order, Schema, SchemaIssue, SchemaTransformation } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const rightToLeftScripts: ReadonlySet<string | undefined> = new Set([
    'Adlm',
    'Arab',
    'Armi',
    'Avst',
    'Chrs',
    'Cprt',
    'Elym',
    'Gara',
    'Hatr',
    'Hebr',
    'Hung',
    'Khar',
    'Lydi',
    'Mand',
    'Mani',
    'Mend',
    'Merc',
    'Mero',
    'Narb',
    'Nbat',
    'Nkoo',
    'Orkh',
    'Ougr',
    'Palm',
    'Phli',
    'Phlp',
    'Phnx',
    'Prti',
    'Rohg',
    'Samr',
    'Sarb',
    'Sidt',
    'Sogd',
    'Sogo',
    'Syrc',
    'Thaa',
    'Yezi',
]);

// --- [TYPES] ---------------------------------------------------------------------------

class Locale extends Schema.Opaque<Locale>()(
    Schema.instanceOf(Intl.Locale, {
        expected: Intl.Locale.name,
        toCodecJson: () =>
            Schema.link<Intl.Locale>()(Schema.String, SchemaTransformation.transformEffect({ decode: (tag, options) => Effect.try({ try: () => new Intl.Locale(tag), catch: () => new SchemaIssue.InvalidValue({ expected: Intl.Locale.name }, tag, options) }), encode: (locale) => Effect.succeed(locale.toString()) })),
    }),
) {
    static readonly match = (requested: Iterable<Intl.Locale>, available: readonly Intl.Locale[]): Option.Option<Intl.Locale> => {
        const regionlessFirst = Array.sortWith(available, ({ region }) => region !== undefined, Order.Boolean);
        return Array.findFirst(requested, (preferred) => Array.findFirst(matchKeys, (matchKey) => Array.findFirst(regionlessFirst, (locale) => matchKey(locale) === matchKey(preferred))));
    };

    static readonly firstDayOf = (locale: Intl.Locale): Intl.WeekInfo['firstDay'] => ('getWeekInfo' in Intl.Locale.prototype ? locale.getWeekInfo().firstDay : 1);

    static readonly directionOf = (locale: Intl.Locale): 'ltr' | 'rtl' => {
        const nativeDirection = 'getTextInfo' in Intl.Locale.prototype ? locale.getTextInfo().direction : undefined;
        return nativeDirection ?? (rightToLeftScripts.has(locale.maximize().script) ? 'rtl' : 'ltr');
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchKeys: readonly ((locale: Intl.Locale) => string)[] = [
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
