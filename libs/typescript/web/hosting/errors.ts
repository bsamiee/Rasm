import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError extends Schema.TaggedError<HostingError, { readonly brand: unique symbol }>()(
    'HostingError',
    ReasonError.fields({
        Unavailable: { status: Schema.optionalKey(Schema.Int) },
        Unconfigured: {},
        Missing: {},
        Invalid: {},
        Unsupported: { fields: Schema.NonEmptyArray(Schema.String) },
        Limited: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HostingError['reason'], subject: string, cause?: unknown) => HostingError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: HostingError['reason'], subject: string) => (cause?: unknown) => HostingError.of(reason, subject, cause);

    // --- [REPORTING]

    static readonly #severities = {
        Unavailable: 'Error',
        Unconfigured: 'Error',
        Missing: 'Warn',
        Invalid: 'Warn',
        Unsupported: 'Warn',
        Limited: 'Warn',
    } as const satisfies Record<HostingError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return HostingError.#severities[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this.reason._tag === 'Limited';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
