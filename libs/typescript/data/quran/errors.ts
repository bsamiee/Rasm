import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class QuranError extends ReasonError.tagged<QuranError>()('QuranError', { Unreadable: {}, Mismatched: { expected: Schema.String, actual: Schema.String } }) {
    override get [ErrorReporter.severity]() {
        return this.reason._tag === 'Unreadable' ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
