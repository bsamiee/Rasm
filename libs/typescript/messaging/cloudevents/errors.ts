import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class CloudEventError extends ReasonError.tagged<CloudEventError>()('CloudEventError', {
    Malformed: {},
    UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) },
    UnknownEventType: {},
    PayloadTooLarge: { size: Schema.OptionFromOptionalKey(Schema.ByteSize), limit: Schema.ByteSize },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'PayloadTooLarge' ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
