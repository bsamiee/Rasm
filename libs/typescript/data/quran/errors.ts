import { ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class QuranError extends Schema.TaggedError<QuranError, { readonly brand: unique symbol }>()('QuranError', {
    reason: Schema.TaggedUnion({
        Unreadable: {},
        Mismatched: { expected: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: QuranError['reason'], subject: string) => (cause?: unknown) => QuranError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
    static readonly unreadable = (subject: string) => QuranError.of({ _tag: 'Unreadable' }, subject);
    static readonly mismatched = (subject: string, expected: string) => QuranError.of({ _tag: 'Mismatched', expected }, subject)();

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Unreadable' ? 'Warn' : 'Info';

    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
