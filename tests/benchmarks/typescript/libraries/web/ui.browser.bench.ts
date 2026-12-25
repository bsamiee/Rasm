import { Workload } from '@rasm/bench/workload';
import { Collection } from '@rasm/web-ui/collection';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const ROWS = [100, 10_000];

// --- [OPERATIONS] ----------------------------------------------------------------------

const readRows = (node: HTMLElement) => Effect.promise(() => Promise.resolve()).pipe(Effect.map(() => ({ rows: node.querySelectorAll('[role="listitem"]').length, first: node.querySelector('[role="listitem"]')?.textContent ?? '', height: node.scrollHeight })));

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Schema.Struct({ id: Schema.String, title: Schema.String, level: Schema.Int });

const Sheets = Collection.of(Sheet, { key: 'id', title: 'title' });

const SheetList = Html.component({ name: 'SheetList', props: Schema.Struct({ items: Schema.Array(Sheet) }), model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => Sheets(h, { label: 'Drawing sheets', items: h.props.items }),
});

const makeSheets = (count: number) => Array.makeBy(count, (index) => Sheet.make({ id: `sheet-${index}`, title: `Sheet A-${100 + index}`, level: (index % 40) + 1 }));

const container = Effect.acquireRelease(
    Effect.sync(() => {
        const node = document.createElement('div');
        node.style.inlineSize = '480px';
        document.body.append(node);
        return node;
    }),
    (node) => Effect.sync(() => node.remove()),
);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/web-ui', () => {
    it('collection mount and keyed reorder through layout', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                ROWS,
                Effect.fnUntraced(function* (count: number) {
                    const forward = { items: makeSheets(count) };
                    const node = yield* container;
                    const root = yield* BrowserHost.mountEffect(SheetList, forward, node, { head: false, key: `reorder-${count}` });
                    yield* readRows(node);
                    return [count, { forward, reversed: { items: Array.reverse(forward.items) }, node, root }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('collection.mount rows', {
                        work: ({ forward }) =>
                            Effect.gen(function* () {
                                const node = yield* container;
                                yield* BrowserHost.mountEffect(SheetList, forward, node, { head: false });
                                return yield* readRows(node);
                            }).pipe(Effect.scoped, run),
                        verify: ({ rows, first, height }, { forward }) => {
                            assert.strictEqual(rows, forward.items.length);
                            assert.include(first, forward.items[0].title);
                            assert.isAbove(height, 0);
                        },
                    }),
                    workload('collection.setProps rows', {
                        work: ({ root, node, forward, reversed }) =>
                            Effect.gen(function* () {
                                root.setProps(reversed);
                                const flipped = yield* readRows(node);
                                root.setProps(forward);
                                return { flipped, restored: yield* readRows(node) };
                            }).pipe(run),
                        verify: ({ flipped, restored }, { forward, reversed }) => {
                            assert.deepStrictEqual([flipped.rows, restored.rows], [reversed.items.length, forward.items.length]);
                            assert.include(flipped.first, reversed.items[0].title);
                            assert.include(restored.first, forward.items[0].title);
                            assert.strictEqual(flipped.height, restored.height);
                        },
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
