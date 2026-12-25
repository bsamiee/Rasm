import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class QuranError extends ReasonError.tagged<QuranError>()('QuranError', { Unreadable: {}, Mismatched: { expected: Schema.String, actual: Schema.String } }, { severity: { Unreadable: 'Warn', Mismatched: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
