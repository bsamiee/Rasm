import { Context, Layer, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Label extends Context.Service<Label>()('@rasm/test-claude-mods/sample-plugin/hooks/label', { make: SubscriptionRef.make('blank') }) {
    static readonly layer = Layer.effect(this, this.make);

    static readonly write = (text: string) => Label.use((label) => SubscriptionRef.set(label, text));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Label };
