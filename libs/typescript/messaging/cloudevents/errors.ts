import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class CloudEventError extends Schema.TaggedError<CloudEventError, { readonly brand: unique symbol }>()(
    'CloudEventError',
    ReasonError.fields({
        Malformed: {},
        UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) },
        UnknownEventType: {},
        PayloadTooLarge: { size: Schema.OptionFromOptionalKey(Schema.ByteSize), limit: Schema.ByteSize },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: CloudEventError['reason'], subject: string, cause?: unknown) => CloudEventError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: CloudEventError['reason'], subject: string) => (cause?: unknown) => CloudEventError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'PayloadTooLarge' ? 'Warn' : 'Info';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
