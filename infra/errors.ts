import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class InfraError extends ReasonError.tagged<InfraError>()('InfraError', {
    Missing: { available: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
    Unloadable: {},
    InvalidExport: {},
    DirtyCheckout: {},
    StackFailed: { operation: Schema.String, step: Schema.Literals(['workspace', 'open', 'run']) },
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InfraError };
