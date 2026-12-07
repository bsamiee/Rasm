import { ErrorReporter, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class MediaError extends Schema.TaggedError<MediaError, { readonly brand: unique symbol }>()('MediaError', {
    reason: Schema.TaggedUnion({ Protected: {}, Missing: {}, Unreadable: {}, Unsupported: {}, Unavailable: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: MediaError['reason'], subject: string) => (cause?: unknown) => MediaError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: `${subject} ${String.toLowerCase(reason._tag)}` });
    override get [ErrorReporter.severity]() {
        return MediaError.fields.reason.isAnyOf(['Missing', 'Unavailable'])(this.reason) ? 'Warn' : 'Info';
    }
    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaError };
