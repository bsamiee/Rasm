import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class VectorError extends Schema.TaggedError<VectorError, { readonly brand: unique symbol }>()(
    'VectorError',
    ReasonError.fields({
        Corrupt: {},
        Refused: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: VectorError['reason'], subject: string, cause?: unknown) => VectorError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: VectorError['reason'], subject: string) => (cause?: unknown) => VectorError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return VectorError.fields.reason.guards.Corrupt(this.reason) ? ('Warn' as const) : ('Info' as const);
    }

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
