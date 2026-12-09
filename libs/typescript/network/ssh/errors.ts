import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Function, type LogLevel, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class SshError extends Schema.TaggedError<SshError, { readonly brand: unique symbol }>()(
    'SshError',
    ReasonError.fields({
        Unreachable: { output: Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed())) },
        Refused: { detail: Schema.String },
        Protocol: { detail: Schema.String },
        Sftp: { code: Schema.Natural, detail: Schema.String },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: SshError['reason'], subject: string, cause?: unknown) => {
        const normalized: SshError['reason'] = SshError.fields.reason.matchOrElse(
            reason,
            {
                Unreachable: ({ output }) => SshError.fields.reason.cases.Unreachable.make(output !== undefined && String.hasNonWhitespace(output) ? { output: output.trim() } : {}),
            },
            Function.identity,
        );
        return SshError.make(ReasonError.input(normalized, subject, cause));
    };

    static readonly from = (reason: SshError['reason'], subject: string) => (cause?: unknown) => SshError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SshError.fields.reason.isAnyOf(['Unreachable', 'Protocol'])(this.reason) ? 'Warn' : 'Info';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
