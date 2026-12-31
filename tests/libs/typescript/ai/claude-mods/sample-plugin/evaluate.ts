import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeOutcome = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Schema.Struct({ failure: Schema.Json }), Schema.Struct({ value: Schema.optionalKey(Schema.Json) })])));

class Evaluate extends Schema.Opaque<Evaluate>()(Schema.fromJsonString(Schema.Struct({ operation: Schema.String, args: Schema.Array(Schema.Json) }))) {
    static readonly #encode = Schema.encodeEffect(Evaluate);

    static readonly via =
        <E, R>(run: (args: string) => Effect.Effect<string, E, R>) =>
        (operation: string, ...args: readonly Schema.Json[]) =>
            Evaluate.#encode({ operation, args }).pipe(
                Effect.flatMap(run),
                Effect.flatMap((text) => decodeOutcome(text.slice(text.indexOf('{')))),
            );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Evaluate };
