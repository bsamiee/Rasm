import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class QuranError extends ReasonError.tagged<QuranError>()('QuranError', { Unreadable: {} }, { severity: { Unreadable: 'Warn' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
