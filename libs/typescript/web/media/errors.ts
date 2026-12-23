import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class MediaError extends ReasonError.tagged<MediaError>()('MediaError', { Unreadable: {}, Unsupported: {}, Unavailable: {} }) {
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaError };
