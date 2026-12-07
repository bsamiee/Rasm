import { ErrorReporter, type LogLevel, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Detail = Schema.optionalKey(Schema.NonEmptyString);

// --- [ERRORS] --------------------------------------------------------------------------

class ColorError extends Schema.TaggedError<ColorError, { readonly brand: unique symbol }>()('ColorError', {
    reason: Schema.TaggedUnion({
        Parse: { detail: Detail },
        Space: { space: Schema.String },
        Profile: { detail: Detail },
        Transform: { detail: Detail },
        Codec: { format: Schema.Literals(['ase', 'aco', 'dtcg']), detail: Detail },
        Range: { detail: Detail },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ColorError['reason'], subject: string) => (cause?: unknown) =>
        ColorError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject.trim(), String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].filter(Predicate.and(Predicate.isString, String.isNonEmpty)).join(' '),
        });

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = ColorError.fields.reason.isAnyOf(['Profile', 'Transform'])(this.reason) ? 'Warn' : 'Info';

    override get [ErrorReporter.attributes]() {
        return Record.filter({ subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) }, Predicate.isNotUndefined);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
