import { Array, Function, Option, Predicate, Record, Struct } from 'effect';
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

const translate = <Table extends Record.ReadonlyRecord<string, Text> & { readonly locale?: never }>(sourceTag: string, table: Table, translations: Record.ReadonlyRecord<string, NoInfer<Table>>) => {
    const bind = (texts: Table, locale: Intl.Locale, reader: Intl.Locale) => {
        const format = Format.of(reader);
        const bound = Struct.map(
            texts,
            Struct.lambda<Binding>((text) => (Predicate.isFunction(text) ? (values: never) => text(values, format) : text)),
        );
        return { ...bound, locale };
    };
    const source = new Intl.Locale(sourceTag);
    const textsByLocale = new Map([[source, table], ...Record.toEntries(translations).map(([tag, texts]) => [new Intl.Locale(tag), texts] as const)]);
    const original = bind(table, source, source);
    const textsFor = Function.memoize((readers: Intl.Locale | readonly Intl.Locale[]) =>
        Array.findFirst(Array.ensure(readers), (reader) =>
            Option.gen(function* () {
                const locale = yield* Locale.match([reader], [...textsByLocale.keys()]);
                return bind(yield* Option.fromUndefinedOr(textsByLocale.get(locale)), locale, reader);
            }),
        ).pipe(Option.getOrElse(() => original)),
    );
    return (readers?: Intl.Locale | readonly Intl.Locale[]) => (readers === undefined ? original : textsFor(readers));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { translate };
