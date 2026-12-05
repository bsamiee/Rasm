import { ErrorReporter, type LogLevel, Option, Predicate, Record, Schema, String, Struct } from 'effect';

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
        const normalized: IconographyError['reason'] =
            reason._tag === 'Render'
                ? reason
                : Option.match(Option.filter(Option.fromUndefinedOr(reason.detail?.trim()), String.isNonEmpty), {
                      onNone: () => ({ _tag: reason._tag }),
                      onSome: (detail) => ({ _tag: reason._tag, detail }),
                  });
        return IconographyError.make({
            reason: normalized,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.toLowerCase(normalized._tag), ...Record.values(Struct.omit(normalized, ['_tag'])).filter(Predicate.isNotUndefined)].map(String.trim).filter(String.isNonEmpty).join(' '),
        });
    };

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Render' ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
