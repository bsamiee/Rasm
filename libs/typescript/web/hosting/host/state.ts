import { Context, Effect, Layer, Record, Ref } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class WebHostState extends Context.Service<WebHostState>()('@rasm/web-hosting/host/state/WebHostState', { make: Effect.all({ draining: Ref.make(false), schedules: Ref.make(Record.empty<string, Effect.Effect<void>>()) }) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebHostState };
