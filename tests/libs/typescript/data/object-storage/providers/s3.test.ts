import { createServer } from 'node:http';
import { GetObjectCommand, ListObjectsV2Command, PutBucketCorsCommand, S3Client } from '@aws-sdk/client-s3';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { assert, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { S3 } from '@rasm/object-storage/providers/s3';
import { SignatureV4 } from '@rasm/object-storage/signature-v4';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { uploadObject } from '@rasm/object-storage/upload-object';
import { Array, ByteSize, Config, Context, Effect, Layer, Number, Option, Record, Redacted, Ref, Schedule, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { rustfs } from '#/rustfs';
import { signingCases } from '#/signing-cases';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const { AbortMultipartUpload, CreateMultipartUpload, GetObject, ListParts, PutObject, UploadPart } = PresignedUrl.Request.cases;

// --- [VALUES] --------------------------------------------------------------------------

const settings = Config.all({ bucket: Config.NonEmptyString('BUCKET'), ...SignatureV4.environment });

// --- [OPERATIONS] ----------------------------------------------------------------------

const send = Effect.fnUntraced(function* (target: typeof PresignedUrl.Request.Type, body?: string, size?: number) {
    const { method, url, headers } = yield* ObjectStorage.use((storage) => storage.sign(target, { ...(size !== undefined && { size: ByteSize.bytes(size) }) }));
    const response = yield* HttpClient.execute(HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body === undefined ? HttpBody.empty : HttpBody.text(body)), HttpClientRequest.setHeaders(headers)));
    return { status: response.status, body: yield* response.text };
});

const createUpload = (key: string) => send(CreateMultipartUpload.make({ key })).pipe(Effect.flatMap(({ body }) => Effect.fromNullishOr(/<UploadId>(?<id>[^<]+)<\/UploadId>/v.exec(body)?.groups?.['id'])));

const connect = Effect.gen(function* () {
    const { bucket, credentials, ...connection } = yield* settings;
    const client = yield* Effect.acquireRelease(
        Effect.sync(() => new S3Client({ ...connection, forcePathStyle: true, credentials: { accessKeyId: Redacted.value(credentials.accessKeyId), secretAccessKey: Redacted.value(credentials.secretAccessKey) } })),
        (opened) => Effect.sync(() => opened.destroy()),
    );
    return { bucket, client };
});
const observe = Effect.fnUntraced(
    function* (prefix: string) {
        const { bucket, client } = yield* connect;
        const { Contents = [] } = yield* Effect.promise(() => client.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: prefix })));
        const entries = yield* Effect.forEach(Contents, ({ Key = '' }) =>
            Effect.promise(async () => {
                const { Body, ETag } = await client.send(new GetObjectCommand({ Bucket: bucket, Key }));
                return [Key, { body: (await Body?.transformToByteArray()) ?? new Uint8Array(), etag: ETag }] as const;
            }),
        );
        return Record.fromEntries(entries);
    },
    Effect.scoped,
    Effect.orDie,
);
const upload = Effect.fnUntraced(function* (key: string, file: Blob, { completion, resumed }: { readonly completion: 'Answered' | 'Repeated' | 'Refused'; readonly resumed: boolean }) {
    const [storage, http, failing] = yield* Effect.all([ObjectStorage, HttpClient.HttpClient, Ref.make({ Answered: 0, Repeated: 1, Refused: 2 }[completion])]);
    const answering = HttpClient.transform(http, (response, request) =>
        request.method === 'POST' && request.url.includes('uploadId=') ? Effect.flatMap(Ref.getAndUpdate(failing, Number.decrement), (left) => (left > 0 ? Effect.succeed(HttpClientResponse.fromWeb(request, new Response('<Error><Code>InternalError</Code></Error>'))) : response)) : response,
    );
    const options = { key, file, retry: Schedule.recurs(1) };
    const cut = uploadObject({
        ...options,
        abortOnError: false,
        sign: (request) =>
            Effect.filterOrFail(
                storage.sign(request),
                () => request._tag !== 'CompleteMultipartUpload',
                () => request,
            ),
    }).pipe(
        Stream.runDrain,
        Effect.flip,
        Effect.flatMap((failure) => (failure._tag === 'CompleteMultipartUpload' ? Effect.succeed(failure.uploadId) : Effect.fail(failure))),
    );
    const uploadId = yield* resumed ? cut : Effect.undefined;
    return yield* uploadObject({ ...options, uploadId, sign: storage.sign }).pipe(Stream.runDrain, Effect.provideService(HttpClient.HttpClient, answering));
}, Effect.isSuccess);

// --- [TESTS] ---------------------------------------------------------------------------

layer(rustfs, { excludeTestServices: true })('S3', (it) => {
    storageCases(it, { deleteLimit: 1000, invalidKeys: ['', '.', '..', 'x/../a', 'x/./a'], observe, upload });

    signingCases(it);

    it.effect(
        'deletes one key by a request of its own, which servers without batches answer, and more in one batch',
        Effect.fnUntraced(function* () {
            const requests = yield* Ref.make(Array.empty<string>());
            const recording = HttpRouter.add(
                '*',
                '*',
                HttpServerRequest.HttpServerRequest.use(({ method, url }) => Effect.as(Ref.update(requests, Array.append(`${method} ${url.replace(/[&?]x-id=\w+/v, '')}`)), HttpServerResponse.text('<DeleteResult/>', { contentType: 'application/xml' }))),
            );
            const context = yield* Layer.build(HttpRouter.serve(recording, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerServer(createServer, { port: 0, host: '127.0.0.1' }))));
            const endpoint = HttpServer.formatAddress(Context.get(context, HttpServer.HttpServer).address);
            const storage = Effect.andThen(
                ObjectStorage.use((service) => service.delete('a/b')),
                ObjectStorage.use((service) => service.delete(['a', 'b'])),
            );
            yield* storage.pipe(Effect.provide(S3.layer({ bucket: 'media', region: 'us-east-1', endpoint, credentials: { accessKeyId: Redacted.make('access'), secretAccessKey: Redacted.make('secret') } })));
            assert.deepStrictEqual(yield* Ref.get(requests), ['DELETE /media/a/b', 'POST /media/?delete=']);
        }),
    );

    it.effect(
        'refuses a presigned upload, whole or of one part, of another size than it was signed for',
        Effect.fnUntraced(function* () {
            const target = PutObject.make({ key: 'presigned/resized.txt' });
            const uploadId = yield* createUpload(target.key);
            const part = UploadPart.make({ key: target.key, uploadId, partNumber: 1 });
            const answers = yield* Effect.all([send(target, 'twelve bytes', 11), send(part, 'twelve bytes', 11), send(part, 'twelve bytes', 12)]);
            yield* ObjectStorage.use((storage) => storage.abortUpload(target.key, uploadId));
            assert.deepStrictEqual(answers.map(Struct.get('status')), [403, 403, 200]);
            assert.deepStrictEqual(yield* ObjectStorage.use((storage) => storage.head(target.key)), Option.none());
        }),
    );

    it.effect(
        'lets a page of another origin send every header it signs, under the rules PresignedUrl states and the metadata it names',
        Effect.fnUntraced(function* () {
            const { bucket, client } = yield* connect;
            const { methods, headers, exposeHeaders } = PresignedUrl.cors;
            yield* Effect.promise(() => client.send(new PutBucketCorsCommand({ Bucket: bucket, CORSConfiguration: { CORSRules: [{ AllowedOrigins: ['https://app.test'], AllowedMethods: [...methods], AllowedHeaders: [...headers, 'x-amz-meta-title'], ExposeHeaders: exposeHeaders }] } })));
            const signed = yield* ObjectStorage.use((storage) => storage.sign(PutObject.make({ key: 'cors.txt' }), { contentType: 'text/plain', contentEncoding: 'gzip', contentLanguage: 'fa', contentDisposition: 'inline', cacheControl: 'no-cache', metadata: { title: 'plan' } }));
            const names = Struct.keys(signed.headers);
            const preflight = yield* HttpClient.execute(HttpClientRequest.options(signed.url, { headers: { origin: 'https://app.test', 'access-control-request-method': signed.method, 'access-control-request-headers': names.join() } }));
            const allowed = (preflight.headers['access-control-allow-headers'] ?? '').toLowerCase().split(/, ?/v);
            assert.deepStrictEqual([names.length, names.filter((name) => !allowed.includes(name)), preflight.headers['access-control-allow-origin']], [7, [], 'https://app.test']);
        }),
    );

    it.effect(
        'refuses to copy an object another writer replaced since its attributes were read',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const { requestHandler } = (yield* connect).client.config;
            const context = yield* Effect.context<never>();
            const replace = storage.put('raced/source', 'second', { contentType: 'text/plain' });
            const replacing = {
                handle: async (request: { readonly headers: Readonly<Record<string, string>> }, options?: Parameters<typeof requestHandler.handle>[1]) => {
                    await Effect.runPromiseWith(context)('x-amz-copy-source' in request.headers ? replace : Effect.void);
                    return requestHandler.handle(request, options);
                },
            };
            yield* storage.put('raced/source', '<p>first</p>', { contentType: 'text/html' });
            const error = yield* ObjectStorage.use((raced) => Effect.flip(raced.copy('raced/source', 'raced/target', { cacheControl: 'no-cache' }))).pipe(Effect.provide(S3.layerConfig(Config.map(settings, (config) => ({ ...config, client: { requestHandler: replacing } })))));
            assert.deepStrictEqual([error.reason._tag, error.key, yield* storage.head('raced/target')], ['PreconditionFailed', 'raced/source', Option.none()]);
        }),
    );

    it.effect(
        'holds the SHA-256 digest of an object sent in one request, and none of one sent in parts',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const whole = yield* storage.put('digested/whole.txt', 'hello world');
            const parts = yield* storage.put('digested/parts.bin', new Uint8Array(5 * 1024 * 1024 + 1));
            assert.deepStrictEqual([whole.digest, parts.digest], ['uU0nuZNNPgilLlLX2n2r+sSE7+N6U4DukIj3rOLvzek=', undefined]);
        }),
    );

    it.effect.each([
        { name: 'abortUpload', abort: (key: string, uploadId: string) => ObjectStorage.use((storage) => storage.abortUpload(key, uploadId)) },
        { name: 'a presigned abort', abort: (key: string, uploadId: string) => send(AbortMultipartUpload.make({ key, uploadId })) },
    ])(
        'drops an open multipart upload through $name, which repeats without error',
        Effect.fnUntraced(function* ({ abort }) {
            const key = 'presigned/abandoned.bin';
            const uploadId = yield* createUpload(key);
            const listing = ListParts.make({ key, uploadId });
            assert.strictEqual((yield* send(listing)).status, 200);
            yield* abort(key, uploadId);
            assert.strictEqual((yield* send(listing)).status, 404);
            yield* abort(key, uploadId);
        }),
    );

    it.effect(
        'reports a missing bucket as unavailable storage, and an object missing from one it has as not found',
        Effect.fnUntraced(function* () {
            const absent = ObjectStorage.use((storage) => Effect.flip(storage.get('absent')));
            const [bucket, object] = yield* Effect.all([absent.pipe(Effect.provide(S3.layerConfig(Config.map(settings, (config) => ({ ...config, bucket: 'absent-bucket' }))))), absent]);
            assert.deepStrictEqual([bucket.reason._tag, object.reason._tag], ['Unavailable', 'NotFound']);
        }),
    );

    it.effect(
        'reports a wrong secret as denied access',
        Effect.fnUntraced(function* () {
            const denied = S3.layerConfig(Config.map(settings, (config) => ({ ...config, credentials: { ...config.credentials, secretAccessKey: Redacted.make('another-secret') } })));
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.get('denied'))).pipe(Effect.provide(denied));
            assert.strictEqual(error.reason._tag, 'AccessDenied');
        }),
    );

    it.effect(
        'signs with the credentials its client resolves',
        Effect.fnUntraced(function* () {
            yield* ObjectStorage.use((storage) => storage.put('resolved.txt', 'held'));
            const resolving = S3.layerConfig(Config.map(settings, ({ credentials, ...config }) => ({ ...config, client: { credentials: () => Promise.resolve({ accessKeyId: Redacted.value(credentials.accessKeyId), secretAccessKey: Redacted.value(credentials.secretAccessKey) }) } })));
            assert.deepStrictEqual(yield* send(GetObject.make({ key: 'resolved.txt' })).pipe(Effect.provide(resolving)), { status: 200, body: 'held' });
        }),
    );
});
