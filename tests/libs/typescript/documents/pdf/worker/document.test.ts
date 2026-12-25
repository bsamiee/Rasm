import { layer as nodeFileSystemLayer } from '@effect/platform-node/NodeFileSystem';
import { layer as nodeWorkerLayer } from '@effect/platform-node/NodeWorker';
import { assert, layer } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import type { PdfDocument } from '@rasm/pdf/document';
import { DocumentWorker } from '@rasm/pdf/worker/document';
import { NodeRunner } from '@rasm/pdf/worker/runner.node';
import { Effect, FileSystem, Layer, Stream } from 'effect';
import { Image } from 'mupdf';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const written = Effect.flatMap((document: PdfDocument) => document.save());

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(DocumentWorker, DocumentWorker.make({ size: 1 })).pipe(Layer.provide(nodeWorkerLayer(NodeRunner.spawn)), Layer.merge(nodeFileSystemLayer)), { excludeTestServices: true })('DocumentWorker', (it) => {
    it.effect(
        'reads, draws, searches, and saves a document it holds',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const handle = yield* worker.open(yield* written(samplePdf({}, { width: 288, height: 72, lines: ['Worker payload'] })));
            const [layout, { boundaries }, bitmap, png, matches, saved] = yield* Effect.all([handle.extract(1), handle.inspect(1), handle.render(1, { resolution: 144 }), handle.encode(1, { resolution: 72 }, Raster.Format.cases.Png.make({})), Stream.runCollect(handle.search('payload')), handle.save()]);
            assert.deepStrictEqual([handle.pages, layout.text.trim(), boundaries.MediaBox.width, bitmap.width, bitmap.height], [2, 'Worker payload', 288, 576, 144]);
            const image = new Image(png);
            const read = yield* readWithQpdf(saved);
            assert.deepStrictEqual([image.getWidth(), image.getHeight(), matches.map(({ page }) => page), read('pages', 1, 'object', '/MediaBox'), read('pages', 2)], [288, 72, [1], [0, 0, 288, 72], undefined]);
        }),
    );

    it.effect(
        'opens a file by its path',
        Effect.fnUntraced(function* () {
            const files = yield* FileSystem.FileSystem;
            const path = yield* files.makeTempFileScoped({ suffix: '.pdf' });
            yield* files.writeFile(path, yield* written(samplePdf({}, {})));
            const worker = yield* DocumentWorker;
            assert.strictEqual((yield* worker.open(path)).pages, 2);
        }),
    );

    it.effect(
        'leaves the bytes it is given to their owner, and forgets a document once its scope ends',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const bytes = yield* written(samplePdf({}));
            const size = bytes.length;
            const closed = yield* Effect.scoped(worker.open(bytes));
            const refusal = yield* Effect.flip(closed.extract(0));
            assert.strictEqual(bytes.length, size);
            assert.containSubset(refusal, { reason: { _tag: 'Missing' } });
        }),
    );

    it.effect(
        'carries the reason for refusing a source and serves the next one',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const document = yield* samplePdf({});
            const plain = yield* document.save();
            const locked = yield* document.save({ protection: { userPassword: 'user', ownerPassword: 'owner' } });
            const refusals = yield* Effect.forEach([worker.open(new Uint8Array([1, 2, 3])), worker.open(new Blob([new Uint8Array(plain)])), worker.open(locked), worker.open(locked, 'wrong')], Effect.flip);
            assert.containSubset(refusals, [{ reason: { _tag: 'Malformed' } }, { reason: { _tag: 'Unsupported', engine: 'mupdf' } }, { reason: { _tag: 'PasswordRequired' } }, { reason: { _tag: 'PasswordRejected' } }]);
            assert.strictEqual((yield* worker.open(locked, 'user')).pages, 1);
        }),
    );

    it.effect(
        'refuses a page the document lacks and recognition without a recognizer',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const handle = yield* worker.open(yield* written(samplePdf({})));
            const refusals = yield* Effect.all([Effect.flip(handle.extract(9)), handle.makeSearchable({ resolution: 72, languages: [new Intl.Locale('en')] }).pipe(Stream.runDrain, Effect.flip)]);
            assert.containSubset(refusals, [
                { reason: { _tag: 'Missing' }, subject: 'page index 9 of 1 pages' },
                { reason: { _tag: 'Missing' }, subject: 'recognizer' },
            ]);
        }),
    );
});
