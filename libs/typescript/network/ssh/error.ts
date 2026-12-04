import { Array, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class SshError extends Schema.TaggedError<SshError, { readonly brand: unique symbol }>()('SshError', {
    reason: Schema.TaggedUnion({
        Signal: { signal: Schema.String },
        Unreachable: { output: Schema.optionalKey(Schema.NonEmptyString) },
        Refused: { detail: Schema.String },
        Protocol: { detail: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: SshError['reason'], subject: string) => (cause?: unknown) =>
        SshError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [
                subject,
                String.toLowerCase(reason._tag),
                ...SshError.fields.reason.match(reason, {
                    Signal: ({ signal }) => [signal],
                    Unreachable: ({ output }) => Array.fromNullishOr(output),
                    Refused: ({ detail }) => [detail],
                    Protocol: ({ detail }) => [detail],
                }),
            ]
                .filter(String.isNonEmpty)
                .join(' '),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
