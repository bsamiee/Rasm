import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class WebInteractionError extends ReasonError.tagged<WebInteractionError>()('WebInteractionError', { Silent: {}, Undecodable: {} }, { severity: { Silent: 'Warn' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebInteractionError };
