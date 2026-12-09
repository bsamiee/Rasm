import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends Schema.TaggedError<TuiError, { readonly brand: unique symbol }>()(
    'TuiError',
    ReasonError.fields({
        NotInteractive: {},
        Unavailable: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: TuiError['reason'], subject: string, cause?: unknown) => TuiError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: TuiError['reason'], subject: string) => (cause?: unknown) => TuiError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return 'Warn' as const;
    }

    override get [ErrorReporter.ignore]() {
        return false;
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
