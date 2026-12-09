import { Array, Context, Effect, Equivalence, HashMap, Layer, Number, Option, Stream, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Label = 'updating memory' | 'dreaming';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABELS: readonly Label[] = ['updating memory', 'dreaming'];

// --- [SERVICES] ------------------------------------------------------------------------

class Activity extends Context.Service<
    Activity,
    {
        readonly track: <A, E, R>(label: Label, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>;
        readonly stream: Stream.Stream<readonly Label[]>;
    }
>()('@rasm/dreamweave/hooks/state/activity') {
    static readonly layer = Layer.effect(
        this,
        HashMap.empty<Label, number>().pipe(
            SubscriptionRef.make,
            Effect.map((counts) => ({
                track: <A, E, R>(label: Label, effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
                    Effect.uninterruptibleMask((restore) =>
                        SubscriptionRef.update(counts, (held) => HashMap.modifyAt(held, label, (current) => Option.some(Option.getOrElse(current, () => 0) + 1))).pipe(
                            Effect.andThen(
                                Effect.ensuring(
                                    restore(effect),
                                    SubscriptionRef.update(counts, (held) =>
                                        HashMap.modifyAt(held, label, (current) =>
                                            current.pipe(
                                                Option.map(Number.decrement),
                                                Option.filter((next) => next > 0),
                                            ),
                                        ),
                                    ),
                                ),
                            ),
                        ),
                    ),
                stream: SubscriptionRef.changes(counts).pipe(
                    Stream.map((held): readonly Label[] => LABELS.filter((label) => HashMap.has(held, label))),
                    Stream.changesWith(Array.makeEquivalence(Equivalence.strictEqual<Label>())),
                ),
            })),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Activity };
