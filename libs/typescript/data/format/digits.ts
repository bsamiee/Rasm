import { Array, Option, pipe, Record, Schema, SchemaGetter, Tuple, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({
    system: Schema.String,
    table: Schema.Array(Schema.String.check(Schema.isPattern(/^\p{Nd}$/u))).check(Schema.isBetweenLength(10, 10)),
}) {
    // --- [LOOKUP]

    static readonly #bySystem = pipe(
        Intl.supportedValuesOf('numberingSystem'),
        Record.fromIterableWith((system) => [system, Array.makeBy(10, new Intl.NumberFormat(undefined, { numberingSystem: system }).format)]),
        Record.filterMap((table, system) => Schema.decodeResult(Digits)({ system, table })),
    );
    static readonly #values = new Map(Record.values(Digits.#bySystem).flatMap(({ table }) => table.map((digit, value) => Tuple.make(digit, value))));
    static readonly of = (system: string): Option.Option<Digits> => Record.get(Digits.#bySystem, system);

    // --- [REWRITE]

    static readonly #latin = Digits.make({ system: 'latn', table: Array.makeBy(10, String) });
    static readonly fold = (text: string): string => Digits.#latin.format(text);

    format(text: string): string {
        return text.replaceAll(/\p{Nd}/gu, (digit) => UndefinedOr.map(Digits.#values.get(digit), (value) => this.table[value]) ?? digit);
    }

    // --- [SCHEMAS]

    static readonly System = Schema.Literals(Record.keys(Digits.#bySystem)).pipe(Schema.decodeTo(Schema.instanceOf(Digits), { decode: SchemaGetter.transformOptional(Option.flatMap(Digits.of)), encode: SchemaGetter.transform((digits) => digits.system) }));
    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+-]?\p{Nd}+\s*$/u)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
