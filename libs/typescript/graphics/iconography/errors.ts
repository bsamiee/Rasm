import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Format = Schema.Literals(['svg', 'css', 'png', 'bmp', 'ico', 'icns', 'icon', 'otf']);

class IconographyError extends ReasonError.tagged<IconographyError>()(
    'IconographyError',
    {
        Malformed: { format: Format },
        Attribute: { name: Schema.NonEmptyString, value: Schema.optionalKey(Schema.String) },
        Missing: { names: Schema.NonEmptyArray(Schema.String) },
        Conflict: { key: Schema.NonEmptyString },
        Bounds: { quantity: Schema.NonEmptyString, received: Schema.Finite, minimum: Schema.Finite, maximum: Schema.Finite },
        Unsupported: { format: Format, variant: Schema.NonEmptyString },
        Render: {},
        Optimize: {},
    },
    { severity: { Malformed: 'Info', Attribute: 'Info', Missing: 'Info', Conflict: 'Info', Bounds: 'Info', Unsupported: 'Info', Render: 'Warn', Optimize: 'Warn' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
