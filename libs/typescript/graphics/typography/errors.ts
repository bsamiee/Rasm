import { Array, ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TypographyError extends Schema.TaggedError<TypographyError, { readonly brand: unique symbol }>()('TypographyError', {
    reason: Schema.TaggedUnion({
        Unreadable: {},
        Unsupported: {},
        Unmapped: { characters: Schema.NonEmptyArray(Schema.String) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: TypographyError['reason'], subject: string) => (cause?: unknown) =>
        TypographyError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).flatMap(Array.ensure)].join(' ') });
    static readonly unreadable = (subject: string) => TypographyError.of({ _tag: 'Unreadable' }, subject);
    static readonly unsupported = (subject: string) => TypographyError.of({ _tag: 'Unsupported' }, subject)();
    static readonly unmapped = (subject: string, characters: Array.NonEmptyReadonlyArray<string>) => TypographyError.of({ _tag: 'Unmapped', characters }, subject)();

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Unreadable' ? 'Warn' : 'Info';

    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyError };
