import { ErrorReporter, Match, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class MediaError extends Schema.TaggedError<MediaError, { readonly brand: unique symbol }>()('MediaError', {
    reason: Schema.TaggedUnion({ Protected: {}, Missing: {}, Unreadable: {}, Unsupported: {}, Unavailable: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (_tag: MediaError['reason']['_tag'], subject: string) => (cause?: unknown) => MediaError.make({ reason: { _tag }, subject, ...(cause === undefined ? {} : { cause }), message: `${subject} ${String.toLowerCase(_tag)}` });

    override get [ErrorReporter.severity]() {
        return Match.valueTags(this.reason, { Missing: () => 'Warn' as const, Unavailable: () => 'Warn' as const, Protected: () => 'Info' as const, Unreadable: () => 'Info' as const, Unsupported: () => 'Info' as const });
    }

    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaError };
