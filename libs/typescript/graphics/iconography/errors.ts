import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Option, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Format = Schema.Literals(['svg', 'css', 'png', 'bmp', 'ico', 'icns', 'icon', 'otf']);
const CodecRange = Schema.Struct({ context: Schema.Struct({ codecDescription: Schema.NonEmptyString, ...Struct.Record(['min', 'max', 'value'], Schema.Union([Schema.Finite, Schema.BigInt])) }) });

// --- [ERRORS] --------------------------------------------------------------------------

class IconographyError extends ReasonError.tagged<IconographyError>()('IconographyError', {
    Malformed: { format: Format },
    Attribute: { name: Schema.NonEmptyString, value: Schema.optionalKey(Schema.String) },
    Missing: { names: Schema.NonEmptyArray(Schema.String) },
    Conflict: { key: Schema.NonEmptyString },
    Bounds: { quantity: Schema.NonEmptyString, received: Schema.Finite, minimum: Schema.Finite, maximum: Schema.Finite },
    Unsupported: { format: Format, variant: Schema.NonEmptyString },
    Render: {},
    Optimize: {},
}) {
    // --- [CONSTRUCTORS]

    static readonly range = (format: typeof Format.Type, subject: string) => (cause: unknown) =>
        IconographyError.of(
            Option.match(decodeCodecRange(cause), {
                onNone: () => ({ _tag: 'Malformed', format }) as const,
                onSome: ({ context: { codecDescription, min, max, value } }) => ({ _tag: 'Bounds', quantity: codecDescription, received: Number(value), minimum: Number(min), maximum: Number(max) }) as const,
            }),
            subject,
            cause,
        );

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return IconographyError.fields.reason.isAnyOf(['Render', 'Optimize'])(this.reason) ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCodecRange = Schema.decodeUnknownOption(CodecRange);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
