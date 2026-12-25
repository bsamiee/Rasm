import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class UiError extends ReasonError.tagged<UiError>()('UiError', { Unhosted: {}, Missing: {}, Circular: {}, Rejected: {}, Unreadable: {} }, { severity: { Missing: 'Warn', Rejected: 'Info', Unreadable: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UiError };
