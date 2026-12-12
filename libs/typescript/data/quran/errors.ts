import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class QuranError extends ReasonError.tagged<QuranError>()('QuranError', {
    Unreadable: {},
    Mismatched: { expected: Schema.String, actual: Schema.String },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return this.reason._tag === 'Unreadable' ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
