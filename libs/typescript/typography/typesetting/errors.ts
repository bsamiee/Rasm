import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class TypesettingError extends ReasonError.tagged<TypesettingError>()('TypesettingError', { Unreadable: {}, Unsupported: {}, Unmapped: { characters: Schema.NonEmptyArray(Schema.String) } }, { severity: { Unreadable: 'Warn', Unsupported: 'Info', Unmapped: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypesettingError };
