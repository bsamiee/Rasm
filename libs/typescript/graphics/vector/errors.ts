import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class VectorError extends ReasonError.tagged<VectorError>()('VectorError', { Corrupt: {}, Refused: {} }) {
    override get [ErrorReporter.severity]() {
        return VectorError.fields.reason.guards.Corrupt(this.reason) ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
