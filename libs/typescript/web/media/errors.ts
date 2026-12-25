import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class WebMediaError extends ReasonError.tagged<WebMediaError>()('WebMediaError', { Unreadable: {}, Unsupported: {}, Unavailable: {} }, { severity: { Unreadable: 'Info', Unsupported: 'Info', Unavailable: 'Warn' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebMediaError };
