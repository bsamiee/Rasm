import { Array, Function, Option, Predicate, Record, Struct } from 'effect';
import { Format } from '#/format';
import { Locale } from '#/locale';

// --- [TYPES] ---------------------------------------------------------------------------

type Text = string | ((values: never, format: Format) => string);
type LocalizedText<T> = T extends (values: infer Values, format: Format) => string ? (values: Values) => string : string;

interface LocalizeText extends Struct.Lambda {
    <T extends Text>(text: T): LocalizedText<T>;
    readonly '~lambda.out': LocalizedText<this['~lambda.in']>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const translate = <Table extends Record.ReadonlyRecord<string, Text> & { readonly locale?: never }>(sourceTag: string, table: Table, translations: Record.ReadonlyRecord<string, NoInfer<Table>>) => {
    const localize = (texts: Table, locale: Intl.Locale, formatLocale: Intl.Locale) => {
        const format = Format.of(formatLocale);
        const localizedTexts = Struct.map(
            texts,
            Struct.lambda<LocalizeText>((text) => (Predicate.isFunction(text) ? (values: never) => text(values, format) : text)),
        );
        return { ...localizedTexts, locale };
    };
    const source = new Intl.Locale(sourceTag);
    const textsByLocale = new Map([[source, table], ...Record.toEntries(translations).map(([tag, texts]) => [new Intl.Locale(tag), texts] as const)]);
    const available = [...textsByLocale.keys()];
    const sourceTexts = localize(table, source, source);
    const textsFor = Function.memoize((preferredLocales: Intl.Locale | readonly Intl.Locale[]) =>
        Array.findFirst(Array.ensure(preferredLocales), (preferred) =>
            Option.gen(function* () {
                const locale = yield* Locale.match([preferred], available);
                return localize(yield* Option.fromUndefinedOr(textsByLocale.get(locale)), locale, preferred);
            }),
        ).pipe(Option.getOrElse(() => sourceTexts)),
    );
    return (preferredLocales?: Intl.Locale | readonly Intl.Locale[]) => (preferredLocales === undefined ? sourceTexts : textsFor(preferredLocales));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { translate };
