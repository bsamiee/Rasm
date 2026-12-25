import { ReasonError } from '@rasm/errors/reason';
import { Function, Option, Record, Schema, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Trimmed = Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed()));

class SshError extends ReasonError.tagged<SshError>()(
    'SshError',
    { Unreachable: { output: Trimmed }, Disconnected: { detail: Trimmed }, Refused: { detail: Schema.String }, Protocol: { detail: Schema.String }, Sftp: { code: Schema.Natural, detail: Schema.String } },
    { severity: { Unreachable: 'Warn', Disconnected: 'Warn', Protocol: 'Warn', Refused: 'Info', Sftp: 'Info' } },
) {
    static override readonly of = (reason: SshError['reason'], subject: string, cause?: unknown) =>
        super.of(
            SshError.fields.reason.matchOrElse(reason, { Unreachable: ({ output }) => SshError.fields.reason.cases.Unreachable.make(Record.getSomes({ output: trim(output) })), Disconnected: ({ detail }) => SshError.fields.reason.cases.Disconnected.make(Record.getSomes({ detail: trim(detail) })) }, Function.identity),
            subject,
            cause,
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const trim = (value: string | undefined) => Option.fromUndefinedOr(value).pipe(Option.filter(String.hasNonWhitespace), Option.map(String.trim));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
