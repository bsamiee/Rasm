import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class ClockSample extends Schema.Opaque<ClockSample>()(
    Schema.Struct({
        outerMs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
        localCompileMs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
        hostMs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
        rpcAndServerMs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
        digest: Schema.NonEmptyString,
        extras: Schema.Record(Schema.String, Schema.Finite),
    }),
) {
    static readonly Timed = ClockSample.mapFields((fields) => ({ ...fields, localCompileMs: Schema.requiredKey(fields.localCompileMs), hostMs: Schema.requiredKey(fields.hostMs), rpcAndServerMs: Schema.requiredKey(fields.rpcAndServerMs) }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClockSample };
