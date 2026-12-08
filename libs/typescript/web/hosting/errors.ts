import { ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError extends Schema.TaggedError<HostingError, { readonly brand: unique symbol }>()('HostingError', {
    reason: Schema.TaggedUnion({
        Unavailable: { status: Schema.optionalKey(Schema.Int) },
        Unconfigured: {},
        Missing: {},
        Invalid: {},
        Unsupported: { fields: Schema.NonEmptyArray(Schema.String) },
        Limited: {},
        Failed: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HostingError['reason'], subject: string) => (cause?: unknown) => HostingError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).flat()].join(' ') });

    // --- [REPORTING]

    static readonly #severities = {
        Unavailable: 'Warn',
        Unconfigured: 'Error',
        Missing: 'Error',
        Invalid: 'Error',
        Unsupported: 'Error',
        Limited: 'Info',
        Failed: 'Error',
    } as const satisfies Record<HostingError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity]() {
        return HostingError.#severities[this.reason._tag];
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
