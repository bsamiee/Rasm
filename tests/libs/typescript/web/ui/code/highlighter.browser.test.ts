import { layer } from '@effect/platform-browser/BrowserWorker';
import { assert, it } from '@effect/vitest';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { Effect, Layer } from 'effect';
import { RpcClient } from 'effect/rpc';
import { grammars, revisions } from '#/code/grammars';

// --- [FIXTURES] ------------------------------------------------------------------------

const readings = Effect.gen(function* () {
    const { highlight } = yield* CodeHighlighter;
    return yield* Effect.forEach([...revisions.map((code) => ['typescript', code] as const), ['css', 'a { color: red }'], ['typescript', revisions[1] ?? ''], ['unknown', 'a\nb']] as const, ([language, code]) => highlight(language, code));
});

const layerWorker = CodeHighlighter.layerWorker.pipe(Layer.provide(RpcClient.layerProtocolWorker({ size: 1 })), Layer.provide(layer(() => new Worker(new URL('./highlighter.worker.ts', import.meta.url), { type: 'module' }))));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads the same lines in a worker as on the page, through edits that open and close comments',
    Effect.fnUntraced(function* () {
        const [pageLines, workerLines] = yield* Effect.all([Effect.provide(readings, CodeHighlighter.layer({ grammars })), Effect.provide(readings, layerWorker)]);

        assert.deepStrictEqual(workerLines, pageLines);
        assert.deepStrictEqual(pageLines[0], [
            [
                ['const ', 'keyword'],
                ['a ', 'variable'],
                ['= ', 'operator'],
                ['1', 'number'],
                [';', 'punctuation'],
            ],
        ]);
    }),
);
