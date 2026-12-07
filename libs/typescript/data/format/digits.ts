import { Array, Function, Option, pipe, Record, Schema, SchemaGetter, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECIMAL = /\p{Nd}/gu;

// --- [MODELS] --------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({
    system: Schema.String,
    table: Schema.Array(Schema.String.check(Schema.isPattern(/^\p{Nd}$/u))).check(Schema.isBetweenLength(10, 10)),
}) {
    // --- [LOOKUP]

    static readonly #tables = Function.memoize((intl: typeof Intl) => {
        const decode = Schema.decodeResult(Digits);
        const bySystem = pipe(
            intl.supportedValuesOf('numberingSystem'),
            Record.fromIterableWith((system) => [system, Array.makeBy(10, new intl.NumberFormat(undefined, { numberingSystem: system }).format)]),
            Record.filterMap((table, system) => decode({ system, table })),
        );
        return { bySystem, values: new Map(Record.values(bySystem).flatMap(({ table }) => table.map((digit, value) => [digit, value] as const))) };
    });
    static readonly of = (system: string): Option.Option<Digits> => Record.get(Digits.#tables(Intl).bySystem, system);

    // --- [REWRITE]

    static readonly #latin = Digits.make({ system: 'latn', table: Array.makeBy(10, String) });
    static readonly fold = (text: string): string => Digits.#latin.format(text);

    format(text: string): string {
        return text.replaceAll(DECIMAL, (digit) => UndefinedOr.match(Digits.#tables(Intl).values.get(digit), { onUndefined: () => digit, onDefined: (value) => Array.getUnsafe(this.table, value) }));
    }

    // --- [SCHEMAS]

    static readonly System = Schema.suspend(() => Schema.Literals(Record.keys(Digits.#tables(Intl).bySystem)).pipe(Schema.decodeTo(Schema.instanceOf(Digits), { decode: SchemaGetter.transformOptional(Option.flatMap(Digits.of)), encode: SchemaGetter.transform((digits) => digits.system) })));
    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+-]?\p{Nd}+\s*$/u)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
