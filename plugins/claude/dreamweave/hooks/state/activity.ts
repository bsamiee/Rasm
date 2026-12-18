import type { ThemeKey } from 'claude-code';
import { Array, Context, Data, Effect, Equivalence, HashMap, Number, Option, Stream, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Label = (typeof LABELS)[number];
type Mark = { readonly text: string; readonly color: ThemeKey };
type Outcome = Data.TaggedEnum<{
    Captured: { readonly changes: string };
    Promoted: { readonly file: string };
    Recalled: { readonly count: number };
    Skipped: object;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABELS = ['updating memory', 'dreaming'] as const;
const RUNNING: ThemeKey = 'remember';
const SAME_MARKS = Array.makeEquivalence<Mark>(Equivalence.Struct({ text: Equivalence.strictEqual<string>(), color: Equivalence.strictEqual<ThemeKey>() }));

// --- [MODELS] --------------------------------------------------------------------------

const Outcome = Data.taggedEnum<Outcome>();
const markOf = Outcome.$match({
    Captured: ({ changes }): Mark => ({ text: `memory ${changes}`, color: 'success' }),
    Promoted: ({ file }): Mark => ({ text: `rule promoted to ${file}`, color: 'merged' }),
    Recalled: ({ count }): Mark => ({ text: `memory cued ${count}`, color: 'suggestion' }),
    Skipped: (): Mark => ({ text: 'memory unchanged', color: 'inactive' }),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Activity extends Context.Service<Activity>()('@rasm/dreamweave/hooks/state/activity', {
    make: SubscriptionRef.make({ running: HashMap.empty<Label, number>(), last: Option.none<Outcome>() }).pipe(
        Effect.map(
            (state) =>
                ({
                    track: <A, E, R>(label: Label, effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
                        Effect.uninterruptibleMask((restore) =>
                            SubscriptionRef.update(state, (held) => ({ ...held, running: HashMap.modifyAt(held.running, label, (current) => Option.some(Option.getOrElse(current, () => 0) + 1)) })).pipe(
                                Effect.andThen(
                                    restore(effect).pipe(
                                        Effect.ensuring(
                                            SubscriptionRef.update(state, (held) => ({
                                                ...held,
                                                running: HashMap.modifyAt(held.running, label, (current) =>
                                                    current.pipe(
                                                        Option.map(Number.decrement),
                                                        Option.filter((next) => next > 0),
                                                    ),
                                                ),
                                            })),
                                        ),
                                    ),
                                ),
                            ),
                        ),
                    report: (last: Option.Option<Outcome>) => SubscriptionRef.update(state, (held) => ({ ...held, last })),
                    stream: SubscriptionRef.changes(state).pipe(
                        Stream.map(({ running, last }): readonly Mark[] => [...LABELS.filter((label) => HashMap.has(running, label)).map((text) => ({ text, color: RUNNING })), ...Option.toArray(Option.map(last, markOf))]),
                        Stream.changesWith(SAME_MARKS),
                    ),
                }) as const,
        ),
    ),
}) {
    static readonly Outcome = Outcome;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Activity };
