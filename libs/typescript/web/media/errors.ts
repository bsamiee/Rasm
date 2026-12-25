import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class WebMediaError extends ReasonError.tagged<WebMediaError>()(
    'WebMediaError',
    { Unreadable: {}, Unsupported: {}, Unavailable: {}, Missing: {}, PasswordRequired: {}, PasswordRejected: {} },
    { severity: { Unreadable: 'Info', Unsupported: 'Info', Unavailable: 'Warn', Missing: 'Warn', PasswordRequired: 'Info', PasswordRejected: 'Info' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebMediaError };
