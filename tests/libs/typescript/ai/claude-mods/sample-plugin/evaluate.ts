import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.fromJsonString(Schema.Struct({ operation: Schema.String, args: Schema.Array(Schema.Json) }));
const Outcome = Schema.fromJsonString(Schema.Union([Schema.Struct({ failure: Schema.Json }), Schema.Struct({ value: Schema.optionalKey(Schema.Json) })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCall = Schema.encodeEffect(Call);
const decodeOutcome = Schema.decodeEffect(Outcome);

const evaluate =
    <E, R>(run: (args: string) => Effect.Effect<string, E, R>) =>
    (operation: string, ...args: readonly Schema.Json[]) =>
        encodeCall({ operation, args }).pipe(
            Effect.flatMap(run),
            Effect.flatMap((text) => decodeOutcome(text.slice(text.indexOf('{')))),
        );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Call, evaluate };
