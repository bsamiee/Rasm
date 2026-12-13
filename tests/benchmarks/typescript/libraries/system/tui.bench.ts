import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { TuiHarness } from '@rasm/tui/harness';
import { List } from '@rasm/tui/widgets/list';
import { Array, Effect } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1000, 100_000);
const HEIGHT = 20;
const QUERY = 'cobalt glass';
const MATERIALS = ['amber', 'bronze', 'cobalt', 'copper', 'granite', 'jade', 'marble', 'onyx', 'quartz', 'slate'];
const FINISHES = ['stone', 'clay', 'glass', 'plate', 'tile', 'panel'];

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/tui', () => {
    it('List ranking and virtualized placement', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const rows = yield* Effect.forEach(SIZES, (count) =>
                Effect.gen(function* () {
                    const source = random.fork(`items-${count}`);
                    const items = Array.makeBy(count, (index) => ({ id: `item-${index}`, label: `${source.pick(MATERIALS)} ${source.pick(FINISHES)} ${index}`, detail: `bay ${source.int(1, 40)}` }));
                    const play = TuiHarness.play(List, { items: AsyncResult.success(items), filter: { placeholder: 'Filter stock' } }, { width: 100, height: HEIGHT + 6, depth: 24 });
                    const [filtered, placed, scrolled] = yield* Effect.all([play, play, play]);
                    const drive = ({ root }: typeof filtered, message: Parameters<(typeof filtered)['root']['root']['send']>[0], shown: Locator.Locator) =>
                        run(
                            Effect.suspend(() => {
                                root.root.send(message);
                                return root.expect(shown).toExist();
                            }).pipe(Effect.andThen(Effect.sync(() => root.root.model()))),
                        );
                    yield* Effect.forEach(
                        [filtered, placed, scrolled],
                        ({ root }) =>
                            Effect.suspend(() => {
                                root.root.send({ _tag: 'Resized', height: HEIGHT });
                                return root.expect(Locator.tag('box')).toExist();
                            }),
                        { discard: true },
                    );
                    return [
                        BenchmarkCase.async(bench, `list.Queried ${count} items`, {
                            work: () => drive(filtered, { _tag: 'Queried', query: QUERY }, Locator.tag('box')),
                            validate: (model) => assert.deepStrictEqual([model?.query, model?.cursor, model?.viewport.offset], [QUERY, 0, 0]),
                        }),
                        BenchmarkCase.async(bench, `list.Picked ${count} items`, {
                            work: () => drive(placed, { _tag: 'Picked', index: count - 1 }, Locator.text(Array.getUnsafe(items, count - 1).label)),
                            validate: (model) => {
                                assert.strictEqual(model?.cursor, count - 1);
                                assert.strictEqual(model?.viewport.offset, count - HEIGHT);
                            },
                        }),
                        BenchmarkCase.async(bench, `list.Scrolled ${count} items`, {
                            work: () => drive(scrolled, { _tag: 'Scrolled', start: count / 2 }, Locator.text(Array.getUnsafe(items, count / 2).label)),
                            validate: (model) => assert.strictEqual(model?.viewport.offset, count / 2),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
