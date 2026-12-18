import { Engine } from '@rasm/claude-harness/session/engine';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { ThemeKey } from 'claude-code';
import { Array, Cause, Clock, Context, Data, Effect, HashMap, Number, Option, Predicate, Stream, Struct, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Label = (typeof LABELS)[number];
type Line = readonly (string | { readonly text: string; readonly color: ThemeKey })[];
type Mark = { readonly line: Line; readonly color: ThemeKey };
type Outcome = Data.TaggedEnum<{
    Captured: { readonly changes: Line };
    Promoted: { readonly file: string };
    Recalled: { readonly count: number };
    Skipped: object;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABELS = ['updating memory', 'dreaming'] as const;
const RUNNING: ThemeKey = 'remember';

// --- [MODELS] --------------------------------------------------------------------------

const Outcome = Data.taggedEnum<Outcome>();
const markOf = Outcome.$match({
    Captured: ({ changes }): Mark => ({ line: ['memory ', ...changes], color: 'success' }),
    Promoted: ({ file }): Mark => ({ line: [`rule promoted to ${file}`], color: 'merged' }),
    Recalled: ({ count }): Mark => ({ line: [`memory cued ${count}`], color: 'suggestion' }),
    Skipped: (): Mark => ({ line: ['memory unchanged'], color: 'inactive' }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const plain = (line: Line): string => line.map((run) => (Predicate.isString(run) ? run : run.text)).join('');
const join = (lines: readonly Line[], separator: string): Option.Option<Line> => Array.match(lines, { onEmpty: Option.none<Line>, onNonEmpty: (held) => Option.some(Array.intersperse(held, [separator]).flat()) });

// --- [SERVICES] ------------------------------------------------------------------------

class Activity extends Context.Service<Activity>()('@rasm/dreamweave/hooks/state/activity', {
    make: Effect.all([Engine, Ui, SubscriptionRef.make({ running: HashMap.empty<Label, number>(), last: Option.none<Outcome>(), notices: HashMap.empty<string, Line>() })]).pipe(
        Effect.map(
            ([engine, ui, state]) =>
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
                    notice: (line: Line) =>
                        Clock.currentTimeMillis.pipe(
                            Effect.flatMap((now) =>
                                SubscriptionRef.modify(state, (held) => {
                                    const id = `${now}-${HashMap.size(held.notices)}`;
                                    return [id, { ...held, notices: HashMap.set(held.notices, id, line) }] as const;
                                }),
                            ),
                            Effect.flatMap(ui.placed.place),
                            Effect.map(Struct.get('isPlaced')),
                            Effect.tapError((error) => Effect.logWarning('notice not placed', Cause.fail(error))),
                            Effect.orElseSucceed(() => false),
                            Effect.flatMap((isPlaced) => (isPlaced ? Effect.void : engine.deliver(Engine.Delivery.Transcript({ text: plain(line) })))),
                        ),
                    stream: SubscriptionRef.changes(state).pipe(
                        Stream.map(({ running, last, notices }) => ({ marks: [...LABELS.filter((label) => HashMap.has(running, label)).map((text): Mark => ({ line: [text], color: RUNNING })), ...Option.toArray(Option.map(last, markOf))], notices })),
                        Stream.changes,
                    ),
                }) as const,
        ),
    ),
}) {
    static readonly Outcome = Outcome;
    static readonly plain = plain;
    static readonly join = join;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Activity };
