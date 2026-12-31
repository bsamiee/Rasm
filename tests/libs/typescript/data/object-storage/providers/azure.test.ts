import { Buffer } from 'node:buffer';
import { buffer } from 'node:stream/consumers';
import { BlobServiceClient } from '@azure/storage-blob';
import { assert, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Container } from '@rasm/testing/server/container';
import { AzuriteContainer } from '@testcontainers/azurite';
import { Array, ByteSize, Context, Effect, Layer, Stream, UndefinedOr } from 'effect';
import { FetchHttpClient } from 'effect/http';
import manifest from '#/package.json' with { type: 'json' };
import { signingCases } from '#/signing-cases';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

class BlobService extends Context.Service<BlobService, BlobServiceClient>()('@rasm/test-object-storage/providers/azure.test/BlobService') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observe = Effect.fnUntraced(function* (prefix: string) {
    const container = (yield* BlobService).getContainerClient('objects');
    return yield* Effect.promise(() =>
        globalThis.Array.fromAsync(container.listBlobsFlat({ prefix }), async ({ name }) => {
            const { etag, readableStreamBody } = await container.getBlobClient(name).download();
            return { key: name, body: await buffer(UndefinedOr.getOrThrow(readableStreamBody)), etag };
        }),
    );
});

// --- [FIXTURES] ------------------------------------------------------------------------

const azurite = Layer.effect(
    BlobService,
    Effect.gen(function* () {
        const container = yield* Container.start(() => new AzuriteContainer(manifest.nx.metadata.docker.images.azurite).withInMemoryPersistence().withSkipApiVersionCheck());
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

// --- [TESTS] ---------------------------------------------------------------------------

layer(azure.pipe(Layer.provideMerge(azurite), Layer.merge(FetchHttpClient.layer)), { excludeTestServices: true })('Azure Blob Storage', (it) => {
    storageCases(it, { invalidKeys: ['', '.', '..', 'x/../a', 'x/./a'], observe });

    signingCases(it);

    it.effect(
        'lets every writer of a large object through, or says that another overtook it',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const [stored, failures] = yield* Effect.partition(
                [1, 2, 3],
                (writer) => {
                    const piece = Buffer.alloc(6 * 1024 * 1024, writer);
                    return Effect.map(storage.put('overtaken', Stream.make(piece, piece)), ({ etag }) => ({ etag, piece }));
                },
                { concurrency: 'unbounded' },
            );
            const { body, etag } = Array.getUnsafe(yield* observe('overtaken'), 0);
            const { piece } = yield* Effect.fromOption(Array.findFirst(stored, (writer) => writer.etag === etag));
            assert.isTrue(body.equals(Buffer.concat([piece, piece])));
            assert.deepStrictEqual(
                failures.map(({ reason }) => reason._tag),
                failures.map(() => 'PreconditionFailed'),
            );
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
