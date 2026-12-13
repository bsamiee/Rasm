import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Array, Effect, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(100, 10_000);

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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-ui', () => {
    it('Listbox mount, flush, and layout', async ({ bench }) => {
        const rows = Array.map(SIZES, (count) => {
            const items = sheets(count);
            return [
                BenchmarkCase.async(bench, `listbox.mount ${count} rows`, {
                    work: () =>
                        Effect.gen(function* () {
                            const node = yield* container;
                            yield* BrowserHost.mountEffect(Sheets, { label: LABEL, items }, node, { head: false });
                            return yield* painted(node);
                        }).pipe(Effect.scoped, Effect.runPromise),
                    validate: ({ rows: mounted, first, height }) => {
                        assert.strictEqual(mounted, count);
                        assert.strictEqual(first, `${Array.headNonEmpty(items).label}${Array.headNonEmpty(items).description}`);
                        assert.isAbove(height, 0);
                    },
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('Listbox keyed reorder through setProps, flush, and layout', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const rows = yield* Effect.all(
                Array.map(SIZES, (count) =>
                    Effect.gen(function* () {
                        const forward = sheets(count);
                        const reversed = Array.reverse(forward);
                        const node = yield* container;
                        const root = yield* BrowserHost.mountEffect(Sheets, { label: LABEL, items: forward }, node, { head: false, key: `reorder-${count}` });
                        yield* painted(node);
                        return [
                            BenchmarkCase.async(bench, `listbox.setProps ${count} rows`, {
                                work: () =>
                                    Effect.gen(function* () {
                                        root.setProps({ label: LABEL, items: reversed });
                                        const flipped = yield* painted(node);
                                        root.setProps({ label: LABEL, items: forward });
                                        return { flipped, restored: yield* painted(node) };
                                    }).pipe(run),
                                validate: ({ flipped, restored }) => {
                                    assert.deepInclude(flipped, { rows: count, first: `${Array.headNonEmpty(reversed).label}${Array.headNonEmpty(reversed).description}` });
                                    assert.deepInclude(restored, { rows: count, first: `${Array.headNonEmpty(forward).label}${Array.headNonEmpty(forward).description}` });
                                    assert.strictEqual(flipped.height, restored.height);
                                },
                            }),
                        ];
                    }),
                ),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
