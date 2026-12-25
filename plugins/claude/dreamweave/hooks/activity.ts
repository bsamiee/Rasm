import { Engine } from '@rasm/claude-mods/session/engine';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { ThemeKey } from 'claude-code';
import { Array, Cause, Context, Effect, HashMap, Layer, Option, Predicate, Stream, Struct, SubscriptionRef } from 'effect';
import { SecureRandom } from 'effect/crypto';

// --- [TYPES] ---------------------------------------------------------------------------

type Line = readonly (string | { readonly text: string; readonly color: ThemeKey })[];
type Mark = { readonly line: Line; readonly color: ThemeKey };

const toText = (line: Line): string => line.map((run) => (Predicate.isString(run) ? run : run.text)).join('');

class Activity extends Context.Service<Activity>()('@rasm/dreamweave/hooks/activity', {
    make: Effect.gen(function* () {
        const [engine, ui, random, state] = yield* Effect.all([Engine, Ui, SecureRandom.SecureRandom, SubscriptionRef.make({ running: HashMap.empty<string, number>(), last: Option.none<Mark>(), notices: HashMap.empty<string, Line>() })]);
        const count = (label: string, delta: number) => SubscriptionRef.update(state, (current) => ({ ...current, running: HashMap.modifyAt(current.running, label, (runs) => Option.liftPredicate(Option.getOrElse(runs, () => 0) + delta, (remaining) => remaining > 0)) }));
        return {
            track: (label: string) => Effect.acquireRelease(count(label, 1), () => count(label, -1)),
            report: (last: Option.Option<Mark>) => SubscriptionRef.update(state, (current) => ({ ...current, last })),
            notice: Effect.fnUntraced(function* (line: Line) {
                const id = yield* random.uuidV7();
                yield* SubscriptionRef.update(state, (current) => ({ ...current, notices: HashMap.set(current.notices, id, line) }));
                const isPlaced = yield* ui.place(id).pipe(
                    Effect.map(Struct.get('isPlaced')),
                    Effect.tapError((error) => Effect.logWarning('notice not placed', Cause.fail(error))),
                    Effect.orElseSucceed(() => false),
                );
                yield* isPlaced ? Effect.void : engine.ui.log(toText(line));
            }),
            state: state.pipe(
                SubscriptionRef.changes,
                Stream.map(({ running, last, notices }) => ({ notices, marks: [...running.pipe(HashMap.keys, Array.fromIterable).map((label): Mark => ({ line: [label], color: 'remember' })), ...Option.toArray(last)] })),
            ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly toText = toText;
    static readonly join = (lines: readonly Line[], separator: string): Option.Option<Line> => Option.map(Option.liftPredicate(lines, Array.isReadonlyArrayNonEmpty), (texts) => Array.intersperse(texts, [separator]).flat());
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Activity };
