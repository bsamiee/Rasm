import { ReasonError } from '@rasm/errors/reason';
import { Array, Effect, ErrorReporter, Formatter, type LogLevel, Predicate, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SEVERITY = { Undecodable: 'Error', Missing: 'Warn', Mismatch: 'Error', Refused: 'Error', Unsupported: 'Error', Unavailable: 'Warn', Ambiguous: 'Error' } as const satisfies Record<NxError['reason']['_tag'], LogLevel.Severity>;

// --- [TYPES] ---------------------------------------------------------------------------

class NxError extends ReasonError.tagged<NxError>()('NxError', {
    Undecodable: { detail: Schema.String.pipe(Schema.optionalKey) },
    Missing: { expected: Schema.String.pipe(Schema.optionalKey), searched: Schema.Array(Schema.String).pipe(Schema.optionalKey) },
    Mismatch: { field: Schema.String.pipe(Schema.optionalKey), expected: Schema.String, actual: Schema.String },
    Refused: { detail: Schema.String.pipe(Schema.optionalKey), findings: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    Unsupported: { expected: Schema.String, actual: Schema.String },
    Unavailable: {},
    Ambiguous: { candidates: Schema.NonEmptyArray(Schema.String) },
}) {
    static readonly single = (candidates: readonly string[], expected: string, subject: string): Effect.Effect<string, NxError> =>
        Array.match(candidates, { onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected }, subject)), onNonEmpty: (found) => (Predicate.isTupleOf(found, 1) ? Effect.succeed(found[0]) : Effect.fail(NxError.of({ _tag: 'Ambiguous', candidates: found }, subject))) });

    static readonly undecodable =
        (subject: string) =>
        (cause?: unknown): NxError =>
            NxError.of({ _tag: 'Undecodable', ...(cause !== undefined && { detail: Error.isError(cause) ? cause.message : Formatter.format(cause) }) }, subject);

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxError };
