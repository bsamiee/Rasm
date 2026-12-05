import { ErrorReporter, type LogLevel, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

const Detail = Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed()));
const Reason = Schema.TaggedUnion({
    Unreadable: { detail: Detail },
    Unsupported: { detail: Detail },
    Render: { tool: Schema.Literals(['usvg', 'resvg', 'sharp', 'svgo']) },
});

const normalizeDetail = <Tag extends 'Unreadable' | 'Unsupported'>({ _tag, detail }: { readonly _tag: Tag; readonly detail?: string }) =>
    Option.match(Option.filter(Option.fromUndefinedOr(detail?.trim()), String.isNonEmpty), {
        onNone: () => ({ _tag }),
        onSome: (trimmed) => ({ _tag, detail: trimmed }),
    });

class IconographyError extends Schema.TaggedError<IconographyError, { readonly brand: unique symbol }>()('IconographyError', {
    reason: Reason,
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: IconographyError['reason'], subject: string) => (cause?: unknown) => {
        const normalized: IconographyError['reason'] = Reason.match(reason, {
            Render: (render) => render,
            Unreadable: normalizeDetail,
            Unsupported: normalizeDetail,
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
        return Reason.guards.Render(this.reason) ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
