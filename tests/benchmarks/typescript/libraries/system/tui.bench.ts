import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { Workload } from '@rasm/bench/workload';
import { playTui } from '@rasm/tui/testing/play-tui';
import { List } from '@rasm/tui/widgets/list';
import { Array, Effect } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const ROWS = 20;

// --- [FIXTURES] ------------------------------------------------------------------------

const queryMessage = { _tag: 'Queried', query: 'cobalt glass' } as const;
const MATERIALS = ['amber', 'bronze', 'cobalt', 'copper', 'granite', 'jade', 'marble', 'onyx', 'quartz', 'slate'];
const FINISHES = ['stone', 'clay', 'glass', 'plate', 'tile', 'panel'];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/tui', () => {
    it('List search', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach([1000, 10_000], (count) =>
                Effect.gen(function* () {
                    const source = random.fork(`items ${count}`);
                    const items = Array.makeBy(count, (index) => ({ id: `item-${index}`, label: `${source.pick(MATERIALS)} ${source.pick(FINISHES)} ${index}`, detail: `bay ${source.int(1, 40)}` }));
                    const { root } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(items), filter: { placeholder: 'Filter stock' } }), { width: 100, height: ROWS + 6, theme: { depth: 24 } });
                    const show = (message: Parameters<typeof root.root.send>[0], label: string, rows = 1) =>
                        Effect.suspend(() => {
                            root.root.send(message);
                            return root.expect(Locator.text(label, { exact: false })).toHaveCount(rows);
                        }).pipe(Effect.andThen(Effect.sync(() => root.root.model())));
                    const [{ label: first }] = items;
                    yield* show({ _tag: 'Resized', height: ROWS }, first);
                    return [count, { count, search: show(queryMessage, queryMessage.query, Math.min(ROWS, items.filter(({ label }) => label.startsWith(queryMessage.query)).length)).pipe(Effect.tap(show({ ...queryMessage, query: '' }, first))) }] as const;
                }),
            );
            yield* Effect.promise(() => Workload.measure(bench, inputs, (workload) => [workload('list.Queried+cleared items', { work: ({ search }) => run(search), verify: (model) => assert.deepStrictEqual([model?.query, model?.highlighted, model?.offset], [queryMessage.query, 0, 0]) })]));
        }).pipe(Effect.scoped, Effect.runPromise));
});
