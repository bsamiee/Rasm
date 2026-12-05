import { ErrorReporter, type LogLevel, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class IconographyError extends Schema.TaggedError<IconographyError, { readonly brand: unique symbol }>()('IconographyError', {
    reason: Schema.TaggedUnion({
        Unreadable: { detail: Schema.optionalKey(Schema.NonEmptyString) },
        Unsupported: { detail: Schema.optionalKey(Schema.NonEmptyString) },
        Render: { tool: Schema.Literals(['usvg', 'resvg', 'sharp', 'svgo']) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: IconographyError['reason'], subject: string) => (cause?: unknown) =>
        IconographyError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).filter(Predicate.isNotUndefined)].join(' '),
        });
    static readonly unreadable = (subject: string, detail?: string) => IconographyError.of(detail !== undefined && String.isNonEmpty(detail) ? { _tag: 'Unreadable', detail } : { _tag: 'Unreadable' }, subject);
    static readonly unsupported = (subject: string, detail?: string) => IconographyError.of(detail !== undefined && String.isNonEmpty(detail) ? { _tag: 'Unsupported', detail } : { _tag: 'Unsupported' }, subject);
    static readonly render = (tool: typeof IconographyError.fields.reason.cases.Render.fields.tool.Type, subject: string) => IconographyError.of({ _tag: 'Render', tool }, subject);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Render' ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
