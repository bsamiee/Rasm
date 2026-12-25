import { Function, Option, Predicate, Record, Struct } from 'effect';
import { Format } from '#/format';
import { Locale } from '#/locale';

// --- [TYPES] ---------------------------------------------------------------------------

type Text = string | ((values: never, format: Format) => string);
type Bound<T> = T extends (values: infer Values, format: Format) => string ? (values: Values) => string : string;
interface Binding extends Struct.Lambda {
    <T extends Text>(text: T): Bound<T>;
    readonly '~lambda.out': Bound<this['~lambda.in']>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const translate = <Table extends Record.ReadonlyRecord<string, Text>>(source: string, table: Table, translations: Record.ReadonlyRecord<string, NoInfer<Table>>) => {
    const bind = (texts: Table, locale: Intl.Locale) => {
        const format = Format.of(locale);
        return Struct.map(
            texts,
            Struct.lambda<Binding>((text) => (Predicate.isFunction(text) ? (values: never) => text(values, format) : text)),
        );
    };
    const written = new Intl.Locale(source);
    const held = new Map([[written, table], ...Record.toEntries(translations).map(([tag, texts]) => [new Intl.Locale(tag), texts] as const)]);
    const original = bind(table, written);
    const textsOf = Function.memoize((locale: Intl.Locale) =>
        Locale.match([locale], [...held.keys()]).pipe(
            Option.flatMapNullishOr((matched) => held.get(matched)),
            Option.match({ onNone: () => original, onSome: (texts) => bind(texts, locale) }),
        ),
    );
    return (locale?: Intl.Locale) => (locale === undefined ? original : textsOf(locale));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { translate };
