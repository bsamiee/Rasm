import { Workload } from '@rasm/bench/workload';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Array, Effect, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const ROWS = [100, 10_000];

// --- [OPERATIONS] ----------------------------------------------------------------------

const readListbox = (node: HTMLElement) => Effect.promise(() => Promise.resolve()).pipe(Effect.map(() => ({ rows: node.querySelectorAll('[role="option"]').length, first: node.querySelector('[role="option"]')?.textContent ?? '', height: node.scrollHeight })));

const firstRowText = ({ items: [{ label, description }] }: { readonly items: ReturnType<typeof sheets> }) => `${label}${description}`;

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheets = Listbox.of(Schema.String);
const sheets = (count: number) => Array.makeBy(count, (index) => ({ value: `sheet-${index}`, label: `Sheet A-${100 + index}`, description: `Level ${(index % 40) + 1}` }));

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
    it('listbox mount and keyed reorder through layout', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                ROWS,
                Effect.fnUntraced(function* (count: number) {
                    const forward = { label: 'Drawing sheets', items: sheets(count) };
                    const node = yield* container;
                    const root = yield* BrowserHost.mountEffect(Sheets, forward, node, { head: false, key: `reorder-${count}` });
                    yield* readListbox(node);
                    return [count, { forward, reversed: { ...forward, items: Array.reverse(forward.items) }, node, root }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('listbox.mount rows', {
                        work: ({ forward }) =>
                            Effect.gen(function* () {
                                const node = yield* container;
                                yield* BrowserHost.mountEffect(Sheets, forward, node, { head: false });
                                return yield* readListbox(node);
                            }).pipe(Effect.scoped, run),
                        verify: ({ rows, first, height }, { forward }) => {
                            assert.deepStrictEqual([rows, first], [forward.items.length, firstRowText(forward)]);
                            assert.isAbove(height, 0);
                        },
                    }),
                    workload('listbox.setProps rows', {
                        work: ({ root, node, forward, reversed }) =>
                            Effect.gen(function* () {
                                root.setProps(reversed);
                                const flipped = yield* readListbox(node);
                                root.setProps(forward);
                                return { flipped, restored: yield* readListbox(node) };
                            }).pipe(run),
                        verify: ({ flipped, restored }, { forward, reversed }) => {
                            assert.deepStrictEqual([flipped.rows, flipped.first, restored.rows, restored.first], [reversed.items.length, firstRowText(reversed), forward.items.length, firstRowText(forward)]);
                            assert.strictEqual(flipped.height, restored.height);
                        },
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
