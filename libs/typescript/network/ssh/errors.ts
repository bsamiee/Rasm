import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Function, type LogLevel, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class SshError extends ReasonError.tagged<SshError>()('SshError', {
    Unreachable: { output: Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed())) },
    Refused: { detail: Schema.String },
    Protocol: { detail: Schema.String },
    Sftp: { code: Schema.Natural, detail: Schema.String },
}) {
    // --- [CONSTRUCTORS]

    static override readonly of = (reason: SshError['reason'], subject: string, cause?: unknown) =>
        super.of(SshError.fields.reason.matchOrElse(reason, { Unreachable: ({ output }) => SshError.fields.reason.cases.Unreachable.make(output !== undefined && String.hasNonWhitespace(output) ? { output: output.trim() } : {}) }, Function.identity), subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SshError.fields.reason.isAnyOf(['Unreachable', 'Protocol'])(this.reason) ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
