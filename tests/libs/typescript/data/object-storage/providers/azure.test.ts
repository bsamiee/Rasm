import { BlobServiceClient } from '@azure/storage-blob';
import { assert, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { AzuriteContainer } from '@testcontainers/azurite';
import { Context, Effect, Layer } from 'effect';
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

// --- [TESTS] ---------------------------------------------------------------------------

layer(azure.pipe(Layer.provideMerge(azurite), Layer.merge(FetchHttpClient.layer)), { excludeTestServices: true })('Azure Blob Storage', (it) => {
    storageCases(it);

    signingCases(it);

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
