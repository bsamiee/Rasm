import { BlobServiceClient } from '@azure/storage-blob';
import { assert, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { AzuriteContainer } from '@testcontainers/azurite';
import { Array, ByteSize, Context, Effect, Layer, Record, Stream } from 'effect';
import { FetchHttpClient } from 'effect/http';
import manifest from '#/package.json' with { type: 'json' };
import { signingCases } from '#/signing-cases';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

class BlobService extends Context.Service<BlobService, BlobServiceClient>()('@rasm/test-object-storage/providers/azure.test/BlobService') {}

// --- [FIXTURES] ------------------------------------------------------------------------

const azurite = Layer.effect(
    BlobService,
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(Effect.promise(() => new AzuriteContainer(manifest.nx.metadata.docker.images.azurite).withInMemoryPersistence().withSkipApiVersionCheck().start()));
        return BlobServiceClient.fromConnectionString(container.getConnectionString());
    }),
);
const azure = Layer.unwrap(
    BlobService.use((service) =>
        Effect.map(
            Effect.promise(() => service.createContainer('objects')),
            ({ containerClient }) => Azure.layer({ containerClient }),
        ),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const observe = Effect.fnUntraced(function* (prefix: string) {
    const container = (yield* BlobService).getContainerClient('objects');
    const names = yield* Effect.promise(() => globalThis.Array.fromAsync(container.listBlobsFlat({ prefix }), ({ name }) => name));
    const entries = yield* Effect.forEach(names, (name) =>
        Effect.promise(async () => {
            const { etag } = await container.getBlobClient(name).getProperties();
            return [name, { body: new Uint8Array(await container.getBlobClient(name).downloadToBuffer()), etag }] as const;
        }),
    );
    return Record.fromEntries(entries);
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(azure.pipe(Layer.provideMerge(azurite), Layer.merge(FetchHttpClient.layer)), { excludeTestServices: true })('Azure Blob Storage', (it) => {
    storageCases(it, { invalidKeys: ['', '.', '..', 'x/../a', 'x/./a'], observe });

    signingCases(it);

    it.effect(
        'lets every writer of a large object through, or says that another overtook it',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const pieces = Array.makeBy(2, () => new Uint8Array(6 * 1024 * 1024));
            const [stored, failures] = yield* Effect.partition([1, 2, 3], (writer) => storage.put('overtaken', Stream.fromIterable(pieces.map((piece) => piece.fill(writer)))), { concurrency: 'unbounded' });
            assert.isNotEmpty(stored);
            assert.deepStrictEqual(Array.dedupe(failures.map(({ reason }) => reason._tag)), Array.isReadonlyArrayEmpty(failures) ? [] : ['PreconditionFailed']);
        }),
    );

    it.effect(
        'refuses to sign an upload for a size, which no signed URL of Azure limits, and says to leave it out',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const target = PresignedUrl.Request.cases.PutObject.make({ key: 'signed/sized.txt' });
            const { reason, message } = yield* Effect.flip(storage.sign(target, { size: ByteSize.bytes(4) }));
            assert.strictEqual(reason._tag, 'Unsupported');
            assert.include(message, 'leave size out');
            assert.strictEqual((yield* storage.sign(target)).method, 'PUT');
        }),
    );

    it.effect(
        'refuses to sign a multipart request, which Azure has no form of',
        Effect.fnUntraced(function* () {
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(PresignedUrl.Request.cases.CreateMultipartUpload.make({ key: 'k' }))));
            assert.strictEqual(error.reason._tag, 'Unsupported');
        }),
    );

    it.effect(
        'reports a missing container as unavailable storage',
        Effect.fnUntraced(function* () {
            const service = yield* BlobService;
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.get('k'))).pipe(Effect.provide(Azure.layer({ containerClient: service.getContainerClient('absent') })));
            assert.strictEqual(error.reason._tag, 'Unavailable');
        }),
    );
});
