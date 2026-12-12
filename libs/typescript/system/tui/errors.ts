import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends ReasonError.tagged<TuiError>()('TuiError', {
    NotInteractive: {},
    Unavailable: {},
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return 'Warn' as const;
    }

    override get [ErrorReporter.ignore]() {
        return false;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
