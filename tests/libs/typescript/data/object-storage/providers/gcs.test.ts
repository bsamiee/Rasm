import { generateKeyPairSync } from 'node:crypto';
import { createServer } from 'node:http';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it, vi } from '@effect/vitest';
import { Storage, type StorageOptions } from '@google-cloud/storage';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { Gcs } from '@rasm/object-storage/providers/gcs.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Context, Duration, Effect, ErrorReporter, FileSystem, Formatter, Layer, Path } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { PassThroughClient } from 'google-auth-library';
import { GenericContainer, Wait } from 'testcontainers';
import manifest from '#/package.json' with { type: 'json' };
import { storageCases } from '#/storage-cases';

// --- [VALUES] --------------------------------------------------------------------------

const BUCKET = 'objects';
const PROJECT = { projectId: 'test-project' };
const PORT = 4443;

// --- [TYPES] ---------------------------------------------------------------------------

const { GetObject, PutObject, UploadPart } = PresignedUrl.Request.cases;

// --- [FIXTURES] ------------------------------------------------------------------------

const anonymous = (apiEndpoint: string): StorageOptions => ({ ...PROJECT, apiEndpoint, authClient: new PassThroughClient(), retryOptions: { autoRetry: false } });
const gcs = Layer.unwrap(
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new GenericContainer(manifest.nx.metadata.docker.images.fakeGcsServer)
                    .withCommand(['-scheme', 'http', '-port', `${PORT}`, '-backend', 'memory'])
                    .withExposedPorts(PORT)
                    .withWaitStrategy(Wait.forHttp('/_internal/healthcheck', PORT))
                    .start(),
            ),
        );
        const storage = new Storage(anonymous(`http://${container.getHost()}:${container.getMappedPort(PORT)}`));
        yield* Effect.promise(() => storage.createBucket(BUCKET));
        return Gcs.layer({ bucket: BUCKET, storage, digestMetadataKey: 'sha256' });
    }),
);
const signer = Layer.unwrap(
    Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const account = path.join(yield* fs.makeTempDirectoryScoped(), 'account.json');
        const { privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048, publicKeyEncoding: { format: 'pem', type: 'spki' }, privateKeyEncoding: { format: 'pem', type: 'pkcs8' } });
        yield* fs.writeFileString(account, Formatter.formatJson({ type: 'service_account', client_email: `signer@${PROJECT.projectId}.iam.gserviceaccount.com`, private_key: privateKey }));
        vi.stubEnv('GOOGLE_APPLICATION_CREDENTIALS', account);
        return Gcs.layer({ bucket: BUCKET, options: PROJECT });
    }),
).pipe(Layer.provide(layer));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(gcs, { excludeTestServices: true })('Google Cloud Storage', (suite) => {
    storageCases(suite, { conditionalCopy: false });

    suite.effect(
        'reads the digest of an object from the metadata key its layer names',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('digested', 'held', { metadata: { sha256: 'LCa0a2j/xo/5m0U8HTBBNBNCLXBkg7+g+YpeiGJm564=' } });
            const held = yield* Effect.fromOption(yield* storage.head('digested'));
            assert.strictEqual(held.digest, 'LCa0a2j/xo/5m0U8HTBBNBNCLXBkg7+g+YpeiGJm564=');
        }),
    );
});

it.live.each([
    { status: 403, headers: {}, expected: { key: 'k', reason: 'AccessDenied' } },
    { status: 429, headers: { 'retry-after': '17' }, expected: { key: 'k', reason: 'Throttled', retryAfter: '17' } },
] as const)(
    'reports a $status answer as $expected.reason, with the delay it asks for',
    Effect.fnUntraced(function* ({ status, headers, expected }) {
        const refusing = HttpRouter.serve(HttpRouter.add('*', '*', HttpServerResponse.jsonUnsafe({ error: { code: status, message: 'refused' } }, { status, headers })), { disableLogger: true, disableListenLog: true });
        const context = yield* Layer.build(refusing.pipe(Layer.provideMerge(layerServer(createServer, { port: 0, host: '127.0.0.1' }))));
        const endpoint = HttpServer.formatAddress(Context.get(context, HttpServer.HttpServer).address);
        const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.head('k'))).pipe(Effect.provide(Gcs.layer({ bucket: BUCKET, options: anonymous(endpoint) })));
        assert.deepStrictEqual(error[ErrorReporter.attributes], { operation: 'head', ...expected });
    }),
);

it.layer(signer, { excludeTestServices: true, buildPerTest: true })('Google Cloud Storage signing', (suite) => {
    suite.effect(
        'signs a read for the seconds it was asked to last, under the headers it is to answer with',
        Effect.fnUntraced(function* () {
            const { url, headers } = yield* ObjectStorage.use((storage) => storage.sign(GetObject.make({ key: 'doc.txt' }), { expiresIn: Duration.minutes(5), contentDisposition: 'inline' }));
            const { searchParams } = new URL(url);
            assert.deepStrictEqual([searchParams.get('X-Goog-Expires'), searchParams.get('response-content-disposition'), headers], ['300', 'inline', {}]);
        }),
    );

    suite.effect(
        'signs an upload for its size, its type, and no existing object, returning the headers a client cannot derive',
        Effect.fnUntraced(function* () {
            const { url, headers } = yield* ObjectStorage.use((storage) => storage.sign(PutObject.make({ key: 'doc.png' }), { contentType: 'image/png', size: ByteSize.bytes(128) }));
            assert.strictEqual(new URL(url).searchParams.get('X-Goog-SignedHeaders'), 'content-length;content-type;host;x-goog-if-generation-match');
            assert.deepStrictEqual(headers, { 'x-goog-if-generation-match': '0', 'content-type': 'image/png' });
        }),
    );

    suite.effect(
        'refuses to sign a multipart request',
        Effect.fnUntraced(function* () {
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(UploadPart.make({ key: 'doc.txt', uploadId: 'upload', partNumber: 1 }))));
            assert.strictEqual(error.reason._tag, 'Unsupported');
        }),
    );
});
