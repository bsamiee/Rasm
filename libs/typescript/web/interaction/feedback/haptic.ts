import { Clock, Duration, Effect, Ref, Schema, Struct } from 'effect';
import { Command, Component } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const defaults = { alignment: [5], 'level-change': [10], generic: [15] };

// --- [TYPES] ---------------------------------------------------------------------------

const Pattern = Schema.Literals(Struct.keys(defaults));

class Haptic extends Command.Service<Haptic>()('@rasm/web-interaction/feedback/haptic/Haptic', { args: { pattern: Schema.optionalKey(Pattern), silent: Schema.optionalKey(Schema.Boolean) } }) {
    static readonly layer = ({ interval = '20 millis', patterns }: { readonly interval?: Duration.Input; readonly patterns?: Partial<Record<typeof Pattern.Type, readonly number[]>> } = {}) =>
        this.toLayer(
            Effect.map(Ref.make(-Infinity), (last) => {
                const pulses = { ...defaults, ...patterns };
                return Effect.fnUntraced(function* ({ pattern = 'alignment', silent = false }) {
                    const now = yield* Clock.currentTimeMillis;
                    const admitted = yield* Ref.modify(last, (previous) => (silent || now - previous < Duration.toMillis(Duration.fromInputUnsafe(interval)) ? [false, previous] : [true, now]));
                    yield* Effect.sync(() => admitted && 'vibrate' in navigator && navigator.vibrate([...pulses[pattern]]));
                    return Component.noop;
                });
            }),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Haptic };
