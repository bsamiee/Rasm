import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';
import { Standard } from '#/conformance/standard';

// --- [TYPES] ---------------------------------------------------------------------------

class PdfError extends ReasonError.tagged<PdfError>()(
    'PdfError',
    {
        Malformed: {},
        Missing: {},
        Invalid: {},
        Unavailable: {},
        PasswordRequired: {},
        PasswordRejected: {},
        Unsupported: { engine: Schema.NonEmptyString },
        Nonconforming: { engine: Schema.NonEmptyString, suggested: Schema.optionalKey(Standard) },
        Engine: { engine: Schema.NonEmptyString, code: Schema.optionalKey(Schema.Int) },
    },
    { severity: { Malformed: 'Warn', Missing: 'Warn', Invalid: 'Warn', Unavailable: 'Warn', PasswordRequired: 'Info', PasswordRejected: 'Info', Unsupported: 'Warn', Nonconforming: 'Info' }, describe: (value) => (isStandard(value) ? Standard.designation(value) : undefined) },
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStandard = Schema.is(Standard);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
