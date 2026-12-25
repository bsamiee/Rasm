import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class TypographyError extends ReasonError.tagged<TypographyError>()('TypographyError', { Unreadable: {}, Unsupported: {}, Unmapped: { characters: Schema.NonEmptyArray(Schema.String) } }, { severity: { Unreadable: 'Warn', Unsupported: 'Info', Unmapped: 'Info' } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyError };
