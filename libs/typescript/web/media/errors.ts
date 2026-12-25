import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class MediaError extends ReasonError.tagged<MediaError>()('MediaError', { Unreadable: {}, Unsupported: {}, Unavailable: {} }, { severity: { Unreadable: 'Info', Unsupported: 'Info', Unavailable: 'Warn' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaError };
