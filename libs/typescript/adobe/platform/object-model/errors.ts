import { ErrorReporter, Formatter, type LogLevel, Option, Predicate, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HostError extends Schema.TaggedError<HostError, { readonly brand: unique symbol }>()('HostError', {
    reason: Schema.TaggedUnion({
        Refused: {},
        Unavailable: {},
        Cancelled: {},
        Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) },
    }),
    subject: Schema.String,
    number: Schema.OptionFromOptionalKey(Schema.Int),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: HostError['reason'], subject: string) => (cause?: unknown) => {
        const number = HostError.#numbered(cause).pipe(Option.map(Struct.get('number')));
        const detail = HostError.fields.reason.matchOrElse(reason, { Thrown: ({ line }) => Option.match(line, { onNone: () => subject, onSome: (at) => `line ${at}: ${subject}` }) }, ({ _tag }) => {
            const heading = `${subject} ${String.toLowerCase(_tag)}`;
            return cause === undefined ? heading : `${heading}: ${!Predicate.isError(cause) && HostError.#described(cause) ? cause.message : Formatter.format(cause)}`;
        });
        return HostError.make({ reason, subject, number, ...(cause === undefined ? {} : { cause }), message: Option.match(number, { onNone: () => detail, onSome: (code) => `${detail} (error ${code})` }) });
    };
    static readonly refused = (subject: string) => HostError.of({ _tag: 'Refused' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => HostError.of({ _tag: 'Thrown', line }, subject);
    static readonly #numbered = Schema.decodeUnknownOption(Schema.Struct({ number: Schema.Int }));
    static readonly #described = Schema.is(Schema.Struct({ message: Schema.String.check(Schema.makeFilter(String.hasNonWhitespace)) }));
    override readonly [ErrorReporter.severity]: LogLevel.Severity = HostError.fields.reason.matchOrElse(this.reason, { Unavailable: (): LogLevel.Severity => 'Warn' }, (): LogLevel.Severity => 'Info');
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostError };
