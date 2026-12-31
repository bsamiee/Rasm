import { Effect, Iterable, Option, Schema, SchemaGetter, SchemaIssue, SchemaTransformation } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DECIMAL_DIGIT = /^\p{Nd}$/v;

const ZEROS = new Map(
    Intl.supportedValuesOf('numberingSystem').flatMap((numberingSystem) => {
        const formatter = new Intl.NumberFormat('en', { numberingSystem });
        const zero = formatter.format(0);
        const point = zero.codePointAt(0);
        return point !== undefined && DECIMAL_DIGIT.test(zero) && formatter.resolvedOptions().numberingSystem === numberingSystem ? [[numberingSystem, point] as const] : [];
    }),
);

// --- [TYPES] ---------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({ system: Schema.String, zero: Schema.Int }) {
    static readonly #values = new Map<string, string>();

    static readonly of = (system: string): Option.Option<Digits> => Option.map(Option.fromUndefinedOr(ZEROS.get(system)), (zero) => new Digits({ system, zero }));

    // --- [REWRITE]

    static readonly fold = (text: string): string => text.replaceAll(/[\p{Nd}--\d]/gv, (digit) => Digits.#values.get(digit) ?? Digits.#read(digit));

    static #read(digit: string) {
        const preceding = Iterable.unfold((digit.codePointAt(0) ?? 0) - 1, (point) => Option.liftPredicate([String.fromCodePoint(point), point - 1] as const, ([character]) => DECIMAL_DIGIT.test(character)));
        const value = `${Iterable.size(preceding) % 10}`;
        Digits.#values.set(digit, value);
        return value;
    }

    format(text: string): string {
        return Digits.fold(text).replaceAll(/\d/gv, (digit) => String.fromCodePoint(this.zero + Number(digit)));
    }

    // --- [CODECS]

    static readonly System = Schema.Literals([...ZEROS.keys()]).pipe(
        Schema.decodeTo(Schema.instanceOf(Digits), SchemaTransformation.transformEffect({ decode: (system, options) => Effect.fromOption(Digits.of(system), () => new SchemaIssue.InvalidValue({ expected: 'a numbering system of ten decimal digits' }, system, options)), encode: ({ system }) => Effect.succeed(system) })),
    );

    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+\-]?\p{Nd}+\s*$/v)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
