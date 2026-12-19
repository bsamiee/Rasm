import { Array, Option, Record, Schema, SchemaGetter, Tuple, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({ system: Schema.String, table: Schema.Array(Schema.String.check(Schema.isPattern(/^\p{Nd}$/v))).check(Schema.isBetweenLength(10, 10)) }) {
    // --- [LOOKUP]

    static readonly #bySystem = (() => {
        const decode = Schema.decodeResult(Digits);
        const tables = Record.fromIterableWith(Intl.supportedValuesOf('numberingSystem'), (system) => [system, Array.makeBy(10, new Intl.NumberFormat(undefined, { numberingSystem: system }).format)]);
        return Record.filterMap(tables, (table, system) => decode({ system, table }));
    })();
    static readonly #values = new Map(Record.values(Digits.#bySystem).flatMap(({ table }) => table.map((digit, value) => Tuple.make(digit, value))));
    static readonly of = (system: string): Option.Option<Digits> => Record.get(Digits.#bySystem, system);

    // --- [REWRITE]

    static readonly fold = (text: string): string => text.replaceAll(/\p{Nd}/gv, (digit) => UndefinedOr.map(Digits.#values.get(digit), String) ?? digit);

    format(text: string): string {
        return text.replaceAll(/\p{Nd}/gv, (digit) => UndefinedOr.map(Digits.#values.get(digit), (value) => this.table[value]) ?? digit);
    }

    // --- [SCHEMAS]

    static readonly System = Schema.Literals(Record.keys(Digits.#bySystem)).pipe(Schema.decodeTo(Schema.instanceOf(Digits), { decode: SchemaGetter.transformOptional(Option.flatMap(Digits.of)), encode: SchemaGetter.transform((digits) => digits.system) }));
    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+\-]?\p{Nd}+\s*$/v)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
