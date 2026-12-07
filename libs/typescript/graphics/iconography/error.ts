import { Effect, ErrorReporter, type LogLevel, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

const Detail = Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed()));

class IconographyError extends Schema.TaggedError<IconographyError, { readonly brand: unique symbol }>()('IconographyError', {
    reason: Schema.TaggedUnion({
        Unreadable: { detail: Detail },
        Unsupported: { detail: Detail },
        Render: { tool: Schema.Literals(['resvg', 'svgo']) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: IconographyError['reason'], subject: string) => (cause?: unknown) => {
        const normalized: IconographyError['reason'] = reason._tag === 'Render' ? reason : Option.fromUndefinedOr(reason.detail?.trim()).pipe(Option.filter(String.isNonEmpty), Option.match({ onNone: () => ({ _tag: reason._tag }), onSome: (detail) => ({ _tag: reason._tag, detail }) }));
        return IconographyError.make({
            reason: normalized,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject.trim(), String.toLowerCase(normalized._tag), ...Record.values(Struct.omit(normalized, ['_tag']))].filter(Predicate.and(Predicate.isString, String.isNonEmpty)).join(' '),
        });
    };

    static readonly ensure = (condition: boolean, reason: IconographyError['reason'], subject: string): Effect.Effect<void, IconographyError> => (condition ? Effect.void : IconographyError.of(reason, subject)());

    static readonly label = (fallback: string, subject?: string, ...candidates: readonly Option.Option<string>[]): string => Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), ...candidates]), () => fallback);

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Render' ? 'Warn' : 'Info';
    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { subject: this.subject, reason: this.reason._tag, ...Struct.omit(this.reason, ['_tag']) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconographyError };
