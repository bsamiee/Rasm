import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class TuiError extends ReasonError.tagged<TuiError>()('TuiError', { NotInteractive: {}, Unanswerable: {}, Unavailable: {} }, { severity: { NotInteractive: 'Warn', Unavailable: 'Warn' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
