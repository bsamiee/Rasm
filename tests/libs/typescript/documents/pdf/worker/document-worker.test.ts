import { layer as nodeFileSystemLayer } from '@effect/platform-node/NodeFileSystem';
import { layer as nodeWorkerLayer } from '@effect/platform-node/NodeWorker';
import { assert, layer } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { Document } from '@rasm/pdf/document';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { DocumentWorker } from '@rasm/pdf/worker/document-worker';
import { Runner } from '@rasm/pdf/worker/runner.node';
import { Effect, FileSystem, Layer, Stream } from 'effect';
import { Image } from 'mupdf';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(DocumentWorker, DocumentWorker.make({ size: 1 })).pipe(Layer.provide(nodeWorkerLayer(Runner.spawn)), Layer.merge(nodeFileSystemLayer)), { excludeTestServices: true })('DocumentWorker', (it) => {
    it.effect(
        'reads, draws, searches, and saves a document it holds',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const handle = yield* worker.open(yield* samplePdf({ width: 288, height: 72, lines: ['Worker payload'] }, {}));
            const [layout, { boundaries }, bitmap, png, matches, saved] = yield* Effect.all([
                handle.extract(0),
                handle.inspect(0),
                handle.render(0, { resolution: 144, colorSpace: 'RGB' }),
                handle.encode(0, { resolution: 72, colorSpace: 'RGB' }, Raster.Format.cases.Png.make({})),
                Stream.runCollect(handle.search('payload')),
                handle.save(),
            ]);
            assert.deepStrictEqual([handle.pages, layout.text().trim(), boundaries.MediaBox.width, bitmap.width, bitmap.height], [2, 'Worker payload', 288, 576, 144]);
            const image = yield* Document.acquire(() => new Image(png), 'worker image');
            const read = yield* qpdf(saved);
            assert.deepStrictEqual([image.getWidth(), image.getHeight(), matches.map(({ page }) => page), read('pages', 0, 'object', '/MediaBox'), read('pages', 2)], [288, 72, [0], [0, 0, 288, 72], undefined]);
        }),
    );

    it.effect(
        'opens a file by its path',
        Effect.fnUntraced(function* () {
            const files = yield* FileSystem.FileSystem;
            const path = yield* files.makeTempFileScoped({ suffix: '.pdf' });
            yield* files.writeFile(path, yield* samplePdf({}, {}));
            const worker = yield* DocumentWorker;
            assert.strictEqual((yield* worker.open(path)).pages, 2);
        }),
    );

    it.effect(
        'carries the reason for refusing a source and serves the next one',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const plain = yield* samplePdf({});
            const locked = yield* Encryption.protect(plain, { userPassword: 'user', ownerPassword: 'owner' });
            const refusals = yield* Effect.forEach([worker.open(new Uint8Array([1, 2, 3])), worker.open(new Blob([new Uint8Array(plain)])), worker.open(locked), worker.open(locked, 'wrong')], Effect.flip);
            assert.containSubset(refusals, [{ reason: { _tag: 'Malformed' } }, { reason: { _tag: 'Unsupported', engine: 'mupdf' } }, { reason: { _tag: 'PasswordRequired' } }, { reason: { _tag: 'PasswordRejected' } }]);
            assert.strictEqual((yield* worker.open(locked, 'user')).pages, 1);
        }),
    );

    it.effect(
        'refuses a page the document lacks and recognition without a recognizer',
        Effect.fnUntraced(function* () {
            const worker = yield* DocumentWorker;
            const handle = yield* worker.open(yield* samplePdf({}));
            const refusals = yield* Effect.all([Effect.flip(handle.extract(9)), handle.recognize({ resolution: 72, languages: [new Intl.Locale('en')] }).pipe(Stream.runDrain, Effect.flip)]);
            assert.containSubset(refusals, [{ _tag: 'NoSuchElementError' }, { reason: { _tag: 'Missing' }, subject: 'recognizer' }]);
        }),
    );
});
