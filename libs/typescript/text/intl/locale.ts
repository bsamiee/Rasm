import { Array, Effect, Function, type Option, Order, Schema, SchemaIssue, SchemaTransformation } from 'effect';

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
    static readonly directionOf = (locale: Intl.Locale): 'ltr' | 'rtl' => {
        const nativeDirection = 'getTextInfo' in Intl.Locale.prototype ? locale.getTextInfo().direction : undefined;
        return nativeDirection ?? (rightToLeftScripts.has(maximize(locale).script) ? 'rtl' : 'ltr');
    };

    static readonly firstDayOf = (locale: Intl.Locale): Intl.WeekInfo['firstDay'] => ('getWeekInfo' in Intl.Locale.prototype ? locale.getWeekInfo().firstDay : 1);

    static readonly match = (requested: Iterable<Intl.Locale>, available: readonly Intl.Locale[]): Option.Option<Intl.Locale> => Array.findFirst(requested, negotiate(available));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const maximize = Function.memoize((locale: Intl.Locale) => locale.maximize());

const matches: readonly ((preferred: Intl.Locale, candidate: Intl.Locale) => boolean)[] = [
    (preferred, candidate) => preferred.baseName === candidate.baseName,
    (preferred, candidate) => maximize(preferred).baseName === maximize(candidate).baseName,
    (preferred, candidate) => maximize(preferred).language === maximize(candidate).language && maximize(preferred).script === maximize(candidate).script,
    (preferred, candidate) => preferred.language === candidate.language,
];

const negotiate = Function.memoize((available: readonly Intl.Locale[]) => {
    const candidates = Array.sortWith(available, ({ region }) => region !== undefined, Order.Boolean);
    return (preferred: Intl.Locale) => Array.findFirst(matches, (match) => Array.findFirst(candidates, (locale) => match(preferred, locale)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Locale };
