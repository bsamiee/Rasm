import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class BenchmarkError extends ReasonError.tagged<BenchmarkError>()(
    'BenchmarkError',
    {
        Regressed: { findings: Schema.NonEmptyArray(Schema.String) },
        Incomplete: { findings: Schema.NonEmptyArray(Schema.String) },
        Refused: { detail: Schema.String, findings: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
        Undecodable: {},
        Missing: { expected: Schema.String, searched: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
        Mismatch: { field: Schema.optionalKey(Schema.String), expected: Schema.String, actual: Schema.String },
    },
    { severity: { Regressed: 'Warn' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchmarkError };
