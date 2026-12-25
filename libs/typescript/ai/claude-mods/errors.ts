import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ModError extends ReasonError.tagged<ModError>()(
    'ModError',
    { Refused: { event: Schema.String, detail: Schema.String.pipe(Schema.optionalKey) }, Unconfigured: { missing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) }, Conflict: { owner: Schema.String }, InvalidReply: { detail: Schema.String.pipe(Schema.optionalKey) }, Failed: { event: Schema.String } },
    { severity: { Refused: 'Info', Conflict: 'Warn', InvalidReply: 'Warn' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ModError };
