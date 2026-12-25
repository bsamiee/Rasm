import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class VectorError extends ReasonError.tagged<VectorError>()('VectorError', { Corrupt: {}, Refused: {} }, { severity: { Corrupt: 'Warn', Refused: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
