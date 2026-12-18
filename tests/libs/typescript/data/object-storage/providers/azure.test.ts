import { Buffer } from 'node:buffer';
import { createServer } from 'node:http';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Presigned } from '@rasm/object-storage/presigned';
import { Azure } from '@rasm/object-storage/providers/azure.node';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Context, Effect, Layer, Match, Predicate, Redacted, Ref, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { GetObject, PutObject, CreateMultipartUpload } = Presigned.Request.cases;
const AZURE_KEY = Buffer.from('0123456789abcdef0123456789abcdef').toString('base64');

const AZURE_ERROR_CASES = [
    { code: 'ContainerNotFound', status: 404, expected: 'Unavailable' },
    { code: 'BlobAlreadyExists', status: 409, expected: 'PreconditionFailed' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveHandler = (handler: Effect.Effect<HttpServerResponse.HttpServerResponse, never, HttpServerRequest.HttpServerRequest>) =>
    HttpRouter.serve(HttpRouter.addAll((['GET', 'HEAD', 'POST', 'PUT', 'DELETE'] as const).map((method) => HttpRouter.route(method, '*', handler))), { disableLogger: true, disableListenLog: true }).pipe(
        Layer.provideMerge(layerServer(createServer, { port: 0, host: '127.0.0.1' })),
        Layer.build,
        Effect.map((context) => HttpServer.formatAddress(Context.get(context, HttpServer.HttpServer).address)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live.each(AZURE_ERROR_CASES)(
    'Azure classifies RestError $code ($status) as $expected over real SDK',
    Effect.fnUntraced(function* ({ code, status, expected }) {
        const serverUrl = yield* serveHandler(HttpServerResponse.text(`<?xml version="1.0" encoding="utf-8"?><Error><Code>${code}</Code><Message>${code}</Message></Error>`, { status, contentType: 'application/xml', headers: { 'x-ms-error-code': code } }).pipe(Effect.succeed));

        const connectionString = Redacted.make(`DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=${AZURE_KEY};BlobEndpoint=${serverUrl}/devstoreaccount1;`);

        const outcome = yield* ObjectStorage.use((storage) => storage.get('k')).pipe(Effect.provide(Azure.layer({ container: 'c', connectionString, options: { retryOptions: { maxTries: 1 } } })), Effect.flip);
        assert.strictEqual(outcome.reason._tag, expected);
    }, Effect.scoped),
);

it.live(
    'Azure handles head, range math, put, SAS copy, flat and hierarchy list, and SAS signing over real SDK',
    Effect.fnUntraced(function* () {
        const recorded = yield* Ref.make<{ readonly rangeHeader: string | null; readonly blockText?: string; readonly condition: string | null; readonly copySource: string | null; readonly copyCondition: string | null; readonly deleted: readonly string[] }>({
            rangeHeader: null,
            condition: null,
            copySource: null,
            copyCondition: null,
            deleted: [],
        });
        const blobHeaders = { 'content-length': '10', 'content-type': 'text/plain', etag: '"az-1"', 'last-modified': 'Wed, 01 Jan 2026 00:00:00 GMT', 'x-ms-meta-env': 'test' } as const;

        const serverUrl = yield* serveHandler(
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const { pathname, searchParams } = new URL(request.originalUrl, 'http://127.0.0.1');
                return yield* Match.value(`${request.method} ${pathname}`).pipe(
                    Match.when('HEAD /devstoreaccount1/c/absent', () => Effect.succeed(HttpServerResponse.empty({ status: 404, headers: { 'x-ms-error-code': 'BlobNotFound' } }))),
                    Match.whenOr('HEAD /devstoreaccount1/c/k', 'HEAD /devstoreaccount1/c/dst.txt', () => Effect.succeed(HttpServerResponse.empty({ status: 200, headers: blobHeaders }))),
                    Match.when('GET /devstoreaccount1/c/k', () =>
                        Ref.update(recorded, (held) => ({ ...held, rangeHeader: request.headers['x-ms-range'] ?? request.headers['range'] ?? null })).pipe(Effect.as(HttpServerResponse.text('hello', { status: 206, headers: { 'content-range': 'bytes 2-6/10', etag: '"az-1"' } }))),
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
