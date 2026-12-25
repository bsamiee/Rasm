import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class UiError extends ReasonError.tagged<UiError>()('UiError', { Unhosted: {}, Missing: {}, Circular: {}, Refused: {}, Unreadable: {} }, { severity: { Missing: 'Warn', Refused: 'Info', Unreadable: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UiError };
