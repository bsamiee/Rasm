import { Buffer } from 'node:buffer';
import { generateKeyPairSync } from 'node:crypto';
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Presigned } from '@rasm/object-storage/presigned';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { Gcs } from '@rasm/object-storage/providers/gcs.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Duration, Effect, Match, Option, Redacted, Schema, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { GetObject, PutObject, UploadPart, CreateMultipartUpload } = Presigned.Request.cases;
const SERVICE_KEY = generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey.export({ format: 'pem', type: 'pkcs8' }).toString();
const AZURE_KEY = Buffer.from('0123456789abcdef0123456789abcdef').toString('base64');
const JSON_UNKNOWN = Schema.fromJsonString(Schema.Unknown);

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

const startServer = (handler: (request: IncomingMessage, response: ServerResponse) => void) =>
    Effect.acquireRelease(
        Effect.promise(
            () =>
                new Promise<{ readonly url: string; readonly close: () => Promise<void> }>((resolve, reject) => {
                    const server = createServer(handler);
                    server.once('error', reject);
                    server.listen(0, '127.0.0.1', () => {
                        const address = server.address();
                        const port = typeof address === 'object' && address !== null ? address.port : 0;
                        resolve({
                            url: `http://127.0.0.1:${port}`,
                            close: () =>
                                new Promise<void>((done, failClose) => {
                                    server.close((error) => (error ? failClose(error) : done()));
                                }),
                        });
                    });
                }),
        ),
        ({ close }) => Effect.promise(close),
    );

const drain = (request: IncomingMessage) =>
    new Promise<Buffer>((resolve) => {
        const chunks: Buffer[] = [];
        request.on('data', (chunk: Buffer) => chunks.push(chunk));
        request.on('end', () => resolve(Buffer.concat(chunks)));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'Gcs maps metadata, digestMetadataKey, errors, ranges, preconditions, copy, list, and v4 signing over real SDK',
    Effect.fnUntraced(function* () {
        const recorded: { copyQuery?: string; rangeHeader?: string; uploadPrecondition?: string } = {};
        const server = yield* startServer((request, response) => {
            const url = new URL(request.url ?? '/', 'http://127.0.0.1');
            const pathname = url.pathname;
            const respondJson = (status: number, body: unknown, headers: Record<string, string> = {}) => {
                response.writeHead(status, { 'content-type': 'application/json', ...headers });
                response.end(Schema.encodeSync(JSON_UNKNOWN)(body));
            };

            Match.value(`${request.method} ${pathname}`).pipe(
                Match.when('GET /storage/v1/b/b/o/missing', () => respondJson(404, { error: { code: 404, message: 'No such object' } })),
                Match.when('GET /storage/v1/b/b/o/forbidden', () => respondJson(403, { error: { code: 403, message: 'Forbidden' } })),
                Match.when('GET /storage/v1/b/b/o/throttled', () => respondJson(429, { error: { code: 429, message: 'Too many requests' } }, { 'retry-after': '17' })),
                Match.when('GET /storage/v1/b/b/o/doc.txt', () => {
                    Option.match(Option.liftPredicate(url.searchParams.get('alt'), (alt) => alt === 'media'), {
                        onSome: () => {
                            recorded.rangeHeader = request.headers.range;
                            response.writeHead(206, { 'content-type': 'text/plain', 'content-range': 'bytes 2-5/10' });
                            response.end('cdef');
                        },
                        onNone: () =>
                            respondJson(200, {
                                name: 'doc.txt',
                                size: '10',
                                contentType: 'text/plain',
                                etag: '"etag-1"',
                                generation: '42',
                                metageneration: '3',
                                updated: '2026-01-01T00:00:00.000Z',
                                metadata: { sha256: 'abc123', custom: 'yes' },
                            }),
                    });
                }),
                Match.when('GET /storage/v1/b/b/o/doc-copy.txt', () =>
                    respondJson(200, { name: 'doc-copy.txt', size: '10', contentType: 'text/markdown', etag: '"copy-etag"' }),
                ),
                Match.when('POST /upload/storage/v1/b/b/o', () => {
                    recorded.uploadPrecondition = `${url.searchParams.get('ifGenerationMatch') ?? ''}:${url.searchParams.get('ifMetagenerationMatch') ?? ''}`;
                    void drain(request).then(() => {
                        respondJson(200, { name: 'doc.txt', size: '5', contentType: 'text/plain', etag: '"new-etag"' });
                    });
                }),
                Match.when('POST /storage/v1/b/b/o/doc.txt/copyTo/b/b/o/doc-copy.txt', () => {
                    recorded.copyQuery = url.search;
                    void drain(request).then(() => {
                        respondJson(200, { name: 'doc-copy.txt', size: '10', contentType: 'text/markdown', etag: '"copy-etag"' });
                    });
                }),
                Match.when('DELETE /storage/v1/b/b/o/doc.txt', () => {
                    response.writeHead(204);
                    response.end();
                }),
                Match.when('GET /storage/v1/b/b/o', () => {
                    const page = url.searchParams.get('pageToken');
                    respondJson(
                        200,
                        page === null
                            ? { items: [{ name: 'a/1.txt', size: '1' }], prefixes: ['a/sub/'], nextPageToken: 'p2' }
                            : { items: [{ name: 'a/2.txt', size: '2' }] },
                    );
                }),
                Match.orElse(() => respondJson(404, { error: { code: 404, message: `Unhandled ${request.method} ${pathname}` } })),
            );
        });

        const gcsLayer = Gcs.layer({
            bucket: 'b',
            digestMetadataKey: 'sha256',
            options: {
                projectId: 'test-project',
                apiEndpoint: server.url,
                useAuthWithCustomEndpoint: false,
                retryOptions: { autoRetry: false },
            },
        });
        const gcsSignLayer = Gcs.layer({
            bucket: 'b',
            options: {
                projectId: 'test-project',
                credentials: { client_email: 'signer@test.iam.gserviceaccount.com', private_key: SERVICE_KEY },
            },
        });

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assertNone(yield* storage.head('missing'));
            assert.strictEqual((yield* Effect.flip(storage.head('forbidden'))).reason._tag, 'AccessDenied');
            const throttled = yield* Effect.flip(storage.head('throttled'));
            assert.strictEqual(throttled.reason._tag, 'Throttled');

            const headed = yield* storage.head('doc.txt').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(headed.digest, 'abc123');
            assert.deepStrictEqual(headed.metadata, { sha256: 'abc123', custom: 'yes' });

            const rangeRead = yield* storage.get('doc.txt', { range: { start: 2, end: 5 }, ifMatch: '"etag-1"' });
            assert.strictEqual(new TextDecoder().decode(yield* rangeRead.bytes), 'cdef');
            assert.strictEqual(recorded.rangeHeader, 'bytes=2-5');

            const updated = yield* storage.put('doc.txt', 'hello', { ifMatch: '"etag-1"', contentType: 'text/plain' });
            assert.strictEqual(updated.etag, '"new-etag"');
            assert.strictEqual(recorded.uploadPrecondition, '42:3');

            const copied = yield* storage.copy('doc.txt', 'doc-copy.txt', { ifNoneMatch: '*', contentType: 'text/markdown' });
            assert.strictEqual(copied.key, 'doc-copy.txt');
            assert.include(recorded.copyQuery ?? '', 'ifGenerationMatch=0');

            yield* storage.delete('doc.txt');

            const listed = yield* Stream.runCollect(storage.list({ prefix: 'a/', delimiter: '/' }));
            assert.strictEqual(listed.length, 3);
        }).pipe(Effect.provide(gcsLayer));

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            const signedGet = yield* storage.sign(GetObject.make({ key: 'doc.txt' }), { expiresIn: Duration.minutes(5) });
            assert.strictEqual(new URL(signedGet.url).searchParams.get('X-Goog-Algorithm'), 'GOOG4-RSA-SHA256');
            assert.strictEqual(new URL(signedGet.url).searchParams.get('X-Goog-Expires'), '300');
            assert.deepStrictEqual(signedGet.headers, {});

            const signedPut = yield* storage.sign(PutObject.make({ key: 'doc.txt' }), { contentType: 'image/png', size: ByteSize.bytes(128) });
            assert.deepStrictEqual(signedPut.headers, { 'x-goog-if-generation-match': '0', 'Content-Type': 'image/png' });
            assert.include(new URL(signedPut.url).searchParams.get('X-Goog-SignedHeaders') ?? '', 'content-length');

            const unsupportedSign = yield* Effect.flip(storage.sign(UploadPart.make({ key: 'doc.txt', uploadId: 'u', partNumber: 1 })));
            assert.strictEqual(unsupportedSign.reason._tag, 'Unsupported');
        }).pipe(Effect.provide(gcsSignLayer));
    }),
);

it.live.each(AZURE_ERROR_CASES)(
    'Azure classifies RestError $code ($status) as $expected over real SDK',
    Effect.fnUntraced(function* ({ code, status, expected }) {
        const server = yield* startServer((_request, response) => {
            response.writeHead(status, {
                'content-type': 'application/xml',
                'x-ms-error-code': code,
                ...(status === 503 ? { 'retry-after': '9' } : {}),
            });
            response.end(`<?xml version="1.0" encoding="utf-8"?><Error><Code>${code}</Code><Message>${code}</Message></Error>`);
        });

        const connectionString = Redacted.make(
            `DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=${AZURE_KEY};BlobEndpoint=${server.url}/devstoreaccount1;`,
        );

        const outcome = yield* ObjectStorage.use((storage) => storage.get('k')).pipe(
            Effect.provide(Azure.layer({ container: 'c', connectionString, options: { retryOptions: { maxTries: 1 } } })),
            Effect.flip,
        );
        assert.strictEqual(outcome.reason._tag, expected);
    }),
);

it.live(
    'Azure handles head, range math, put, SAS copy, flat and hierarchy list, and SAS signing over real SDK',
    Effect.fnUntraced(function* () {
        const recorded: { rangeHeader?: string; putLength?: number; copySource?: string } = {};
        const server = yield* startServer((request, response) => {
            const url = new URL(request.url ?? '/', 'http://127.0.0.1');
            const pathname = url.pathname;
            const respondBlobHeaders = (status: number) => {
                response.writeHead(status, {
                    'content-length': '10',
                    'content-type': 'text/plain',
                    etag: '"az-1"',
                    'last-modified': 'Wed, 01 Jan 2026 00:00:00 GMT',
                    'x-ms-meta-env': 'test',
                });
                response.end();
            };

            Match.value(`${request.method} ${pathname}`).pipe(
                Match.when('HEAD /devstoreaccount1/c/absent', () => {
                    response.writeHead(404, { 'x-ms-error-code': 'BlobNotFound' });
                    response.end();
                }),
                Match.when('HEAD /devstoreaccount1/c/k', () => respondBlobHeaders(200)),
                Match.when('HEAD /devstoreaccount1/c/dst.txt', () => respondBlobHeaders(200)),
                Match.when('GET /devstoreaccount1/c/k', () => {
                    recorded.rangeHeader = Option.getOrUndefined(Option.fromUndefinedOr(request.headers['x-ms-range']).pipe(Option.orElse(() => Option.fromUndefinedOr(request.headers.range))));
                    response.writeHead(206, { 'content-length': '5', 'content-range': 'bytes 2-6/10', etag: '"az-1"' });
                    response.end('hello');
                }),
                Match.when('PUT /devstoreaccount1/c/k', () => {
                    void drain(request).then((buffer) => {
                        recorded.putLength = buffer.byteLength;
                        response.writeHead(201, { etag: '"az-1"' });
                        response.end();
                    });
                }),
                Match.when('PUT /devstoreaccount1/c/dst.txt', () => {
                    recorded.copySource = typeof request.headers['x-ms-copy-source'] === 'string' ? request.headers['x-ms-copy-source'] : undefined;
                    response.writeHead(201, { etag: '"az-copy"' });
                    response.end();
                }),
                Match.when('DELETE /devstoreaccount1/c/k', () => {
                    response.writeHead(202);
                    response.end();
                }),
                Match.when('GET /devstoreaccount1/c', () => {
                    const delimiter = url.searchParams.get('delimiter');
                    response.writeHead(200, { 'content-type': 'application/xml' });
                    response.end(
                        delimiter === null
                            ? '<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Blobs><Blob><Name>a.txt</Name><Properties><Content-Length>3</Content-Length></Properties></Blob></Blobs></EnumerationResults>'
                            : '<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Blobs><BlobPrefix><Name>sub/</Name></BlobPrefix><Blob><Name>top.txt</Name><Properties><Content-Length>4</Content-Length></Properties></Blob></Blobs></EnumerationResults>',
                    );
                }),
                Match.orElse(() => {
                    response.writeHead(404, { 'x-ms-error-code': 'BlobNotFound' });
                    response.end();
                }),
            );
        });

        const connectionString = Redacted.make(
            `DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=${AZURE_KEY};BlobEndpoint=${server.url}/devstoreaccount1;`,
        );

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assertNone(yield* storage.head('absent'));
            const headed = yield* storage.head('k').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 10);

            const rangeRes = yield* storage.get('k', { range: { start: 2, end: 6 }, ifMatch: '"az-1"' });
            assert.strictEqual(new TextDecoder().decode(yield* rangeRes.bytes), 'hello');
            assert.strictEqual(recorded.rangeHeader, 'bytes=2-6');

            const putRes = yield* storage.put('k', 'abcdef', { contentType: 'text/plain', ifNoneMatch: '*' });
            assert.strictEqual(recorded.putLength, 6);
            assert.strictEqual(putRes.etag, '"az-1"');

            const copied = yield* storage.copy('src.txt', 'dst.txt', { ifNoneMatch: '*' });
            assert.strictEqual(copied.key, 'dst.txt');
            assert.include(recorded.copySource ?? '', 'sig=');
            assert.include(recorded.copySource ?? '', 'sp=r');

            yield* storage.delete('k');

            const flat = yield* Stream.runCollect(storage.list());
            assert.strictEqual(flat.length, 1);

            const hier = yield* Stream.runCollect(storage.list({ delimiter: '/' }));
            assert.strictEqual(hier.length, 2);

            const signedGet = yield* storage.sign(GetObject.make({ key: 'k' }));
            assert.strictEqual(new URL(signedGet.url).searchParams.get('sp'), 'r');
            assert.deepStrictEqual(signedGet.headers, {});

            const signedPut = yield* storage.sign(PutObject.make({ key: 'k' }), { contentType: 'application/pdf' });
            assert.strictEqual(new URL(signedPut.url).searchParams.get('sp'), 'cw');
            assert.deepStrictEqual(signedPut.headers, { 'x-ms-blob-type': 'BlockBlob', 'Content-Type': 'application/pdf' });

            assert.strictEqual((yield* Effect.flip(storage.sign(CreateMultipartUpload.make({ key: 'k' })))).reason._tag, 'Unsupported');
        }).pipe(Effect.provide(Azure.layer({ container: 'c', connectionString, options: { retryOptions: { maxTries: 1 } } })));
    }),
);
