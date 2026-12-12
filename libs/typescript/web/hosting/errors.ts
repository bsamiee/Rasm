import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError extends ReasonError.tagged<HostingError>()('HostingError', {
    Unavailable: { status: Schema.optionalKey(Schema.Int) },
    Unconfigured: {},
    Missing: {},
    Invalid: {},
    Unsupported: { fields: Schema.NonEmptyArray(Schema.String) },
    Limited: {},
}) {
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
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
