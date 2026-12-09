import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class MediaError extends Schema.TaggedError<MediaError, { readonly brand: unique symbol }>()(
    'MediaError',
    ReasonError.fields({
        Unreadable: {},
        Unsupported: {},
        Unavailable: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: MediaError['reason'], subject: string, cause?: unknown) => MediaError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: MediaError['reason'], subject: string) => (cause?: unknown) => MediaError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaError };
