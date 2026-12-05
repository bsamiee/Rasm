import { ErrorReporter, Function, type LogLevel, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

const Detail = Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed()));

class IconographyError extends Schema.TaggedError<IconographyError, { readonly brand: unique symbol }>()('IconographyError', {
    reason: Schema.TaggedUnion({
        Unreadable: { detail: Detail },
        Unsupported: { detail: Detail },
        Render: { tool: Schema.Literals(['usvg', 'resvg', 'sharp', 'svgo']) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: IconographyError['reason'], subject: string) => (cause?: unknown) => {
        const normalized = IconographyError.fields.reason.matchOrElse(reason, { Render: Function.identity }, ({ _tag, detail }) => (detail !== undefined && String.hasNonWhitespace(detail) ? { _tag, detail: detail.trim() } : { _tag }));
        return IconographyError.make({
            reason: normalized,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject.trim(), String.toLowerCase(normalized._tag), ...Record.values(Struct.omit(normalized, ['_tag']))].filter(Predicate.and(Predicate.isString, String.isNonEmpty)).join(' '),
        });
    };

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = IconographyError.fields.reason.isAnyOf(['Render'])(this.reason) ? 'Warn' : 'Info';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
