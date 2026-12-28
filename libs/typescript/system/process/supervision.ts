import { Schema } from 'effect';
import { Signal } from '#/signal';

// --- [TYPES] ---------------------------------------------------------------------------

const Target = { process: Schema.Struct({ pid: Schema.Int.check(Schema.isGreaterThan(0)), start: Schema.DateTimeUtcFromMillis, folder: Schema.String.check(Schema.isStartingWith('/')), instance: Schema.optionalKey(Schema.String) }) };
const Supervision = Schema.TaggedUnion({
    Start: { command: Schema.String, args: Schema.Array(Schema.String), folder: Schema.String, cwd: Schema.optional(Schema.String), env: Schema.optional(Schema.Record(Schema.String, Schema.NullOr(Schema.String))), extendEnv: Schema.Boolean },
    Wait: Target,
    Signal: { ...Target, signal: Schema.toType(Signal) },
    Stop: { ...Target, grace: Schema.optionalKey(Schema.Finite) },
    Release: Target,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Supervision };
