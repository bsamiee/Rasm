import { ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ColorError extends Schema.TaggedError<ColorError, { readonly brand: unique symbol }>()('ColorError', {
    reason: Schema.TaggedUnion({
        Parse: {},
        Space: { space: Schema.String },
        Profile: {},
        Transform: {},
        Range: { expected: Schema.Int, received: Schema.Int },
        Codec: { format: Schema.Literals(['ase', 'aco', 'dtcg']), part: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ColorError['reason'], subject: string) => (cause?: unknown) => ColorError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = ColorError.fields.reason.isAnyOf(['Profile', 'Transform'])(this.reason) ? 'Warn' : 'Info';

    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
