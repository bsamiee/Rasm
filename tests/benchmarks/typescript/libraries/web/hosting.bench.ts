import { Workload } from '@rasm/bench/workload';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Array, Effect, Layer, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpServerResponse } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Sheets = Listbox.of(Schema.String);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-hosting', () => {
    it('server rendering of a list page', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Renderer.make(() => Effect.succeed('<!DOCTYPE html><html><head><meta charset="utf-8"></head><body><div id="app"><!--app-html--></div></body></html>'), { budget: '1 minute' }).pipe(Layer.effect(Renderer), Layer.merge(SecureRandom.layerWebCrypto), Layer.build));
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    [10, 1000].map((count) => [count, Array.makeBy(count, (index) => ({ value: `sheet-${index}`, label: `Sheet <${index}>`, description: `Level ${index % 40}` }))] as const),
                    (workload) => [
                        workload('Renderer.render rows', {
                            work: (items) => run(Renderer.render(Sheets, { label: 'Drawing sheets', items }).pipe(Effect.flatMap((response) => Effect.promise(() => HttpServerResponse.toWeb(response).text())))),
                            verify: (html, items) => {
                                assert.strictEqual(html.match(/\brole="option"/gv)?.length, items.length);
                                assert.deepStrictEqual(
                                    Array.fromIterable(html.matchAll(/>Sheet &lt;(?<index>\d+)&gt;</gv)).map(({ groups }) => groups?.['index']),
                                    items.map((_, index) => String(index)),
                                );
                                assert.notInclude(html, '<!--app-html-->');
                            },
                        }),
                    ],
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
