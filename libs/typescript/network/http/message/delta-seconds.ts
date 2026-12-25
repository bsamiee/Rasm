import { Duration, flow, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const DeltaSeconds = Schema.Union([Schema.Natural, Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString))]).pipe(
    Schema.decodeTo(Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order, formatter: Duration.format })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true })), SchemaTransformation.transform({ decode: Duration.seconds, encode: flow(Duration.toSeconds, Math.floor) })),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeltaSeconds };
