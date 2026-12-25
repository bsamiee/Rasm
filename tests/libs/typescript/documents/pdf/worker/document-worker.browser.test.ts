import { layer as browserWorkerLayer } from '@effect/platform-browser/BrowserWorker';
import { assert, layer } from '@effect/vitest';
import { DocumentWorker } from '@rasm/pdf/worker/document-worker';
import { Array, Context, Effect, Layer, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const stream = (fields: string, content: string) => `<<${fields}/Length ${content.length}>>stream\n${content}\nendstream`;
const file = (...objects: readonly string[]) => new Blob(['%PDF-1.7\n', ...objects.map((object, index) => `${index + 1} 0 obj\n${object}\nendobj\n`), 'trailer<</Root 1 0 R>>\n%%EOF']);

const FORMS = Array.makeBy(12, (level) => stream(`/Type/XObject/Subtype/Form/BBox[0 0 9 9]/Resources<</XObject<</X ${level + 8} 0 R>>>>`, '/X Do '.repeat(10)));
const DOCUMENT = file(
    '<</Type/Catalog/Pages 2 0 R>>',
    '<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2/MediaBox[0 0 200 100]>>',
    '<</Type/Page/Parent 2 0 R/Contents 5 0 R/Resources<</Font<</F<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>>>>>>>',
    '<</Type/Page/Parent 2 0 R/Contents 6 0 R/Resources<</XObject<</X 7 0 R>>>>>>',
    stream('', 'BT /F 12 Tf 20 40 Td (Off the main thread) Tj ET'),
    stream('', '/X Do'),
    ...FORMS,
    stream('/Type/XObject/Subtype/Form/BBox[0 0 9 9]', 'q Q'),
);

const workerLayer = (spawn: () => Worker) => Layer.effect(DocumentWorker, DocumentWorker.make({ size: 1 })).pipe(Layer.provide(browserWorkerLayer(spawn)));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.empty, { excludeTestServices: true })('DocumentWorker in a page', (it) => {
    it.effect(
        'reads a file in the worker the package starts',
        Effect.fnUntraced(
            function* () {
                const { open } = yield* DocumentWorker;
                const { pages, extract } = yield* open(DOCUMENT);
                assert.deepStrictEqual([pages, (yield* extract(0)).text.trim()], [2, 'Off the main thread']);
            },
            Effect.provide(workerLayer(DocumentWorker.spawn)),
        ),
    );

    it.effect(
        'ends a worker in the middle of a call once its layer closes',
        Effect.fnUntraced(function* () {
            const answered = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { open } = Context.get(yield* Layer.build(workerLayer(() => new Worker(new URL('./locked-runner.worker.ts', import.meta.url), { type: 'module' }))), DocumentWorker);
                    const { inspect } = yield* open(DOCUMENT);
                    const before = yield* Effect.timeoutOption(inspect(0), '10 seconds');
                    yield* Effect.forkScoped(Effect.exit(inspect(1)), { startImmediately: true });
                    const during = yield* Effect.timeoutOption(inspect(0), '1 second');
                    const isAlive = yield* Effect.promise(() => navigator.locks.request('document worker', { ifAvailable: true }, (lock) => lock === null));
                    return { before: Option.isSome(before), during: Option.isSome(during), isAlive };
                }),
            );
            const ended = yield* Effect.timeoutOption(
                Effect.promise((signal) => navigator.locks.request('document worker', { signal }, () => true)),
                '5 seconds',
            );
            assert.deepStrictEqual([answered, ended], [{ before: true, during: false, isAlive: true }, Option.some(true)]);
        }),
    );
});
