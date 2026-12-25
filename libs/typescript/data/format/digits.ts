import { Effect, Iterable, Option, Schema, SchemaGetter, SchemaIssue, SchemaTransformation } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DECIMAL_DIGIT = /^\p{Nd}$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class Digits extends Schema.Class<Digits, { readonly brand: unique symbol }>('Digits')({ system: Schema.String, zero: Schema.Int }) {
    static readonly of = (system: string): Option.Option<Digits> =>
        numberFormatIn(system).pipe(
            Option.filter((formatter) => formatter.resolvedOptions().numberingSystem === system),
            Option.map((formatter) => formatter.format(0)),
            Option.filter((zero) => DECIMAL_DIGIT.test(zero)),
            Option.flatMapNullishOr((zero) => zero.codePointAt(0)),
            Option.map((zero) => new Digits({ system, zero })),
        );

    // --- [REWRITE]

    static readonly fold = (text: string): string =>
        text.replaceAll(/[\p{Nd}--\d]/gv, (digit) => {
            const preceding = Iterable.unfold((digit.codePointAt(0) ?? 0) - 1, (point) => Option.liftPredicate([String.fromCodePoint(point), point - 1] as const, ([held]) => DECIMAL_DIGIT.test(held)));
            return `${Iterable.size(preceding) % 10}`;
        });

    format(text: string): string {
        return Digits.fold(text).replaceAll(/\d/gv, (digit) => String.fromCodePoint(this.zero + Number(digit)));
    }

    // --- [CODECS]

    static readonly System = Schema.Literals(Intl.supportedValuesOf('numberingSystem').filter((system) => system !== 'hanidec')).pipe(
        Schema.decodeTo(Schema.instanceOf(Digits), SchemaTransformation.transformEffect({ decode: (system, options) => Effect.fromOption(Digits.of(system), () => new SchemaIssue.InvalidValue({ expected: 'a numbering system of ten decimal digits' }, system, options)), encode: ({ system }) => Effect.succeed(system) })),
    );
    static readonly Numeral = Schema.String.check(Schema.isPattern(/^\s*[+\-]?\p{Nd}+\s*$/v)).pipe(Schema.decodeTo(Schema.NumberFromString.check(Schema.isInt()), { decode: SchemaGetter.transform(Digits.fold), encode: SchemaGetter.passthrough() }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const numberFormatIn = Option.liftThrowable((numberingSystem: string) => new Intl.NumberFormat('en', { numberingSystem }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Digits };
