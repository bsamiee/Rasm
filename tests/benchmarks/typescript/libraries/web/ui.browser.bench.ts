import { Workload } from '@rasm/bench/workload';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Array, Effect, identity, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROWS = [100, 10_000];

const LABEL = 'Drawing sheets';

const Sheets = Listbox.of(Schema.String);

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const painted = (node: HTMLElement) => Effect.promise(() => Promise.resolve()).pipe(Effect.map(() => ({ rows: node.querySelectorAll('[role="option"]').length, first: node.querySelector('[role="option"]')?.textContent ?? '', height: node.scrollHeight })));

const leading = (items: ReturnType<typeof sheets>) => `${Array.headNonEmpty(items).label}${Array.headNonEmpty(items).description}`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-ui', () => {
    it('listbox mount and keyed reorder through layout', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                ROWS,
                Effect.fnUntraced(function* (count: number) {
                    const forward = sheets(count);
                    const node = yield* container;
                    const root = yield* BrowserHost.mountEffect(Sheets, { label: LABEL, items: forward }, node, { head: false, key: `reorder-${count}` });
                    yield* painted(node);
                    return [count, { count, forward, reversed: Array.reverse(forward), node, root }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('listbox.mount rows', {
                        work: ({ forward }) =>
                            Effect.gen(function* () {
                                const node = yield* container;
                                yield* BrowserHost.mountEffect(Sheets, { label: LABEL, items: forward }, node, { head: false });
                                return yield* painted(node);
                            }).pipe(Effect.scoped, run),
                        verify: ({ rows, first, height }, { count, forward }) => {
                            assert.deepStrictEqual([rows, first], [count, leading(forward)]);
                            assert.isAbove(height, 0);
                        },
                        cost: identity,
                    }),
                    workload('listbox.setProps rows', {
                        work: ({ root, node, forward, reversed }) =>
                            Effect.gen(function* () {
                                root.setProps({ label: LABEL, items: reversed });
                                const flipped = yield* painted(node);
                                root.setProps({ label: LABEL, items: forward });
                                return { flipped, restored: yield* painted(node) };
                            }).pipe(run),
                        verify: ({ flipped, restored }, { count, forward, reversed }) => {
                            assert.deepStrictEqual([flipped.rows, flipped.first, restored.rows, restored.first], [count, leading(reversed), count, leading(forward)]);
                            assert.strictEqual(flipped.height, restored.height);
                        },
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
