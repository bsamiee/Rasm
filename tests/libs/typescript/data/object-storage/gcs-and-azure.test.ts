import { Buffer } from 'node:buffer';
import { createHash, generateKeyPairSync } from 'node:crypto';
import { createServer } from 'node:http';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { CRC32C, Storage } from '@google-cloud/storage';
import { Presigned } from '@rasm/object-storage/presigned';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { Gcs } from '@rasm/object-storage/providers/gcs.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Context, Duration, Effect, FileSystem, Formatter, Layer, Match, Path, Predicate, Redacted, Ref, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { GetObject, PutObject, UploadPart, CreateMultipartUpload } = Presigned.Request.cases;
const AZURE_KEY = Buffer.from('0123456789abcdef0123456789abcdef').toString('base64');

const AZURE_ERROR_CASES = [
    { code: 'BlobNotFound', status: 404, expected: 'NotFound' },
    { code: 'ContainerNotFound', status: 404, expected: 'Unavailable' },
    { code: 'ConditionNotMet', status: 412, expected: 'PreconditionFailed' },
    { code: 'BlobAlreadyExists', status: 409, expected: 'PreconditionFailed' },
    { code: 'InvalidRange', status: 416, expected: 'RangeNotSatisfiable' },
    { code: 'AuthorizationFailure', status: 403, expected: 'AccessDenied' },
    { code: 'ServerBusy', status: 503, expected: 'Throttled' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveHandler = (handler: Effect.Effect<HttpServerResponse.HttpServerResponse, never, HttpServerRequest.HttpServerRequest>) =>
    HttpRouter.serve(HttpRouter.addAll((['GET', 'HEAD', 'POST', 'PUT', 'DELETE'] as const).map((method) => HttpRouter.route(method, '*', handler))), {
        disableLogger: true,
        disableListenLog: true,
    }).pipe(
        Layer.provideMerge(layer(createServer, { port: 0, host: '127.0.0.1' })),
        Layer.build,
        Effect.map((context) => {
            const { address } = Context.get(context, HttpServer.HttpServer);
            const port = NetAddress.isInetAddress(address) ? address.port : 0;
            return `http://127.0.0.1:${port}`;
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'Gcs maps object metadata and HTTP CRUD, range, generation conditions, and paginated list over real SDK',
    Effect.fnUntraced(function* () {
        const recorded = yield* Ref.make<{
            readonly copyQuery?: string;
            readonly rangeHeader: string | null;
            readonly uploadPrecondition?: string;
            readonly uploadedText?: string;
            readonly pages: readonly (string | null)[];
            readonly deleted: readonly string[];
        }>({ rangeHeader: null, pages: [], deleted: [] });
        const originRef = yield* Ref.make('');
        const serverUrl = yield* serveHandler(
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const origin = yield* Ref.get(originRef);
                const { pathname, search, searchParams } = new URL(request.originalUrl, 'http://127.0.0.1');
                const rangeHeader = request.headers['range'] ?? null;
                return yield* Match.value(`${request.method} ${pathname}`).pipe(
                    Match.when('GET /storage/v1/b/b/o/missing', () => Effect.succeed(HttpServerResponse.jsonUnsafe({ error: { code: 404, message: 'No such object' } }, { status: 404 }))),
                    Match.when('GET /storage/v1/b/b/o/forbidden', () => Effect.succeed(HttpServerResponse.jsonUnsafe({ error: { code: 403, message: 'Forbidden' } }, { status: 403 }))),
                    Match.when('GET /storage/v1/b/b/o/throttled', () => Effect.succeed(HttpServerResponse.jsonUnsafe({ error: { code: 429, message: 'Too many requests' } }, { status: 429, headers: { 'retry-after': '17' } }))),
                    Match.when('GET /storage/v1/b/b/o/doc.txt', () =>
                        searchParams.get('alt') === 'media'
                            ? Ref.update(recorded, (held) => ({ ...held, rangeHeader })).pipe(Effect.as(HttpServerResponse.text('cdef', { status: 206, headers: { 'content-range': 'bytes 2-5/10' } })))
                            : Effect.succeed(
                                  HttpServerResponse.jsonUnsafe({
                                      name: 'doc.txt',
                                      size: '10',
                                      contentType: 'text/plain',
                                      etag: '"etag-1"',
                                      generation: '42',
                                      metageneration: '3',
                                      updated: '2026-01-01T00:00:00.000Z',
                                      metadata: { sha256: 'abc123', custom: 'yes' },
                                  }),
                              ),
                    ),
                    Match.when('GET /storage/v1/b/b/o/doc-copy.txt', () => Effect.succeed(HttpServerResponse.jsonUnsafe({ name: 'doc-copy.txt', size: '10', contentType: 'text/markdown', etag: '"copy-etag"' }))),
                    Match.when('POST /upload/storage/v1/b/b/o', () =>
                        recorded.pipe(
                            Ref.update((held) => ({
                                ...held,
                                uploadPrecondition: `${searchParams.get('ifGenerationMatch') ?? ''}:${searchParams.get('ifMetagenerationMatch') ?? ''}`,
                            })),
                            Effect.as(HttpServerResponse.empty({ status: 200, headers: { location: `${origin}/upload/session/1` } })),
                        ),
                    ),
                    Match.when('PUT /upload/session/1', () =>
                        request.arrayBuffer.pipe(
                            Effect.orDie,
                            Effect.tap((buffer) => Ref.update(recorded, (held) => ({ ...held, uploadedText: new TextDecoder().decode(buffer) }))),
                            Effect.map((buffer) => {
                                const crc = new CRC32C();
                                crc.update(Buffer.from(buffer));
                                return HttpServerResponse.jsonUnsafe({
                                    name: 'doc.txt',
                                    size: `${buffer.byteLength}`,
                                    contentType: 'text/plain',
                                    etag: '"new-etag"',
                                    crc32c: crc.toString(),
                                    md5Hash: createHash('md5').update(Buffer.from(buffer)).digest('base64'),
                                });
                            }),
                        ),
                    ),
                    Match.when('POST /storage/v1/b/b/o/doc.txt/rewriteTo/b/b/o/doc-copy.txt', () =>
                        recorded.pipe(
                            Ref.update((held) => ({ ...held, copyQuery: search })),
                            Effect.as(
                                HttpServerResponse.jsonUnsafe({
                                    done: true,
                                    resource: { name: 'doc-copy.txt', size: '10', contentType: 'text/markdown', etag: '"copy-etag"' },
                                }),
                            ),
                        ),
                    ),
                    Match.when('DELETE /storage/v1/b/b/o/doc.txt', () => Ref.update(recorded, (held) => ({ ...held, deleted: [...held.deleted, pathname] })).pipe(Effect.as(HttpServerResponse.empty({ status: 204 })))),
                    Match.when('GET /storage/v1/b/b/o', () =>
                        Ref.update(recorded, (held) => ({ ...held, pages: [...held.pages, searchParams.get('pageToken')] })).pipe(
                            Effect.as(HttpServerResponse.jsonUnsafe(searchParams.get('pageToken') === null ? { items: [{ name: 'a/1.txt', size: '1' }], prefixes: ['a/sub/'], nextPageToken: 'p2' } : { items: [{ name: 'a/2.txt', size: '2' }] })),
                        ),
                    ),
                    Match.orElse(() => Effect.succeed(HttpServerResponse.jsonUnsafe({ error: { code: 404, message: `Unhandled ${request.method} ${pathname}` } }, { status: 404 }))),
                );
            }),
        );
        yield* Ref.set(originRef, serverUrl);

        const gcsLayer = Gcs.layer({
            bucket: 'b',
            digestMetadataKey: 'sha256',
            options: {
                projectId: 'test-project',
                apiEndpoint: serverUrl,
                useAuthWithCustomEndpoint: false,
                retryOptions: { autoRetry: false },
            },
        });
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assertNone(yield* storage.head('missing'));
            assert.strictEqual((yield* Effect.flip(storage.head('forbidden'))).reason._tag, 'AccessDenied');
            assert.strictEqual((yield* Effect.flip(storage.head('throttled'))).reason._tag, 'Throttled');

            const headed = yield* storage.head('doc.txt').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(headed.key, 'doc.txt');
            assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 10);
            assert.strictEqual(headed.contentType, 'text/plain');
            assert.strictEqual(headed.etag, '"etag-1"');
            assert.strictEqual(headed.digest, 'abc123');
            assert.deepStrictEqual(headed.metadata, { sha256: 'abc123', custom: 'yes' });

            const rangeRead = yield* storage.get('doc.txt', { range: { start: 2, end: 5 }, ifMatch: '"etag-1"' });
            assert.strictEqual(new TextDecoder().decode(yield* rangeRead.bytes), 'cdef');
            assert.strictEqual(ByteSize.toNumberUnsafe(rangeRead.info.size), 4);

            const updated = yield* storage.put('doc.txt', 'hello', { ifMatch: '"etag-1"', contentType: 'text/plain' });
            assert.strictEqual(updated.etag, '"new-etag"');

            const copied = yield* storage.copy('doc.txt', 'doc-copy.txt', { ifNoneMatch: '*', contentType: 'text/markdown' });
            assert.strictEqual(copied.key, 'doc-copy.txt');

            yield* storage.delete('doc.txt');

            const listed = yield* Stream.runCollect(storage.list({ prefix: 'a/', delimiter: '/' }));
            assert.deepStrictEqual(
                listed.map((entry) => (Predicate.isString(entry) ? entry : [entry.key, ByteSize.toNumberUnsafe(entry.size)])),
                [['a/1.txt', 1], 'a/sub/', ['a/2.txt', 2]],
            );
        }).pipe(Effect.provide(gcsLayer));

        const captured = yield* Ref.get(recorded);
        assert.strictEqual(captured.rangeHeader, 'bytes=2-5');
        assert.strictEqual(captured.uploadPrecondition, '42:3');
        assert.strictEqual(captured.uploadedText, 'hello');
        assert.strictEqual(new URLSearchParams(captured.copyQuery).get('ifGenerationMatch'), '0');
        assert.deepStrictEqual(captured.pages, [null, 'p2']);
        assert.deepStrictEqual(captured.deleted, ['/storage/v1/b/b/o/doc.txt']);
    }, Effect.scoped),
);

it.live(
    'Gcs signs GET and create-only PUT with requested expiry, type and size, and rejects multipart signing',
    Effect.fnUntraced(function* () {
        const privateKey = generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey.export({ format: 'pem', type: 'pkcs8' });
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const directory = yield* fs.makeTempDirectoryScoped();
        const account = path.join(directory, 'account.json');
        yield* fs.writeFileString(account, Formatter.formatJson({ type: 'service_account', project_id: 'test-project', client_email: 'signer@test.iam.gserviceaccount.com', private_key: privateKey }));
        yield* Effect.acquireRelease(
            Effect.sync(() => vi.stubEnv('GOOGLE_APPLICATION_CREDENTIALS', account)),
            () =>
                Effect.sync(() => {
                    vi.unstubAllEnvs();
                }),
        );
        const signingStorage = new Storage({ projectId: 'test-project' });
        const gcsSignLayer = Gcs.layer({ bucket: 'b', storage: signingStorage });

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            const signedGet = yield* storage.sign(GetObject.make({ key: 'doc.txt' }), { expiresIn: Duration.minutes(5) });
            assert.strictEqual(new URL(signedGet.url).searchParams.get('X-Goog-Algorithm'), 'GOOG4-RSA-SHA256');
            assert.strictEqual(new URL(signedGet.url).searchParams.get('X-Goog-Expires'), '300');
            assert.deepStrictEqual(signedGet.headers, {});

            const signedPut = yield* storage.sign(PutObject.make({ key: 'doc.txt' }), { contentType: 'image/png', size: ByteSize.bytes(128) });
            assert.deepStrictEqual(signedPut.headers, { 'x-goog-if-generation-match': '0', 'Content-Type': 'image/png' });
            assert.strictEqual(new URL(signedPut.url).searchParams.get('X-Goog-SignedHeaders'), 'content-length;content-type;host;x-goog-if-generation-match');

            const unsupportedSign = yield* Effect.flip(storage.sign(UploadPart.make({ key: 'doc.txt', uploadId: 'u', partNumber: 1 })));
            assert.strictEqual(unsupportedSign.reason._tag, 'Unsupported');
        }).pipe(Effect.provide(gcsSignLayer));
    }, Effect.provide(nodeServices)),
);

it.live.each(AZURE_ERROR_CASES)(
    'Azure classifies RestError $code ($status) as $expected over real SDK',
    Effect.fnUntraced(function* ({ code, status, expected }) {
        const serverUrl = yield* serveHandler(
            HttpServerResponse.text(`<?xml version="1.0" encoding="utf-8"?><Error><Code>${code}</Code><Message>${code}</Message></Error>`, {
                status,
                contentType: 'application/xml',
                headers: { 'x-ms-error-code': code, ...(status === 503 ? { 'retry-after': '9' } : {}) },
            }).pipe(Effect.succeed),
        );

        const connectionString = Redacted.make(`DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=${AZURE_KEY};BlobEndpoint=${serverUrl}/devstoreaccount1;`);

        const outcome = yield* ObjectStorage.use((storage) => storage.get('k')).pipe(Effect.provide(Azure.layer({ container: 'c', connectionString, options: { retryOptions: { maxTries: 1 } } })), Effect.flip);
        assert.strictEqual(outcome.reason._tag, expected);
    }, Effect.scoped),
);

it.live(
    'Azure handles head, range math, put, SAS copy, flat and hierarchy list, and SAS signing over real SDK',
    Effect.fnUntraced(function* () {
        const recorded = yield* Ref.make<{
            readonly rangeHeader: string | null;
            readonly blockText?: string;
            readonly condition: string | null;
            readonly copySource: string | null;
            readonly copyCondition: string | null;
            readonly deleted: readonly string[];
        }>({ rangeHeader: null, condition: null, copySource: null, copyCondition: null, deleted: [] });
        const blobHeaders = {
            'content-length': '10',
            'content-type': 'text/plain',
            etag: '"az-1"',
            'last-modified': 'Wed, 01 Jan 2026 00:00:00 GMT',
            'x-ms-meta-env': 'test',
        } as const;

        const serverUrl = yield* serveHandler(
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const { pathname, searchParams } = new URL(request.originalUrl, 'http://127.0.0.1');
                return yield* Match.value(`${request.method} ${pathname}`).pipe(
                    Match.when('HEAD /devstoreaccount1/c/absent', () => Effect.succeed(HttpServerResponse.empty({ status: 404, headers: { 'x-ms-error-code': 'BlobNotFound' } }))),
                    Match.whenOr('HEAD /devstoreaccount1/c/k', 'HEAD /devstoreaccount1/c/dst.txt', () => Effect.succeed(HttpServerResponse.empty({ status: 200, headers: blobHeaders }))),
                    Match.when('GET /devstoreaccount1/c/k', () =>
                        Ref.update(recorded, (held) => ({
                            ...held,
                            rangeHeader: request.headers['x-ms-range'] ?? request.headers['range'] ?? null,
                        })).pipe(Effect.as(HttpServerResponse.text('hello', { status: 206, headers: { 'content-range': 'bytes 2-6/10', etag: '"az-1"' } }))),
                    ),
                    Match.when('PUT /devstoreaccount1/c/k', () =>
                        request.arrayBuffer.pipe(
                            Effect.orDie,
                            Effect.tap((buffer) => Ref.update(recorded, (held) => (searchParams.get('comp') === 'block' ? { ...held, blockText: new TextDecoder().decode(buffer) } : { ...held, condition: request.headers['if-none-match'] ?? null }))),
                            Effect.as(HttpServerResponse.empty({ status: 201, headers: { etag: '"az-1"' } })),
                        ),
                    ),
                    Match.when('PUT /devstoreaccount1/c/dst.txt', () =>
                        Ref.update(recorded, (held) => ({ ...held, copySource: request.headers['x-ms-copy-source'] ?? null, copyCondition: request.headers['if-none-match'] ?? null })).pipe(Effect.as(HttpServerResponse.empty({ status: 201, headers: { etag: '"az-copy"' } }))),
                    ),
                    Match.when('DELETE /devstoreaccount1/c/k', () => Ref.update(recorded, (held) => ({ ...held, deleted: [...held.deleted, pathname] })).pipe(Effect.as(HttpServerResponse.empty({ status: 202 })))),
                    Match.when('GET /devstoreaccount1/c', () =>
                        Effect.succeed(
                            HttpServerResponse.text(
                                searchParams.get('delimiter') === null
                                    ? '<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Blobs><Blob><Name>a.txt</Name><Properties><Content-Length>3</Content-Length></Properties></Blob></Blobs></EnumerationResults>'
                                    : '<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Blobs><BlobPrefix><Name>sub/</Name></BlobPrefix><Blob><Name>top.txt</Name><Properties><Content-Length>4</Content-Length></Properties></Blob></Blobs></EnumerationResults>',
                                { status: 200, contentType: 'application/xml' },
                            ),
                        ),
                    ),
                    Match.orElse(() => Effect.succeed(HttpServerResponse.empty({ status: 404, headers: { 'x-ms-error-code': 'BlobNotFound' } }))),
                );
            }),
        );

        const connectionString = Redacted.make(`DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=${AZURE_KEY};BlobEndpoint=${serverUrl}/devstoreaccount1;`);

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assertNone(yield* storage.head('absent'));
            const headed = yield* storage.head('k').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 10);
            assert.strictEqual(headed.contentType, 'text/plain');
            assert.strictEqual(headed.etag, '"az-1"');
            assert.deepStrictEqual(headed.metadata, { env: 'test' });

            const rangeRes = yield* storage.get('k', { range: { start: 2, end: 6 }, ifMatch: '"az-1"' });
            assert.strictEqual(new TextDecoder().decode(yield* rangeRes.bytes), 'hello');

            const putRes = yield* storage.put('k', 'abcdef', { contentType: 'text/plain', ifNoneMatch: '*' });
            assert.strictEqual(putRes.etag, '"az-1"');

            const copied = yield* storage.copy('src.txt', 'dst.txt', { ifNoneMatch: '*' });
            assert.strictEqual(copied.key, 'dst.txt');

            yield* storage.delete('k');

            const flat = yield* Stream.runCollect(storage.list());
            assert.deepStrictEqual(
                flat.map((entry) => (Predicate.isString(entry) ? entry : [entry.key, ByteSize.toNumberUnsafe(entry.size)])),
                [['a.txt', 3]],
            );

            const hier = yield* Stream.runCollect(storage.list({ delimiter: '/' }));
            assert.deepStrictEqual(
                hier.map((entry) => (Predicate.isString(entry) ? entry : [entry.key, ByteSize.toNumberUnsafe(entry.size)])),
                ['sub/', ['top.txt', 4]],
            );

            const signedGet = yield* storage.sign(GetObject.make({ key: 'k' }));
            assert.strictEqual(new URL(signedGet.url).searchParams.get('sp'), 'r');
            assert.deepStrictEqual(signedGet.headers, {});

            const signedPut = yield* storage.sign(PutObject.make({ key: 'k' }), { contentType: 'application/pdf' });
            assert.strictEqual(new URL(signedPut.url).searchParams.get('sp'), 'cw');
            assert.deepStrictEqual(signedPut.headers, { 'x-ms-blob-type': 'BlockBlob', 'Content-Type': 'application/pdf' });

            assert.strictEqual((yield* Effect.flip(storage.sign(CreateMultipartUpload.make({ key: 'k' })))).reason._tag, 'Unsupported');
        }).pipe(Effect.provide(Azure.layer({ container: 'c', connectionString, options: { retryOptions: { maxTries: 1 } } })));

        const captured = yield* Ref.get(recorded);
        assert.strictEqual(captured.rangeHeader, 'bytes=2-6');
        assert.strictEqual(captured.blockText, 'abcdef');
        assert.strictEqual(captured.condition, '*');
        assert.strictEqual(captured.copyCondition, '*');
        const copySource = new URL(yield* Effect.fromNullishOr(captured.copySource));
        assert.strictEqual(copySource.pathname, '/devstoreaccount1/c/src.txt');
        assert.strictEqual(copySource.searchParams.get('sp'), 'r');
        assert.isNotEmpty(copySource.searchParams.get('sig') ?? '');
        assert.deepStrictEqual(captured.deleted, ['/devstoreaccount1/c/k']);
    }, Effect.scoped),
);
