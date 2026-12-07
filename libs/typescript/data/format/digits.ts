import { Array, Function, Option, pipe, Record, Schema, SchemaGetter } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECIMAL_DIGITS = 10;
const DECIMAL = /\p{Nd}/gu;
const NON_ASCII_DECIMAL = /[\p{Nd}--[0-9]]/gv;

// --- [MODELS] --------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({ system: Schema.String, table: Schema.Array(Schema.String.check(Schema.isPattern(/^\p{Nd}$/u))).check(Schema.isBetweenLength(DECIMAL_DIGITS, DECIMAL_DIGITS)) }) {
    // --- [CACHES]

    static readonly #bySystem = Function.memoize((self: typeof Digits) => {
        const decode = Schema.decodeResult(self);
        return pipe(
            Intl.supportedValuesOf('numberingSystem'),
            Record.fromIterableWith((system) => [system, Array.makeBy(DECIMAL_DIGITS, new Intl.NumberFormat(undefined, { numberingSystem: system }).format)]),
            Record.filterMap((table, system) => decode({ system, table })),
        );
    });
    static readonly #values = Function.memoize((self: typeof Digits) => new Map(Record.values(Digits.#bySystem(self)).flatMap(({ table }) => table.map((digit, value) => [digit, value] as const))));
    static readonly #replace = (text: string, pattern: RegExp, written: (value: number) => string) => text.replaceAll(pattern, (digit) => Option.match(Option.fromUndefinedOr(Digits.#values(Digits).get(digit)), { onNone: () => digit, onSome: written }));

    // --- [OPERATIONS]

    static readonly fold = (text: string): string => Digits.#replace(text, NON_ASCII_DECIMAL, String);
    static readonly of = (system: string): Option.Option<Digits> => Record.get(Digits.#bySystem(Digits), system);

    // --- [SCHEMAS]

    static readonly System = Schema.suspend(() => Schema.Literals(Record.keys(Digits.#bySystem(Digits))).pipe(Schema.decodeTo(Schema.instanceOf(Digits), { decode: SchemaGetter.transformOptional(Option.flatMap(Digits.of)), encode: SchemaGetter.transform((digits) => digits.system) })));
    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+-]?\p{Nd}+\s*$/u)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));

    // --- [INSTANCE]

    format(text: string): string {
        return Digits.#replace(text, DECIMAL, (value) => Array.getUnsafe(this.table, value));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
