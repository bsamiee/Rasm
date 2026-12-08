import { ErrorReporter, type LogLevel, Option, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Format = Schema.Literals(['svg', 'css', 'png', 'bmp', 'ico', 'icns', 'icon', 'otf']);
const CodecRange = Schema.Struct({ context: Schema.Struct({ codecDescription: Schema.NonEmptyString, ...Struct.Record(['min', 'max', 'value'], Schema.Union([Schema.Finite, Schema.BigInt])) }) });

// --- [ERRORS] --------------------------------------------------------------------------

class IconographyError extends Schema.TaggedError<IconographyError, { readonly brand: unique symbol }>()('IconographyError', {
    reason: Schema.TaggedUnion({
        Malformed: { format: Format },
        Attribute: { name: Schema.NonEmptyString, value: Schema.optionalKey(Schema.String) },
        Missing: { names: Schema.NonEmptyArray(Schema.String) },
        Conflict: { key: Schema.NonEmptyString },
        Bounds: { quantity: Schema.NonEmptyString, received: Schema.Finite, minimum: Schema.Finite, maximum: Schema.Finite },
        Unsupported: { format: Format, variant: Schema.NonEmptyString },
        Render: {},
        Optimize: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: IconographyError['reason'], subject: string) => (cause?: unknown) => IconographyError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    static readonly range = (format: typeof Format.Type, subject: string) => (cause: unknown) =>
        IconographyError.of(
            Option.match(Schema.decodeUnknownOption(CodecRange)(cause), {
                onNone: () => ({ _tag: 'Malformed', format }) as const,
                onSome: ({ context: { codecDescription, min, max, value } }) => ({ _tag: 'Bounds', quantity: codecDescription, received: Number(value), minimum: Number(min), maximum: Number(max) }) as const,
            }),
            subject,
        )(cause);

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Render' || this.reason._tag === 'Optimize' ? 'Warn' : 'Info';
    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
