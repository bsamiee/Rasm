import { Cause, Effect, type Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class OpenedDocument extends Schema.Opaque<OpenedDocument>()(Schema.Struct({ id: Schema.Int, count: Schema.Int })) {
    static readonly decode = (label: string) => (reply: Option.Option<unknown>) => Effect.fromOption(reply, () => new Cause.IllegalArgumentError(label)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(OpenedDocument)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OpenedDocument };
