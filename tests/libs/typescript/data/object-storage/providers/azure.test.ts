import { Buffer } from 'node:buffer';
import { BlobServiceClient, StorageSharedKeyCredential } from '@azure/storage-blob';
import { assert, layer } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Context, Effect, Layer } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest } from 'effect/http';
import { GenericContainer } from 'testcontainers';
import manifest from '#/package.json' with { type: 'json' };
import { storageCases } from '#/storage-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { CreateMultipartUpload, GetObject, PutObject } = Presigned.Request.cases;
const ACCOUNT = { name: 'storageaccount', key: Buffer.from('storage-account-key').toString('base64') };
const PORT = 10_000;

// --- [SERVICES] ------------------------------------------------------------------------

class BlobService extends Context.Service<BlobService, BlobServiceClient>()('@rasm/test-object-storage/providers/azure.test/BlobService') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const send = (method: 'GET' | 'PUT', { url, headers }: Presigned, body?: string) =>
    HttpClient.execute(body === undefined ? HttpClientRequest.make(method)(url, { headers }) : HttpClientRequest.make(method)(url).pipe(HttpClientRequest.bodyText(body), HttpClientRequest.setHeaders(headers))).pipe(Effect.flatMap((response) => Effect.map(response.text, (text) => ({ status: response.status, text }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const azurite = Layer.effect(
    BlobService,
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new GenericContainer(manifest.nx.metadata.docker.images.azurite)
                    .withEnvironment({ AZURITE_ACCOUNTS: `${ACCOUNT.name}:${ACCOUNT.key}` })
                    .withCommand(['azurite-blob', '--blobHost', '0.0.0.0', '--inMemoryPersistence', '--skipApiVersionCheck'])
                    .withExposedPorts(PORT)
                    .start(),
            ),
        );
        return new BlobServiceClient(`http://${container.getHost()}:${container.getMappedPort(PORT)}/${ACCOUNT.name}`, new StorageSharedKeyCredential(ACCOUNT.name, ACCOUNT.key));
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

    it.effect(
        'lets a signed upload store its object with the type it was signed for',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const signed = yield* storage.sign(PutObject.make({ key: 'signed/upload.csv' }), { contentType: 'text/csv' });
            assert.strictEqual((yield* send('PUT', signed, 'a,b')).status, 201);
            const { info, bytes } = yield* storage.get('signed/upload.csv');
            assert.deepStrictEqual([info.contentType, new TextDecoder().decode(yield* bytes)], ['text/csv', 'a,b']);
        }),
    );

    it.effect(
        'lets a signed read read its object and nothing else',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('signed/read.txt', 'held');
            const signed = yield* storage.sign(GetObject.make({ key: 'signed/read.txt' }));
            assert.deepStrictEqual(yield* send('GET', signed), { status: 200, text: 'held' });
            const writing = { ...signed, headers: { 'x-ms-blob-type': 'BlockBlob' } };
            assert.strictEqual((yield* send('PUT', writing, 'replaced')).status, 403);
            const elsewhere = { ...signed, url: signed.url.replace('read.txt', 'other.txt') };
            assert.strictEqual((yield* send('GET', elsewhere)).status, 403);
        }),
    );

    it.effect(
        'refuses to sign a multipart request, which Azure has no form of',
        Effect.fnUntraced(function* () {
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(CreateMultipartUpload.make({ key: 'k' }))));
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
