import { ErrorReporter, Formatter, type LogLevel, Option, Predicate, Schema, String } from 'effect';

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
        const number = Predicate.hasProperty(cause, 'number') && Predicate.isNumber(cause.number) && Number.isSafeInteger(cause.number) ? Option.some(cause.number) : Option.none();
        const detail = HostError.fields.reason.matchOrElse(reason, { Thrown: ({ line }) => Option.match(line, { onNone: () => subject, onSome: (lineNumber) => `line ${lineNumber}: ${subject}` }) }, ({ _tag }) => {
            const heading = `${subject} ${String.toLowerCase(_tag)}`;
            const text = !Predicate.isError(cause) && Predicate.hasProperty(cause, 'message') && Predicate.isString(cause.message) ? cause.message : undefined;
            return cause === undefined ? heading : `${heading}: ${text ?? Formatter.format(cause)}`;
        });
        const message = Option.match(number, { onNone: () => detail, onSome: (code) => `${detail} (error ${code})` });
        return HostError.make({ reason, subject, number, ...(cause === undefined ? {} : { cause }), message });
    };
    static readonly refused = (subject: string) => HostError.of({ _tag: 'Refused' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => HostError.of({ _tag: 'Thrown', line }, subject);
    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostError };
