import { assert, layer } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Config, Effect, Function, Option, Redacted } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { rustfs } from '#/rustfs';
import { storageCases } from '#/storage-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { AbortMultipartUpload, CreateMultipartUpload, GetObject, ListParts, PutObject } = Presigned.Request.cases;

// --- [OPERATIONS] ----------------------------------------------------------------------

const send = Effect.fnUntraced(function* (target: typeof Presigned.Request.Type, body?: string, size?: number) {
    const payload = HttpBody.text(body ?? '');
    const { url, headers } = yield* ObjectStorage.use((storage) => storage.sign(target, { size: ByteSize.bytes(size ?? payload.contentLength), contentType: payload.contentType }));
    const response = yield* HttpClient.execute(HttpClientRequest.make(target.method)(url).pipe(body === undefined ? Function.identity : HttpClientRequest.setBody(payload), HttpClientRequest.setHeaders(headers)));
    return { status: response.status, body: yield* response.text };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(rustfs, { excludeTestServices: true })('S3', (it) => {
    storageCases(it);

    it.effect(
        'lets a presigned upload create its object once',
        Effect.fnUntraced(function* () {
            const target = PutObject.make({ key: 'presigned/once.txt' });
            assert.strictEqual((yield* send(target, 'first')).status, 200);
            assert.strictEqual((yield* send(target, 'again')).status, 412);
            assert.deepStrictEqual(yield* send(GetObject.make({ key: target.key })), { status: 200, body: 'first' });
        }),
    );

    it.effect(
        'refuses a presigned upload of another size than it was signed for',
        Effect.fnUntraced(function* () {
            const target = PutObject.make({ key: 'presigned/resized.txt' });
            assert.strictEqual((yield* send(target, 'twelve bytes', 11)).status, 403);
            assert.deepStrictEqual(yield* ObjectStorage.use((storage) => storage.head(target.key)), Option.none());
        }),
    );

    it.effect(
        'signs a key of characters URLs reserve',
        Effect.fnUntraced(function* () {
            const key = "presigned/a!b'c(d)e*f g+h%i.txt";
            yield* ObjectStorage.use((storage) => storage.put(key, 'reserved'));
            assert.deepStrictEqual(yield* send(GetObject.make({ key })), { status: 200, body: 'reserved' });
        }),
    );

    it.effect.each([
        { name: 'abortUpload', abort: (key: string, uploadId: string) => ObjectStorage.use((storage) => storage.abortUpload(key, uploadId)) },
        { name: 'a presigned abort', abort: (key: string, uploadId: string) => send(AbortMultipartUpload.make({ key, uploadId })) },
    ])(
        'drops an open multipart upload through $name, which repeats without error',
        Effect.fnUntraced(function* ({ abort }) {
            const key = 'presigned/abandoned.bin';
            const { body } = yield* send(CreateMultipartUpload.make({ key }));
            const uploadId = yield* Effect.fromNullishOr(/<UploadId>(?<id>[^<]+)<\/UploadId>/v.exec(body)?.groups?.['id']);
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
            const [bucket, object] = yield* Effect.all([absent.pipe(Effect.provide(S3.env('absent-bucket'))), absent]);
            assert.deepStrictEqual([bucket.reason._tag, object.reason._tag], ['Unavailable', 'NotFound']);
        }),
    );

    it.effect(
        'reports a wrong secret as denied access',
        Effect.fnUntraced(function* () {
            const denied = S3.layerConfig(Config.map(ObjectStorage.awsEnvConfig, (config) => ({ ...config, bucket: 'objects', secretAccessKey: Redacted.make('another-secret') })));
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.get('denied'))).pipe(Effect.provide(denied));
            assert.strictEqual(error.reason._tag, 'AccessDenied');
        }),
    );
});
