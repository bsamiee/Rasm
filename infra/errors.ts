import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class InfraError extends Schema.TaggedError<InfraError, { readonly brand: unique symbol }>()(
    'InfraError',
    ReasonError.fields({
        Missing: { available: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
        Unloadable: {},
        InvalidExport: {},
        StackFailed: { operation: Schema.String, step: Schema.Literals(['workspace', 'open', 'run']) },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: InfraError['reason'], subject: string, cause?: unknown) => InfraError.make(ReasonError.input(reason, subject, cause));
    static readonly from = (reason: InfraError['reason'], subject: string) => (cause?: unknown) => InfraError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return 'Error';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InfraError };
