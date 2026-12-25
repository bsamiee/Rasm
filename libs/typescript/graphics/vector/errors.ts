import { ReasonError } from '@rasm/errors/reason';

// --- [TYPES] ---------------------------------------------------------------------------

class VectorError extends ReasonError.tagged<VectorError>()('VectorError', { Corrupt: {}, InvalidArgument: {} }, { severity: { Corrupt: 'Warn', InvalidArgument: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
