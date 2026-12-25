import { ReasonError } from '@rasm/errors/reason';
import { Option, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Format = Schema.Literals(['svg', 'css', 'png', 'bmp', 'ico', 'icns', 'icon', 'otf']);
const CodecRange = Schema.Struct({ context: Schema.Struct({ codecDescription: Schema.NonEmptyString, ...Struct.Record(['min', 'max', 'value'], Schema.Union([Schema.Finite, Schema.BigInt])) }) });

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
) {
    static readonly range = (format: typeof Format.Type, subject: string) => (cause: unknown) =>
        IconographyError.of(
            Option.match(decodeCodecRange(cause), { onNone: () => ({ _tag: 'Malformed', format }) as const, onSome: ({ context: { codecDescription, min, max, value } }) => ({ _tag: 'Bounds', quantity: codecDescription, received: Number(value), minimum: Number(min), maximum: Number(max) }) as const }),
            subject,
            cause,
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCodecRange = Schema.decodeUnknownOption(CodecRange);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
